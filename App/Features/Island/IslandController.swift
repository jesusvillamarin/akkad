import AkkadCore
import AppKit
import Observation
import SwiftUI

/// Hosts `IslandView` in a borderless, non-activating panel (design "The island"). The island
/// hangs from one point, its orb:
/// - **At the notch** (where it starts): top centre of the screen the user is on (the one under
///   the pointer), just below the menu bar — around the notch on a screen that has one. The
///   screen is picked at launch and again at each Start.
/// - **Moved**: the user drags the orb or the card anywhere; the orb's place is saved under
///   `AkkadIslandOrb`. Dropped near the top centre of a screen it goes back to the notch.
///
/// The window is always on top, on every Space and over full-screen apps, and never takes
/// focus from the call app. The one exception is the say-it text field, which takes keyboard
/// focus while it is open (`beginTyping`/`endTyping`), still without activating Akkad.
///
/// **Sizing and clicks.** The window always keeps the room of the tallest island, pinned to the
/// orb (`IslandPlacement.windowFrame`), plus a little room behind a moved orb for the light of
/// a transition. It is never resized while the card opens, closes or changes layout: a window
/// resize lands a frame after the island's own layout, and the orb would visibly jump. It moves
/// or resizes only when the orb moves (a drag, a drop, the screens changing). Clicks on the
/// transparent rest (around the resting orb, the empty room, the rounded corners, beside the
/// bubbles) pass through to the window below because `ignoresMouseEvents` is never set:
/// AppKit then lets clicks on fully transparent pixels through. A hit test returning nil would
/// not do that: it only stops the click inside Akkad, after the window server already gave it
/// to this window.
@MainActor
final class IslandController: NSObject, NSWindowDelegate {
  /// Where a moved orb is saved: its centre on screen, as `NSStringFromPoint`. Absent while
  /// the island is at the notch.
  private static let orbDefaultsKey = "AkkadIslandOrb"
  /// Frames saved by older builds, no longer used.
  private static let legacyDefaultsKeys = ["NSWindow Frame AkkadPanel", "AkkadOrb"]
  private static let snapSeconds = 0.22
  /// The room the window keeps whatever the island shows: the tallest island, bubbles included.
  private static let room = CGSize(width: IslandMetrics.width, height: IslandMetrics.tallestIsland)

  private let panel: NonActivatingPanel
  private weak var model: AppModel?
  private let defaults: UserDefaults
  /// How the island hangs from the orb, read by the island's root view.
  private let hanging = IslandHanging()
  /// The app in front when typing began (normally the call), to hand focus back to.
  private var previousApp: NSRunningApplication?
  /// The orb's saved place when the user moved the island; nil at the notch.
  private var movedOrb: CGPoint? {
    didSet { saveOrb() }
  }
  /// At the notch: the display picked when the island was shown, kept so it doesn't hop
  /// between displays. Picked again on the next show, or when that display is disconnected.
  private var notchDisplayID: CGDirectDisplayID?
  /// A drag in progress: where the pointer and the orb's anchor were when it started, and
  /// where the anchor is now.
  private var drag: (mouse: NSPoint, start: CGPoint, orb: CGPoint)?
  /// Lives as long as the controller, which lives as long as the app.
  private var screenObserver: NSObjectProtocol?

  init(model: AppModel, defaults: UserDefaults = .standard) {
    self.model = model
    self.defaults = defaults
    for key in Self.legacyDefaultsKeys { defaults.removeObject(forKey: key) }
    movedOrb = defaults.string(forKey: Self.orbDefaultsKey).map(NSPointFromString)

    let panel = NonActivatingPanel(
      contentRect: NSRect(origin: .zero, size: Self.room),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: true)
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    // Key only while the say-it field is open (see `NonActivatingPanel`), and then only for
    // views that need it.
    panel.becomesKeyOnlyIfNeeded = true
    // The island moves the window itself, from the orb and the card, so a click stays a click
    // (see `beginDrag`).
    panel.isMovable = false
    panel.isMovableByWindowBackground = false
    panel.isOpaque = false
    panel.backgroundColor = .clear
    // The island draws its own glass; a window shadow of a morphing shape goes stale.
    panel.hasShadow = false

    let host = FirstMouseHostingView(rootView: IslandWindowRoot(model: model, hanging: hanging))
    // The window's size comes from `IslandMetrics`, not from the view's.
    host.sizingOptions = []
    panel.contentView = host
    self.panel = panel
    super.init()
    panel.delegate = self

    screenObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.screensChanged() }
    }
  }

  /// Brings the island to the front without activating Akkad or making the panel key.
  func show() {
    if !panel.isVisible {
      // At the notch: of the screen the user is on now.
      notchDisplayID = nil
      hang(choosingDirection: true)
      place()
    }
    panel.orderFrontRegardless()
  }

  /// A session is starting: an island at the notch goes to the notch of the screen under the
  /// pointer, where Start was pressed. A moved island stays where it was put.
  func followPointer() {
    guard movedOrb == nil, drag == nil else { return }
    notchDisplayID = nil
    hang(choosingDirection: true)
    place()
  }

  /// The card finished closing: only the orb shows, so the way an open card grows is chosen
  /// again from where the orb is (a flip now is unseen).
  func islandDidRest() {
    guard drag == nil else { return }
    let wasUpward = hanging.pose.growsUpward
    hang(choosingDirection: true)
    if hanging.pose.growsUpward != wasUpward { place() }
  }

  /// Only the orb shows: no card, open or on its way in or out.
  private var isResting: Bool { model?.isIslandResting ?? true }

  // MARK: Placement

  /// The orb's anchor and the screen it is on: the drag's, the saved place (kept on a screen),
  /// or the notch. Nil without any screen.
  private func anchor() -> (orb: CGPoint, screen: IslandScreen)? {
    if let drag {
      return screen(for: drag.orb).map { (drag.orb, IslandScreen($0)) }
    }
    if let movedOrb {
      guard let screen = screen(for: movedOrb).map({ IslandScreen($0) }) else { return nil }
      return (IslandPlacement.clampOrb(movedOrb, to: screen), screen)
    }
    guard let screen = notchScreen().map({ IslandScreen($0) }) else { return nil }
    return (IslandPlacement.dockedOrb(on: screen), screen)
  }

  /// Tells the view how it hangs from the orb now: its glass, how far aside the card sits and,
  /// when `choosingDirection` (only while the card is closed or about to open, so it never
  /// flips under the reader), which way it grows. A drag keeps all three as they are.
  private func hang(choosingDirection: Bool) {
    guard let (orb, screen) = anchor() else { return }
    var pose = hanging.pose
    // A drag picks the glass itself and keeps the card where it hangs (`continueDrag`); only
    // the way a card that opens under the pointer grows is chosen here.
    if drag == nil {
      pose.isDocked = movedOrb == nil
      pose.shift = IslandPlacement.cardShift(orb: orb, width: IslandMetrics.width, on: screen)
    }
    if pose.isDocked {
      pose.growsUpward = false
    } else if choosingDirection {
      pose.growsUpward = IslandPlacement.growsUpward(
        orb: orb, tallest: IslandMetrics.tallestIsland, on: screen)
    }
    if pose != hanging.pose { hanging.pose = pose }
  }

  /// Where the window goes, or nil without any screen.
  private func targetFrame() -> NSRect? {
    guard let (orb, _) = anchor() else { return nil }
    let pose = hanging.pose
    return IslandPlacement.windowFrame(
      size: Self.room, orb: orb, growsUpward: pose.growsUpward, shift: pose.shift,
      behind: IslandPlacement.lightRoom)
  }

  /// Sets the window to where the island now belongs.
  private func place() {
    guard let target = targetFrame(), target != panel.frame else { return }
    panel.setFrame(target, display: true)
  }

  /// The island's place changed (a drop, or a move to the notch): hangs it from there again,
  /// choosing which way an open card grows, and takes the window there.
  private func rehang() {
    let wasUpward = hanging.pose.growsUpward
    hang(choosingDirection: true)
    // A card that flips is redrawn at once: a window still sliding would cut it off.
    glide(animated: hanging.pose.growsUpward == wasUpward)
  }

  /// Takes the window to where the island now belongs (a snap to the notch, or a drop pulled
  /// back onto the screen).
  private func glide(animated: Bool) {
    guard let target = targetFrame() else { return }
    guard animated, panel.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    else {
      panel.setFrame(target, display: true)
      return
    }
    NSAnimationContext.runAnimationGroup { context in
      context.duration = Self.snapSeconds
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      panel.animator().setFrame(target, display: true)
    } completionHandler: { [weak self] in
      MainActor.assumeIsolated {
        // The island may have flipped while sliding: fit what it is now.
        guard let self, self.drag == nil else { return }
        self.place()
      }
    }
  }

  /// The display the notch island is on: the one picked earlier if it is still connected,
  /// otherwise the one under the pointer. `NSScreen.main` isn't used: for an app that is never
  /// active it can be the menu-bar display rather than the one the user is on.
  private func notchScreen() -> NSScreen? {
    if let notchDisplayID,
      let screen = NSScreen.screens.first(where: { $0.displayID == notchDisplayID })
    {
      return screen
    }
    let screen = screen(for: NSEvent.mouseLocation)
    notchDisplayID = screen?.displayID
    return screen
  }

  /// The screen under `point`, or the nearest one.
  private func screen(for point: CGPoint) -> NSScreen? {
    let screens = NSScreen.screens
    return IslandPlacement.screenIndex(for: point, in: screens.map { IslandScreen($0) })
      .map { screens[$0] }
  }

  /// A display was added, removed or rearranged, or the menu bar or Dock changed: place the
  /// island again (on the same display while it is connected). A saved place that is now off
  /// screen is kept, so it comes back with its display; meanwhile the orb shows on another.
  private func screensChanged() {
    hang(choosingDirection: isResting)
    place()
  }

  private func saveOrb() {
    if let movedOrb {
      defaults.set(NSStringFromPoint(movedOrb), forKey: Self.orbDefaultsKey)
    } else {
      defaults.removeObject(forKey: Self.orbDefaultsKey)
    }
  }

  // MARK: Dragging

  /// Where the orb is drawn: at its anchor, or at the card's middle when the card slid aside.
  private func shownOrb(anchor: CGPoint) -> CGPoint {
    CGPoint(
      x: anchor.x + (isResting ? 0 : hanging.pose.shift), y: anchor.y)
  }

  /// The orb or the card was pressed and moved past the click threshold: the window follows
  /// the pointer. Positions come from the pointer in screen coordinates, not from the gesture,
  /// which is measured in the window that is moving.
  func beginDrag() {
    guard let (orb, _) = anchor() else { return }
    // A card that opens mid-drag is centred on the orb.
    if isResting { hanging.pose.shift = 0 }
    drag = (NSEvent.mouseLocation, orb, orb)
  }

  func continueDrag() {
    guard let current = drag else { return }
    let mouse = NSEvent.mouseLocation
    let orb = CGPoint(
      x: current.start.x + mouse.x - current.mouse.x,
      y: current.start.y + mouse.y - current.mouse.y)
    drag?.orb = orb
    // Black glass where a drop would go back to the notch, regular glass anywhere else.
    let shown = shownOrb(anchor: orb)
    if let screen = screen(for: shown) {
      let isDocked = IslandPlacement.snapsToNotch(shown, on: IslandScreen(screen))
      if isDocked != hanging.pose.isDocked { hanging.pose.isDocked = isDocked }
    }
    place()
  }

  /// The drop: near the top centre of a screen the island goes back to its notch; anywhere
  /// else the orb stays where it was dropped (pulled back onto the screen), and that is saved.
  func endDrag() {
    guard let current = drag else { return }
    let shown = shownOrb(anchor: current.orb)
    drag = nil
    guard let screen = screen(for: shown) else { return }
    let geometry = IslandScreen(screen)
    if IslandPlacement.snapsToNotch(shown, on: geometry) {
      notchDisplayID = screen.displayID
      movedOrb = nil
    } else {
      movedOrb = IslandPlacement.clampOrb(shown, to: geometry)
    }
    rehang()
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

/// How the island hangs from its orb. Observable, so the island follows it.
@MainActor @Observable
private final class IslandHanging {
  var pose = IslandPose()
}

/// The window's root view: the island, hung as the controller says.
private struct IslandWindowRoot: View {
  let model: AppModel
  let hanging: IslandHanging

  var body: some View {
    let pose = hanging.pose
    IslandView(model: model)
      // The window's room behind the orb is the light's: the island hangs past it.
      .padding(pose.growsUpward ? .bottom : .top, IslandPlacement.lightRoom)
      .environment(\.islandPose, pose)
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
