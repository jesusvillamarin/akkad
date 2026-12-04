import SwiftUI

/// Menu bar app: no Dock icon (`LSUIElement`), one menu bar item. The floating panel and the
/// Settings window are AppKit windows owned by `AppModel`, so they can be shown from anywhere
/// (including the non-activating panel) without the SwiftUI scene environment.
@main
struct AkkadApp: App {
  @State private var model = AppModel()

  var body: some Scene {
    MenuBarExtra {
      MenuContent(model: model)
    } label: {
      Image(systemName: model.isRunning ? "captions.bubble.fill" : "captions.bubble")
        .accessibilityLabel("Akkad")
    }
    .menuBarExtraStyle(.window)
  }
}

/// The menu bar window: session setup while idle, session controls while running.
private struct MenuContent: View {
  let model: AppModel

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      if model.isRunning {
        RunningSummary(model: model)
      } else {
        SetupView(model: model)
      }
      Divider()
      HStack {
        Button("Settings…") { model.showSettings() }
        Spacer()
        Button("Quit Akkad") { Task { await model.quit() } }
      }
      .buttonStyle(.borderless)
    }
    .padding(14)
    .frame(width: 320)
  }
}

/// Shown in the menu while a session runs.
private struct RunningSummary: View {
  let model: AppModel

  var body: some View {
    let pair = model.displayedSettings.languagePair
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        StatusDot(status: model.displayedStatus)
        Text(model.displayedStatus.label)
          .font(.headline)
      }
      Text(
        "\(model.displayedSettings.targetApp.displayName) · \(pair.theirs.shortCode) → \(pair.mine.shortCode)"
      )
      .font(.subheadline)
      .foregroundStyle(.secondary)
      HStack {
        Button("Show Panel") { model.showPanel() }
        Spacer()
        Button("Stop") { Task { await model.stop() } }
          .keyboardShortcut(.defaultAction)
      }
    }
  }
}
