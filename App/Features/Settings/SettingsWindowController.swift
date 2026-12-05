import AppKit
import SwiftUI

/// The Settings window. An AppKit window owned by `AppModel` (not a SwiftUI `Settings` scene)
/// so it opens from the island and from `AppModel.start` alike, and comes to the front even
/// though Akkad has no Dock icon.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
  private let window: NSWindow
  /// The app that was in front when Settings opened (normally the call), to hand focus back.
  private var previousApp: NSRunningApplication?

  init(model: AppModel) {
    let host = NSHostingController(rootView: SettingsView(model: model))
    host.sizingOptions = .preferredContentSize
    let window = NSWindow(contentViewController: host)
    window.title = "Akkad Settings"
    window.styleMask = [.titled, .closable]
    window.isReleasedWhenClosed = false
    window.center()
    self.window = window
    super.init()
    window.delegate = self
  }

  /// Settings is the one place where Akkad takes focus: the user is typing keys.
  func show() {
    if let front = NSWorkspace.shared.frontmostApplication, front != .current {
      previousApp = front
    }
    NSApp.activate()
    window.makeKeyAndOrderFront(nil)
  }

  /// Hands focus back to the app the user came from (the call), without hiding the island.
  /// Only when Akkad is still active: if the user already switched to another app, focus
  /// stays there.
  func windowWillClose(_ notification: Notification) {
    defer { previousApp = nil }
    guard NSApp.isActive else { return }
    if let app = previousApp, !app.isTerminated {
      NSApp.yieldActivation(to: app)
      app.activate()
    } else {
      NSApp.deactivate()
    }
  }
}
