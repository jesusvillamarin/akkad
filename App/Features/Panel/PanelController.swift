import AppKit
import SwiftUI

/// Hosts `PanelView` in a floating, non-activating panel: always on top, on every Space and
/// over full-screen apps, translucent, resizable, remembers its frame, and never takes focus
/// from the call app. The one exception is the say-it text field, which takes keyboard focus
/// while it is open (`beginTyping`/`endTyping`), still without activating Akkad.
@MainActor
final class PanelController: NSObject, NSWindowDelegate {
  private static let autosaveName = "AkkadPanel"
  private static let defaultSize = NSSize(width: 380, height: 480)

  private let panel: NonActivatingPanel
  private weak var model: AppModel?
  /// The app in front when typing began (normally the call), to hand focus back to.
  private var previousApp: NSRunningApplication?

  init(model: AppModel) {
    self.model = model
    let panel = NonActivatingPanel(
      contentRect: NSRect(origin: .zero, size: Self.defaultSize),
      styleMask: [.nonactivatingPanel, .titled, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: true)
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    // Key only while the say-it field is open (see `NonActivatingPanel`), and then only for
    // views that need it.
    panel.becomesKeyOnlyIfNeeded = true
    panel.isMovableByWindowBackground = true
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.minSize = NSSize(width: 300, height: 260)
    for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
      panel.standardWindowButton(button)?.isHidden = true
    }

    // Vibrancy that stays lit while Akkad is in the background (the normal case).
    let background = NSVisualEffectView()
    background.material = .popover
    background.blendingMode = .behindWindow
    background.state = .active

    let host = FirstMouseHostingView(rootView: PanelView(model: model))
    host.translatesAutoresizingMaskIntoConstraints = false
    background.addSubview(host)
    NSLayoutConstraint.activate([
      host.leadingAnchor.constraint(equalTo: background.leadingAnchor),
      host.trailingAnchor.constraint(equalTo: background.trailingAnchor),
      host.topAnchor.constraint(equalTo: background.topAnchor),
      host.bottomAnchor.constraint(equalTo: background.bottomAnchor),
    ])
    panel.contentView = background

    if !panel.setFrameUsingName(Self.autosaveName) {
      Self.placeTopRight(panel)
    }
    panel.setFrameAutosaveName(Self.autosaveName)
    self.panel = panel
    super.init()
    panel.delegate = self
  }

  /// Brings the panel to the front without activating Akkad or making the panel key.
  func show() {
    panel.orderFrontRegardless()
  }

  func hide() {
    panel.orderOut(nil)
  }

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

  /// First launch: top-right corner of the main screen, clear of the menu bar.
  private static func placeTopRight(_ panel: NSPanel) {
    guard let screen = NSScreen.main?.visibleFrame else { return }
    let margin: CGFloat = 16
    let origin = NSPoint(
      x: screen.maxX - defaultSize.width - margin,
      y: screen.maxY - defaultSize.height - margin)
    panel.setFrame(NSRect(origin: origin, size: defaultSize), display: false)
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
