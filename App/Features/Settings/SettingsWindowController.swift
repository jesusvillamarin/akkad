import AppKit
import SwiftUI

/// The Settings window. An AppKit window owned by \`AppModel\` (not a SwiftUI \`Settings\` scene)
/// so it opens from the island and from \`AppModel.start\` alike, and comes to the front even
/// though Akkad has no Dock icon.
///
/// Matte charcoal, always in dark appearance, the traffic lights over a transparent title bar
/// at the top of the sidebar. Its size is the same on every tab.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
  private static let tabKey = "AkkadSettingsTab"

  let window: NSWindow
  private let model: AppModel
  private let navigation: SettingsNavigation
  private let defaults: UserDefaults
  /// The app that was in front when Settings opened (normally the call), to hand focus back.
  private var previousApp: NSRunningApplication?

  init(model: AppModel, defaults: UserDefaults = .standard) {
    self.model = model
    self.defaults = defaults
    let saved = defaults.string(forKey: Self.tabKey).flatMap(SettingsTab.init(rawValue:))
    navigation = SettingsNavigation(tab: saved ?? .keys)
    window = NSWindow(
      contentRect: CGRect(origin: .zero, size: Obsidian.windowSize),
      styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
    super.init()

    window.isReleasedWhenClosed = false
    window.title = "Settings"
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.isMovableByWindowBackground = true
    window.appearance = NSAppearance(named: .darkAqua)
    window.backgroundColor = NSColor(red: 20 / 255, green: 21 / 255, blue: 24 / 255, alpha: 1)
    window.delegate = self

    let host = NSHostingView(
      rootView: SettingsView(model: model, navigation: navigation) { [weak self] tab in
        self?.select(tab)
      })
    host.sizingOptions = []
    window.contentView = host
    window.setContentSize(Obsidian.windowSize)
    window.center()
  }

  /// Settings is the one place where Akkad takes focus: the user is typing keys.
  func show() {
    if let front = NSWorkspace.shared.frontmostApplication, front != .current {
      previousApp = front
    }
    // A notice is about a missing key: show the tab it is about.
    if model.settingsNotice != nil { select(.keys) }
    NSApp.activate()
    window.makeKeyAndOrderFront(nil)
  }

  func select(_ tab: SettingsTab) {
    guard navigation.tab != tab else { return }
    navigation.tab = tab
    defaults.set(tab.rawValue, forKey: Self.tabKey)
  }

  // MARK: Window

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
