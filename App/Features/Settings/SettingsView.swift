import AkkadCore
import AppKit
import SwiftUI

/// API keys (Keychain only), the Claude model, the mic lane and the debug latency log.
struct SettingsView: View {
  private static let sessionFooter =
    "Your microphone gives suggestions the context of what you said; use headphones. "
    + "Changes apply to the next session. The latency log stays in memory."

  @Bindable var model: AppModel

  var body: some View {
    Form {
      if let notice = model.settingsNotice {
        Section {
          Label(notice, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
        }
      }

      Section {
        KeyField(
          model: model, key: .elevenLabs, title: "ElevenLabs",
          purpose: "Cloud speech recognition (the Cloud engine).")
        KeyField(
          model: model, key: .anthropic, title: "Anthropic",
          purpose:
            "Reply suggestions and term notes, and translation when a language pack is missing.")
      } header: {
        Text("API keys")
      } footer: {
        Text("Keys are stored in your macOS Keychain and sent only to their own provider.")
          .foregroundStyle(.secondary)
      }

      Section {
        TextField(
          "Claude model", text: $model.settings.llmModel, prompt: Text(AppModel.defaultModel))
      } header: {
        Text("Assistant")
      } footer: {
        Text("Without an Anthropic key, Akkad shows the transcript and translation only.")
          .foregroundStyle(.secondary)
      }

      Section {
        Toggle("Also transcribe my microphone", isOn: $model.settings.micLaneEnabled)
        Toggle("Debug latency log", isOn: $model.settings.debugLatencyLog)
        if model.settings.debugLatencyLog {
          LatencySummaryView(log: model.latencyLog)
        }
      } header: {
        Text("Session")
      } footer: {
        Text(Self.sessionFooter)
          .foregroundStyle(.secondary)
      }
    }
    .formStyle(.grouped)
    .frame(width: 460)
    .fixedSize(horizontal: false, vertical: true)
  }
}

/// One API key. The stored value is never read back into the UI: the field starts empty and
/// whatever is pasted replaces the stored key when the field is committed (Return, leaving
/// the field, closing the window or the Paste button).
private struct KeyField: View {
  let model: AppModel
  let key: SecretKey
  let title: String
  let purpose: String

  @State private var text = ""
  @State private var failed = false
  @FocusState private var isFocused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        SecureField(title, text: $text, prompt: Text(prompt))
          .focused($isFocused)
          .onSubmit(commit)
        Button("Paste") {
          text = NSPasteboard.general.string(forType: .string) ?? ""
          commit()
        }
        if model.hasKey(key) {
          Button("Remove", role: .destructive) { model.removeKey(key) }
        }
      }
      HStack(spacing: 4) {
        if failed {
          Text("Couldn't save the key to the Keychain.").foregroundStyle(.red)
        } else if model.hasKey(key) {
          Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
          Text("Saved. \(purpose)").foregroundStyle(.secondary)
        } else {
          Text(purpose).foregroundStyle(.secondary)
        }
      }
      .font(.caption)
    }
    .onChange(of: isFocused) { _, focused in
      if !focused { commit() }
    }
    .onDisappear(perform: commit)
  }

  private var prompt: String {
    model.hasKey(key) ? "Paste a new key to replace the saved one" : "Paste your key"
  }

  private func commit() {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    failed = !model.saveKey(text, for: key)
    text = ""
  }
}

/// Median time from the end of the other person's speech to each later step, for the
/// current session. Refreshes every second while visible.
private struct LatencySummaryView: View {
  let log: LatencyLog?
  @State private var summary: [LatencyEvent: Duration] = [:]

  private static let rows: [(LatencyEvent, String)] = [
    (.committed, "Transcript committed"),
    (.translated, "Translation on screen"),
    (.firstSuggestionToken, "First suggestion"),
  ]

  var body: some View {
    Group {
      if log == nil {
        Text("Start a session to measure latency.")
          .foregroundStyle(.secondary)
      } else if summary.isEmpty {
        Text("No turns measured yet.")
          .foregroundStyle(.secondary)
      } else {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
          GridRow {
            Text("After speech ends").foregroundStyle(.secondary)
            Text("p50").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
          }
          ForEach(Self.rows, id: \.0) { event, label in
            GridRow {
              Text(label)
              Text(summary[event].map(Self.format) ?? "–")
                .monospacedDigit()
            }
          }
        }
      }
    }
    .font(.callout)
    .task(id: log.map(ObjectIdentifier.init)) {
      guard let log else { return }
      while !Task.isCancelled {
        summary = await log.summary()
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }

  private static func format(_ duration: Duration) -> String {
    "\(Int((duration / .milliseconds(1)).rounded())) ms"
  }
}
