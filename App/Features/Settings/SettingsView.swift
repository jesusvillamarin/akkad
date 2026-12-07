import AkkadAssist
import AkkadCore
import AppKit
import SwiftUI

/// API keys (Keychain only), the Claude model and effort, how the island opens, the mic lane
/// and the debug latency log.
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

      AssistantSection(model: model)

      IslandSection(model: model)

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

/// The Claude model, from the models the Anthropic key can use (a text field when the list
/// isn't available), and its effort level.
private struct AssistantSection: View {
  private static let footer =
    "Low effort shows suggestions fastest; higher levels think longer before the first one "
    + "appears. Without an Anthropic key, Akkad shows the transcript and translation only."

  @Bindable var model: AppModel

  var body: some View {
    Section {
      if model.claudeModels.isEmpty {
        TextField(
          "Claude model", text: $model.settings.llmModel, prompt: Text(AppModel.defaultModel))
        if let status = statusText {
          HStack {
            Text(status).font(.caption).foregroundStyle(.secondary)
            if case .failed = model.claudeModelsStatus {
              Button("Retry") { Task { await model.loadClaudeModels(force: true) } }
                .controlSize(.small)
            }
          }
        }
      } else {
        Picker("Claude model", selection: $model.settings.llmModel) {
          ForEach(model.claudeModels) { info in
            Text(info.displayName).tag(info.id)
          }
          if selectedInfo == nil {
            Text(model.settings.llmModel).tag(model.settings.llmModel)
          }
        }
      }

      if supportedEfforts.isEmpty {
        LabeledContent("Effort", value: "Not available for this model")
      } else {
        Picker("Effort", selection: $model.settings.effort) {
          ForEach(supportedEfforts, id: \.self) { effort in
            Text(effort.label).tag(effort)
          }
        }
      }
    } header: {
      Text("Assistant")
    } footer: {
      Text(Self.footer)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .task { await model.loadClaudeModels() }
    .onChange(of: model.settings.llmModel) { _, _ in snapEffort() }
    .onChange(of: model.claudeModels) { _, _ in snapEffort() }
  }

  private var selectedInfo: ClaudeModelInfo? {
    model.claudeModels.first { $0.id == model.settings.llmModel }
  }

  /// All levels while the model's capabilities are unknown.
  private var supportedEfforts: [Effort] { selectedInfo?.efforts ?? Effort.allCases }

  private var statusText: String? {
    switch model.claudeModelsStatus {
    case .idle: model.hasKey(.anthropic) ? nil : "Add an Anthropic key to choose from a list."
    case .loading: "Loading models…"
    case .loaded: nil
    case .failed(let reason): reason
    }
  }

  /// Moves the effort to a level the selected model accepts, so the picker never shows an
  /// unsupported choice.
  private func snapEffort() {
    guard let info = selectedInfo, let effort = info.effort(for: model.settings.effort),
      effort != model.settings.effort
    else { return }
    model.settings.effort = effort
  }
}

/// How the island's card opens out of the orb and closes back into it.
private struct IslandSection: View {
  @Bindable var model: AppModel

  var body: some View {
    Section {
      Toggle("Animate open and close", isOn: $model.settings.islandAnimates)
      if model.settings.islandAnimates {
        VStack(alignment: .leading, spacing: 4) {
          Picker("Style", selection: $model.settings.islandAnimation) {
            ForEach(IslandAnimation.allCases, id: \.self) { animation in
              Text(animation.label).tag(animation)
            }
          }
          .pickerStyle(.menu)
          Text(model.settings.islandAnimation.summary)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Picker("Speed", selection: $model.settings.islandAnimationSpeed) {
          ForEach(IslandAnimationSpeed.allCases, id: \.self) { speed in
            Text(speed.label).tag(speed)
          }
        }
        .pickerStyle(.segmented)
        IslandAnimationPreview(
          animation: model.settings.islandAnimation, speed: model.settings.islandAnimationSpeed
        )
        .frame(maxWidth: .infinity)
      }
    } header: {
      Text("Island")
    } footer: {
      Text("Turned off, or with Reduce Motion on, the card fades in and out instead.")
        .foregroundStyle(.secondary)
    }
  }
}

extension IslandAnimationSpeed {
  fileprivate var label: String {
    switch self {
    case .slow: "Slow"
    case .normal: "Normal"
    case .fast: "Fast"
    }
  }
}

extension IslandAnimation {
  fileprivate var label: String {
    switch self {
    case .drop: "Drop"
    case .capsule: "Capsule"
    case .bridge: "Liquid bridge"
    case .particles: "Particles"
    }
  }

  fileprivate var summary: String {
    switch self {
    case .drop: "The card grows out of the orb, and the orb swallows it back."
    case .capsule: "The orb widens into a capsule, then drops down into the card."
    case .bridge: "A drop drips from the orb on a liquid thread and spreads into the card."
    case .particles: "The drops boil and send out particles that build the card."
    }
  }
}

extension Effort {
  fileprivate var label: String {
    switch self {
    case .low: "Low (fastest)"
    case .medium: "Medium"
    case .high: "High"
    case .xhigh: "Extra high"
    case .max: "Max (slowest)"
    }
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
        } else if model.isKeyUnreadable(key) {
          Text("Keychain is locked or unavailable. \(purpose)").foregroundStyle(.orange)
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

/// Latency of each step for the current session: median, 90th percentile and sample count.
/// The transcript and suggestion rows are per turn, from the end of the other person's speech
/// (in the call audio). The translation row is per sentence, from when the sentence's last
/// word reached Akkad's transcript: a sentence ending mid-utterance has no speech end of its
/// own in the audio, so every sentence is timed from the same point. Refreshes every second
/// while visible.
private struct LatencySummaryView: View {
  let log: LatencyLog?
  @State private var summary: [LatencyEvent: LatencyStat] = [:]

  private static let rows: [(event: LatencyEvent, label: String, help: String)] = [
    (
      .committed, "Transcript committed",
      "Per turn: from the end of their speech to the speech engine's final text."
    ),
    (
      .translated, "Translation, after its last word",
      "Per sentence: from when the sentence's last word reached the transcript to its "
        + "translation on screen. Speech recognition time is not included."
    ),
    (
      .firstSuggestionToken, "First suggestion",
      "Per turn: from the end of their speech to the first suggestion on screen."
    ),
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
            Text("Step").foregroundStyle(.secondary)
            Text("p50").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text("p90").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text("n").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
          }
          ForEach(Self.rows, id: \.event) { row in
            let stat = summary[row.event]
            GridRow {
              Text(row.label)
              Text(stat.map { Self.format($0.p50) } ?? "–")
              Text(stat.map { Self.format($0.p90) } ?? "–")
              Text(stat.map { "\($0.count)" } ?? "0")
            }
            .monospacedDigit()
            .help(row.help)
          }
        }
        Text(
          "Transcript and suggestion: per turn, after their speech ends. Translation: per "
            + "sentence, after its last word is transcribed."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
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
