import AkkadCore
import AppKit
import Observation
import SwiftUI

/// Hosts `IslandView` in a borderless, non-activating panel, in the display mode the user
/// picked (design "Display modes"):
/// - **Notch** (default): top centre of the notched display (else the one under the pointer),
///   flush under the menu bar around the notch (8 pt below the menu bar without one), above
///   the menu bar's level; it grows downward only.
/// - **Floating**: a free orb the user drags anywhere. Its position is saved under `AkkadOrb`,
///   and the island opens from it toward the side with more room, clamped to the screen. The
///   island mirrors its layout so the orb stays in its corner, where it was on screen.
///
/// The window is always on top, on every Space and over full-screen apps, and never takes
/// focus from the call app. The one exception is the say-it text field, which takes keyboard
/// focus while it is open (`beginTyping`/`endTyping`), still without activating Akkad.
///
/// **Sizing and clicks.** The window is exactly the island's size (`AppModel.islandWindowSize`),
/// so it covers as little of the call as possible. It is resized at once and the island's own
/// SwiftUI spring does the morph inside it; the island is pinned to the window's anchor (top
/// centre, or the orb's corner) so a resize never moves it. When the island shrinks, the
/// window keeps the old room until the spring has finished, then fits. Clicks on the
/// transparent rest (the rounded corners, beside the bubbles, the shrinking room) pass through
/// to the window below because `ignoresMouseEvents` is never set: AppKit then lets clicks on
/// fully transparent pixels through. A hit test returning nil would not do that: it only stops
/// the click inside Akkad, after the window server already gave it to this window.
@MainActor
final class IslandController: NSObject, NSWindowDelegate {
  /// Where the floating orb's position is saved: its window origin, as `NSStringFromPoint`.
  private static let orbDefaultsKey = "AkkadOrb"
  /// The old panel's autosaved frame, no longer used.
  private static let legacyPanelFrameKey = "NSWindow Frame AkkadPanel"
  /// The island's spring (`IslandMetrics.spring`, 0.45 s) plus a margin: how long a shrinking
  /// island keeps the room it is shrinking out of.
  private static let shrinkDelay = Duration.milliseconds(550)
  private static let orbSize = CGSize(
    width: IslandMetrics.collapsedSide, height: IslandMetrics.collapsedSide)

  private let panel: NonActivatingPanel
  private weak var model: AppModel?
  private let defaults: UserDefaults
  /// Which point of the window the island is pinned to, read by the island's root view.
  private let anchor = IslandAnchor()
  /// The app in front when typing began (normally the call), to hand focus back to.
  private var previousApp: NSRunningApplication?
  private var mode: DisplayMode
  /// The size the window holds: the island plus its bubbles.
  private var size: CGSize
  /// Notch mode: the display picked when the island was shown (`IslandPlacement.
  /// notchScreenIndex`: the notched one, else the one under the pointer), kept so the island
  /// doesn't hop between displays. Picked again on show and mode change, or when that display
  /// is disconnected; not on other display changes.
  private var notchDisplayID: CGDirectDisplayID?
  /// Floating mode: the collapsed orb's frame, the one source of truth every floating frame is
  /// derived from. Changes only when a drag ends or the displays change.
  private var orb: CGRect?
  /// Floating mode: which way the island opens. Chosen from the orb's position when the island
  /// opens, so it never flips while the user reads.
  private var opening = IslandOpening.rightDown
  /// Fits the window to a shrunk island once its spring has finished.
  private var shrinkTask: Task<Void, Never>?
  /// The pointer (screen coordinates) and the window origin when a floating drag started.
  private var dragStart: (mouse: NSPoint, origin: NSPoint)?
  /// Lives as long as the controller, which lives as long as the app.
  private var screenObserver: NSObjectProtocol?

  init(model: AppModel, defaults: UserDefaults = .standard) {
    self.model = model
    self.defaults = defaults
    mode = model.settings.displayMode
    size = model.islandWindowSize
    defaults.removeObject(forKey: Self.legacyPanelFrameKey)

    let panel = NonActivatingPanel(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: true)
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    // Key only while the say-it field is open (see `NonActivatingPanel`), and then only for
    // views that need it.
    panel.becomesKeyOnlyIfNeeded = true
    // Floating mode moves the window itself, from the orb only, so a click stays a click
    // (see `beginDrag`).
    panel.isMovable = false
    panel.isMovableByWindowBackground = false
    panel.isOpaque = false
    panel.backgroundColor = .clear
    // The island draws its own glass; a window shadow of a morphing shape goes stale.
    panel.hasShadow = false

    let host = FirstMouseHostingView(rootView: IslandWindowRoot(model: model, anchor: anchor))
    // The window's size comes from `IslandMetrics`, not from the view's.
    host.sizingOptions = []
    panel.contentView = host
    self.panel = panel
    super.init()
    panel.delegate = self
    configureForMode()

    screenObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.screensChanged() }
    }
  }

  /// Brings the island to the front without activating Akkad or making the panel key.
  func show() {
    if !panel.isVisible {
      // Place it where the user is now.
      notchDisplayID = nil
      if let model { size = model.islandWindowSize }
      place(animated: false)
    }
    panel.orderFrontRegardless()
  }

  func hide() {
    cancelShrink()
    dragStart = nil
    panel.orderOut(nil)
  }

  /// Moves the island to the other display mode, at once.
  func apply(mode: DisplayMode) {
    guard mode != self.mode else { return }
    self.mode = mode
    configureForMode()
    place(animated: false)
  }

  /// The island changed shape: the window takes the new size around its anchor. Growing is
  /// immediate (the island springs out inside it); shrinking keeps the old room until the
  /// spring ends.
  func layoutDidChange(_ size: CGSize) {
    guard size != self.size else { return }
    let wasCollapsed = self.size == Self.orbSize
    self.size = size
    // The orb is opening: pick the side with room now, while the window is still the orb.
    if mode == .floating, wasCollapsed, dragStart == nil { refreshOpening() }
    place(animated: true)
  }

  // MARK: Placement

  private func configureForMode() {
    cancelShrink()
    dragStart = nil
    switch mode {
    case .notch:
      panel.level = .statusBar
      notchDisplayID = nil
      anchor.alignment = .top
    case .floating:
      panel.level = .floating
      orb = loadOrb()
      refreshOpening()
    }
  }

  /// Sets the window to the frame the mode and size call for. Animated means the island is
  /// springing to its new size: when it shrinks, the window keeps the union of both frames
  /// until the spring ends, so the island is never cut off mid-way.
  private func place(animated: Bool) {
    cancelShrink()
    if dragStart != nil {
      followSizeDuringDrag()
      return
    }
    guard let target = targetFrame() else { return }
    let current = panel.frame
    guard animated, panel.isVisible, !target.contains(current), current.intersects(target)
    else {
      panel.setFrame(target, display: true)
      settleOpening()
      return
    }
    panel.setFrame(current.union(target), display: true)
    shrinkTask = Task { [weak self] in
      try? await Task.sleep(for: Self.shrinkDelay)
      guard !Task.isCancelled, let self else { return }
      self.shrinkTask = nil
      if let target = self.targetFrame() { self.panel.setFrame(target, display: true) }
      self.settleOpening()
    }
  }

  /// Once the floating island is back to the orb (its shrink finished), the side it opens
  /// toward is chosen again from where the orb is now (it may have been dropped elsewhere
  /// while open). Done while it is only the orb, so the mirrored layout flips unseen.
  private func settleOpening() {
    guard mode == .floating, size == Self.orbSize, dragStart == nil else { return }
    refreshOpening()
  }

  private func cancelShrink() {
    shrinkTask?.cancel()
    shrinkTask = nil
  }

  /// Where the window goes for the current mode and size, or nil without any screen.
  private func targetFrame() -> NSRect? {
    switch mode {
    case .notch:
      guard let screen = currentNotchScreen() else { return nil }
      return IslandPlacement.notchFrame(size: size, on: IslandScreen(screen))
    case .floating:
      let orb = self.orb ?? loadOrb()
      guard let visible = visibleFrame(containing: orb.center) else { return nil }
      return IslandPlacement.floatingFrame(
        size: size, orb: orb, opening: opening, in: visible)
    }
  }

  /// The display the notch island is on: the one picked earlier if it is still connected,
  /// otherwise a new pick. `NSScreen.main` isn't used: for an app that is never active it can
  /// be the menu-bar display rather than the one the user is on.
  private func currentNotchScreen() -> NSScreen? {
    let screens = NSScreen.screens
    if let notchDisplayID, let screen = screens.first(where: { $0.displayID == notchDisplayID }) {
      return screen
    }
    guard
      let index = IslandPlacement.notchScreenIndex(
        of: screens.map { IslandScreen($0) }, pointer: NSEvent.mouseLocation)
    else { return nil }
    notchDisplayID = screens[index].displayID
    return screens[index]
  }

  /// The visible frame of the screen under `point`, or of the main screen when it is on none
  /// (its display was disconnected).
  private func visibleFrame(containing point: CGPoint) -> CGRect? {
    let screen =
      NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main ?? NSScreen.screens.first
    return screen?.visibleFrame
  }

  /// A display was added, removed or rearranged, or the menu bar or Dock changed: place the
  /// island again (on the same display while it is connected), and keep the orb on a screen.
  private func screensChanged() {
    if mode == .floating, let orb, let visible = visibleFrame(containing: orb.center) {
      let clamped = IslandPlacement.clamp(orb, to: visible)
      if clamped != orb {
        self.orb = clamped
        saveOrb()
      }
      if size == Self.orbSize { refreshOpening() }
    }
    place(animated: false)
  }

  // MARK: Floating orb

  /// The saved orb, kept on a screen, or the top-left corner of the main screen.
  private func loadOrb() -> CGRect {
    if let saved = defaults.string(forKey: Self.orbDefaultsKey) {
      let rect = CGRect(origin: NSPointFromString(saved), size: Self.orbSize)
      if let visible = visibleFrame(containing: rect.center) {
        return IslandPlacement.clamp(rect, to: visible)
      }
    }
    let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
    return IslandPlacement.defaultOrb(size: Self.orbSize, in: visible)
  }

  private func saveOrb() {
    guard let orb else { return }
    defaults.set(NSStringFromPoint(orb.origin), forKey: Self.orbDefaultsKey)
  }

  /// Picks the side with room from the orb, and pins the island to the matching corner.
  private func refreshOpening() {
    let orb = self.orb ?? loadOrb()
    self.orb = orb
    if let visible = visibleFrame(containing: orb.center) {
      opening = IslandPlacement.opening(forOrb: orb, in: visible)
    }
    anchor.alignment =
      switch (opening.towardLeft, opening.upward) {
      case (false, false): .topLeading
      case (true, false): .topTrailing
      case (false, true): .bottomLeading
      case (true, true): .bottomTrailing
      }
  }

  // MARK: Dragging (floating mode)

  /// The orb was pressed and moved past the tap threshold: the window follows the pointer.
  /// Positions come from the pointer in screen coordinates, not from the gesture, which is
  /// measured in the window that is moving.
  func beginDrag() {
    guard mode == .floating else { return }
    if shrinkTask != nil {
      cancelShrink()
      if let target = targetFrame() { panel.setFrame(target, display: true) }
    }
    dragStart = (NSEvent.mouseLocation, panel.frame.origin)
  }

  func continueDrag() {
    guard let dragStart else { return }
    let mouse = NSEvent.mouseLocation
    panel.setFrameOrigin(
      NSPoint(
        x: dragStart.origin.x + mouse.x - dragStart.mouse.x,
        y: dragStart.origin.y + mouse.y - dragStart.mouse.y))
  }

  /// The drop: the island stays where it was dropped (pulled back onto the screen under it),
  /// the orb moves to the island's anchor corner, and that position is saved. The side it
  /// opens toward is kept until the island next opens from the orb.
  func endDrag() {
    guard dragStart != nil else { return }
    dragStart = nil
    let dropped = panel.frame
    guard let visible = visibleFrame(containing: dropped.center) else { return }
    let frame = IslandPlacement.clamp(dropped, to: visible)
    orb = IslandPlacement.orb(size: Self.orbSize, in: frame, opening: opening)
    saveOrb()
    if size == Self.orbSize { refreshOpening() }
    place(animated: false)
  }

  /// The island changed size mid-drag (new text arrived): resize around the orb's current
  /// corner without clamping, and carry on from there.
  private func followSizeDuringDrag() {
    let current = panel.frame
    let orbNow = IslandPlacement.orb(size: Self.orbSize, in: current, opening: opening)
    let frame = IslandPlacement.frame(size: size, orb: orbNow, opening: opening)
    panel.setFrame(frame, display: true)
    dragStart = (NSEvent.mouseLocation, frame.origin)
  }

  // MARK: Typing

  /// Gives the panel keyboard focus for the say-it text field. The panel becomes key without
  /// activating Akkad, so the call app stays the active app. Key status is checked again on
  /// the next run-loop turn (it may settle late for a non-activating panel); if the panel
  /// still isn't key then, the field closes and the panel is back to never taking focus.
  func beginTyping() {
    if let front = NSWorkspace.shared.frontmostApplication, front != .current {
      previousApp = front
    }
    panel.allowsKey = true
    panel.makeKey()
    guard !panel.isKeyWindow else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.panel.allowsKey, !self.panel.isKeyWindow else { return }
      self.model?.sayItFieldLostFocus()
    }
  }

  /// Closes typing: the panel can't become key again until the next `beginTyping`. If it is
  /// still key (submit, Escape, session ended), focus goes back to the call app; if the user
  /// clicked another window, focus is already there.
  func endTyping() {
    panel.allowsKey = false
    guard panel.isKeyWindow else {
      previousApp = nil
      return
    }
    panel.makeFirstResponder(nil)
    returnFocus()
  }

  /// Hands keyboard focus back to the app the user was in. The one place to tune if focus
  /// doesn't land in Meet after typing.
  private func returnFocus() {
    let app = previousApp
    previousApp = nil
    // Akkad never activated, so the call app is still the active app: taking the key panel
    // off screen hands key status back to its window, and the panel comes straight back.
    panel.orderOut(nil)
    panel.orderFrontRegardless()
    // In case something activated Akkad meanwhile, hand activation back too.
    if NSApp.isActive, let app, !app.isTerminated {
      NSApp.yieldActivation(to: app)
      app.activate()
    }
  }

  /// The user clicked another window while typing: close the field.
  func windowDidResignKey(_ notification: Notification) {
    guard panel.allowsKey else { return }
    model?.sayItFieldLostFocus()
  }
}

/// Which point of its window the island is pinned to: top centre in notch mode, the orb's
/// corner in floating mode. Observable, so the island follows a mode change.
@MainActor @Observable
private final class IslandAnchor {
  var alignment = Alignment.top
}

/// The window's root view: the island, pinned to the window's anchor.
private struct IslandWindowRoot: View {
  let model: AppModel
  let anchor: IslandAnchor

  var body: some View {
    IslandView(model: model)
      .environment(\.islandAnchor, anchor.alignment)
  }
}

extension IslandScreen {
  /// The geometry of `screen`, notch included.
  @MainActor
  init(_ screen: NSScreen) {
    self.init(
      frame: screen.frame, visibleFrame: screen.visibleFrame,
      notchHeight: screen.safeAreaInsets.top,
      leftOfNotch: screen.auxiliaryTopLeftArea?.width ?? 0,
      rightOfNotch: screen.auxiliaryTopRightArea?.width ?? 0,
      menuBarHeight: NSStatusBar.system.thickness)
  }
}

extension NSScreen {
  /// The display's ID, stable while it stays connected (`NSScreen` objects may not be).
  fileprivate var displayID: CGDirectDisplayID? {
    (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
  }
}

extension CGRect {
  fileprivate var center: CGPoint { CGPoint(x: midX, y: midY) }
}

/// A panel that never becomes main, and becomes key only while the say-it text field is open,
/// so clicking it leaves keyboard focus in the call app (typing in Meet's chat keeps working).
private final class NonActivatingPanel: NSPanel {
  /// True only while the say-it text field is open.
  var allowsKey = false

  override var canBecomeKey: Bool { allowsKey }
  override var canBecomeMain: Bool { false }
}

/// Lets the first click on a button act even though the panel is not key.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
