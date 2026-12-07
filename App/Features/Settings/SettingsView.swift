import AkkadAssist
import AkkadCore
import AkkadSession
import AppKit
import SwiftUI

/// The Settings window's tabs, in sidebar order.
enum SettingsTab: String, CaseIterable, Identifiable {
  case keys, assistant, island, session

  var id: Self { self }

  var title: String {
    switch self {
    case .keys: "Keys"
    case .assistant: "Assistant"
    case .island: "Island"
    case .session: "Session"
    }
  }

  var icon: SettingsIcon {
    switch self {
    case .keys: .key
    case .assistant: .assistant
    case .island: .island
    case .session: .session
    }
  }

  /// ⌘1 to ⌘4.
  var shortcut: Character { Character("\((Self.allCases.firstIndex(of: self) ?? 0) + 1)") }
}

/// Which tab Settings shows, shared by the window controller and the SwiftUI content.
@MainActor @Observable
final class SettingsNavigation {
  var tab: SettingsTab
  init(tab: SettingsTab) { self.tab = tab }
}

/// The current session's latest latency samples, read once a second while Settings is on
/// screen: what the Session page's strip and the sidebar's footer show.
@MainActor @Observable
final class SettingsLatency {
  var latest: [LatencyEvent: Duration] = [:]

  func milliseconds(_ event: LatencyEvent) -> Int? {
    latest[event].map { Int(($0 / .milliseconds(1)).rounded()) }
  }

  /// From the end of their speech to the translation on screen: the transcript's time plus
  /// the translation's, from the latest of each. Only when both were measured.
  var endToEnd: Int? {
    guard let hear = milliseconds(.committed), let translate = milliseconds(.translated) else {
      return nil
    }
    return hear + translate
  }
}

/// Settings: a sidebar of tabs with what each holds at a glance, and the selected tab's page.
/// API keys (Keychain only), the Claude model and effort, how the island opens, and the mic
/// lane and debug latency log. The window's size is fixed; pages lay out inside it.
struct SettingsView: View {
  @Bindable var model: AppModel
  let navigation: SettingsNavigation
  /// Picks a tab: the controller's \`select\`, which also remembers it.
  var select: (SettingsTab) -> Void

  @State private var latency = SettingsLatency()
  @State private var isWindowVisible = false

  var body: some View {
    HStack(spacing: 0) {
      SettingsSidebar(model: model, navigation: navigation, latency: latency, select: select)
        .frame(width: Obsidian.sidebarWidth)
        .frame(maxHeight: .infinity)
        .background(Obsidian.bg0)
      Rectangle().fill(Obsidian.line).frame(width: 1)
      page
        .padding(.top, 36)
        .padding(.horizontal, 32)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    .frame(width: Obsidian.windowSize.width, height: Obsidian.windowSize.height)
    .background(Obsidian.bg1)
    .foregroundStyle(Obsidian.text)
    .environment(\.colorScheme, .dark)
    .ignoresSafeArea()
    .background(WindowVisibilityReader(isVisible: $isWindowVisible))
    .task(
      id: LatencyKey(log: model.latencyLog.map(ObjectIdentifier.init), visible: isWindowVisible)
    ) {
      guard let log = model.latencyLog else {
        latency.latest = [:]
        return
      }
      guard isWindowVisible else { return }
      while !Task.isCancelled {
        let latest = await log.latest()
        if latest != latency.latest { latency.latest = latest }
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }

  @ViewBuilder private var page: some View {
    Group {
      switch navigation.tab {
      case .keys: KeysPage(model: model)
      case .assistant: AssistantPage(model: model)
      case .island: IslandPage(model: model)
      case .session: SessionPage(model: model, latency: latency)
      }
    }
    // A new page replaces the old one at once and rises into place.
    .modifier(RiseIn())
    .id(navigation.tab)
  }

  private struct LatencyKey: Equatable {
    let log: ObjectIdentifier?
    let visible: Bool
  }
}

/// Fades its content in from a few points lower when it appears.
private struct RiseIn: ViewModifier {
  @State private var isShown = false

  func body(content: Content) -> some View {
    content
      .opacity(isShown ? 1 : 0)
      .offset(y: isShown ? 0 : 5)
      .onAppear {
        withAnimation(.timingCurve(0.2, 0.7, 0.2, 1, duration: 0.3)) { isShown = true }
      }
  }
}

// MARK: Sidebar

private struct SettingsSidebar: View {
  let model: AppModel
  let navigation: SettingsNavigation
  let latency: SettingsLatency
  let select: (SettingsTab) -> Void

  private static let rowHeight: CGFloat = 54
  private static let rowGap: CGFloat = 4

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 12) {
        BrandOrb()
        VStack(alignment: .leading, spacing: 5) {
          Text("Akkad").font(.system(size: 15, weight: .semibold))
          Text("Settings").font(Obsidian.small).foregroundStyle(Obsidian.secondary)
        }
      }
      .padding(.horizontal, 8)
      .padding(.top, 48)
      .padding(.bottom, 22)
      tabs
      Spacer(minLength: 12)
      footer
    }
    .padding(.horizontal, 14)
    .padding(.bottom, 16)
  }

  private var tabs: some View {
    let index = CGFloat(SettingsTab.allCases.firstIndex(of: navigation.tab) ?? 0)
    return VStack(spacing: Self.rowGap) {
      ForEach(SettingsTab.allCases) { tab in
        TabRow(tab: tab, chip: chip(tab), isSelected: tab == navigation.tab) { select(tab) }
          .frame(height: Self.rowHeight)
      }
    }
    .background(alignment: .top) {
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .fill(Obsidian.bg2)
        .overlay(
          RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Obsidian.line)
        )
        .frame(height: Self.rowHeight)
        .offset(y: index * (Self.rowHeight + Self.rowGap))
        .animation(Obsidian.slide, value: navigation.tab)
    }
  }

  /// What each tab holds, at a glance.
  private func chip(_ tab: SettingsTab) -> Text {
    switch tab {
    case .keys:
      let saved = [SecretKey.elevenLabs, .anthropic].filter(model.hasKey).count
      return Text("\(saved)/2").font(Obsidian.mono(11))
    case .assistant:
      let name = Self.shortName(model: model.settings.llmModel, in: model.claudeModels)
      let efforts = model.claudeModels.first { $0.id == model.settings.llmModel }?.efforts
      if let efforts, efforts.isEmpty { return Text(name) }
      return Text("\(name) · \(model.settings.effort.shortLabel)")
    case .island:
      return Text(model.settings.islandAnimates ? model.settings.islandAnimation.label : "Off")
    case .session:
      return Text(model.settings.micLaneEnabled ? "Mic on" : "Mic off")
    }
  }

  /// "Sonnet" for "Claude Sonnet 5.5" or "claude-sonnet-5-5".
  static func shortName(model id: String, in models: [ClaudeModelInfo]) -> String {
    if let info = models.first(where: { $0.id == id }) {
      let words = info.displayName.split(separator: " ").filter { $0.lowercased() != "claude" }
      return words.first.map(String.init) ?? info.displayName
    }
    let parts = id.split(separator: "-").filter { $0.lowercased() != "claude" }
    return parts.first.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? id
  }

  private var footer: some View {
    let status = engineStatus
    return HStack(spacing: 10) {
      SettingsDot(color: status.warn ? Obsidian.warn : Obsidian.ice)
      if !status.warn, let total = latency.endToEnd {
        Text("\(status.text) · \(Text("\(total) ms").font(Obsidian.mono(11)))")
      } else {
        Text(status.text)
      }
    }
    .font(Obsidian.small)
    .foregroundStyle(Obsidian.secondary)
    .lineLimit(1)
    .padding(.horizontal, 14)
    .frame(maxWidth: .infinity, minHeight: 40, maxHeight: 40, alignment: .leading)
    .background(Obsidian.bg1, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Obsidian.line))
  }

  /// The session's state in a few words, or what stands in the way of starting one.
  private var engineStatus: (text: String, warn: Bool) {
    if model.isRunning {
      switch model.displayedStatus {
      case .idle: return ("Engine ready", false)
      case .starting: return ("Starting", false)
      case .listening: return ("Listening", false)
      case .waitingForCallApp: return ("Waiting for the call", false)
      case .reconnecting: return ("Reconnecting", true)
      case .permissionNeeded: return ("Needs audio permission", true)
      case .error: return ("Engine error", true)
      }
    }
    if case .error = model.displayedStatus { return ("Stopped with an error", true) }
    if model.settings.engine == .cloud, !model.hasKey(.elevenLabs) {
      return model.isKeyUnreadable(.elevenLabs)
        ? ("Keychain locked", true) : ("Needs an ElevenLabs key", true)
    }
    return ("Engine ready", false)
  }
}

/// One tab in the sidebar: its icon, name, what it holds, and its shortcut.
private struct TabRow: View {
  let tab: SettingsTab
  let chip: Text
  let isSelected: Bool
  let action: () -> Void

  var body: some View {
    Hovering { hover in
      Button(action: action) {
        HStack(alignment: .center, spacing: 12) {
          SettingsIconView(icon: tab.icon)
            .foregroundStyle(isSelected ? Obsidian.ice : Obsidian.secondary)
          VStack(alignment: .leading, spacing: 4) {
            Text(tab.title)
              .font(Obsidian.label)
              .foregroundStyle(Obsidian.text.opacity(isSelected || hover ? 1 : 0.78))
            chip
              .font(Obsidian.small)
              .foregroundStyle(Obsidian.secondary)
              .lineLimit(1)
          }
          Spacer(minLength: 4)
          Text("⌘\(String(tab.shortcut))")
            .font(Obsidian.small)
            .foregroundStyle(Obsidian.secondary)
            .frame(maxHeight: .infinity, alignment: .top)
            .padding(.top, 11)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .keyboardShortcut(KeyEquivalent(tab.shortcut), modifiers: .command)
      .accessibilityLabel(tab.title)
      .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
  }
}

/// The orb as a still glyph: six drops in a ring on a dark disc, faintly lit.
private struct BrandOrb: View {
  var body: some View {
    Canvas { context, size in
      let center = CGPoint(x: size.width / 2, y: size.height / 2)
      let disc = Path(ellipseIn: CGRect(origin: .zero, size: size))
      context.fill(
        disc,
        with: .radialGradient(
          Gradient(colors: [
            Color(red: 30 / 255, green: 33 / 255, blue: 39 / 255),
            Color(red: 7 / 255, green: 8 / 255, blue: 10 / 255),
          ]),
          center: CGPoint(x: center.x - 4, y: center.y - 6), startRadius: 2,
          endRadius: size.width / 2))
      for index in 0..<6 {
        let angle = Double(index) * .pi / 3 + 0.35
        let point = CGPoint(
          x: center.x + cos(angle) * 8.2, y: center.y + sin(angle) * 8.2 * 0.94)
        let glow = CGRect(x: point.x - 5, y: point.y - 5, width: 10, height: 10)
        context.fill(
          Path(ellipseIn: glow),
          with: .radialGradient(
            Gradient(colors: [Obsidian.ice.opacity(0.32), Obsidian.ice.opacity(0)]), center: point,
            startRadius: 0.6, endRadius: 5))
        let drop = CGRect(x: point.x - 1.7, y: point.y - 1.7, width: 3.4, height: 3.4)
        context.fill(
          Path(ellipseIn: drop),
          with: .radialGradient(
            Gradient(colors: [
              Color(red: 0.96, green: 0.98, blue: 1), Color(red: 0.56, green: 0.76, blue: 0.97),
            ]),
            center: CGPoint(x: point.x - 0.5, y: point.y - 0.6), startRadius: 0, endRadius: 1.7))
      }
    }
    .frame(width: 38, height: 38)
    .overlay(Circle().strokeBorder(Color.white.opacity(0.09)))
    .shadow(color: Obsidian.ice.opacity(0.22), radius: 9)
    .accessibilityHidden(true)
  }
}

// MARK: Keys

private struct KeysPage: View {
  let model: AppModel

  var body: some View {
    SettingsPage(title: "Keys", subtitle: "Speech recognition and the assistant, wired in.") {
      if let notice = model.settingsNotice {
        HStack(alignment: .top, spacing: 10) {
          SettingsDot(color: Obsidian.warn).padding(.top, 6)
          Text(notice)
            .font(Obsidian.body)
            .foregroundStyle(Obsidian.text)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          Obsidian.warn.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .padding(.bottom, 14)
      }
      KeyBlock(
        model: model, key: .elevenLabs, title: "ElevenLabs",
        purpose: "Cloud speech recognition: turns the call into text.")
      KeyBlock(
        model: model, key: .anthropic, title: "Anthropic",
        purpose: "Suggestions and term notes, and translation when a language pack is missing.")
    } note: {
      SettingsNote(
        icon: .lock, lead: "Keys live in the macOS Keychain.",
        text:
          "They are never shown again once saved, and are sent only to the provider they belong to."
      )
    }
  }
}

/// One API key. The stored value is never read back into the UI: the field starts empty and
/// whatever is pasted replaces the stored key when the field is committed (Return, leaving
/// the field, closing the window or the Paste button).
private struct KeyBlock: View {
  let model: AppModel
  let key: SecretKey
  let title: String
  let purpose: String

  @State private var text = ""
  @State private var failed = false
  @FocusState private var isFocused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .center, spacing: 16) {
        LabelBlock(label: title, description: purpose)
        Spacer(minLength: 0)
        status
      }
      HStack(spacing: 2) {
        SecureField(title, text: $text, prompt: prompt)
          .textFieldStyle(.plain)
          .font(Obsidian.mono(13))
          .foregroundStyle(Obsidian.text)
          .focused($isFocused)
          .onSubmit(commit)
          .padding(.trailing, 8)
        Button("Paste") {
          text = NSPasteboard.general.string(forType: .string) ?? ""
          commit()
        }
        .buttonStyle(ObsidianButtonStyle(kind: model.hasKey(key) ? .plain : .accent))
        if model.hasKey(key) {
          Rectangle().fill(Obsidian.line).frame(width: 1, height: 14).padding(.horizontal, 2)
          Button("Remove", role: .destructive) { model.removeKey(key) }
            .buttonStyle(ObsidianButtonStyle(kind: .destructive))
        }
      }
      .padding(.leading, 14)
      .padding(.trailing, 6)
      .frame(height: 44)
      .background(Obsidian.bg0, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .strokeBorder(isFocused ? Obsidian.ice.opacity(0.5) : Obsidian.line))
    }
    .padding(.vertical, 15)
    .overlay(alignment: .top) { Hairline() }
    .onChange(of: isFocused) { _, focused in
      if !focused { commit() }
    }
    .onDisappear(perform: commit)
  }

  /// A saved key shows as a mask with nothing of the key in it.
  private var prompt: Text {
    model.hasKey(key)
      ? Text("••••••••••••••••").foregroundStyle(Obsidian.secondary)
      : Text("Paste your key to connect").font(Obsidian.body).foregroundStyle(Obsidian.secondary)
  }

  private var status: some View {
    let (text, color, bright): (String, Color, Bool) =
      if failed {
        ("Couldn't save to the Keychain", Obsidian.danger, true)
      } else if model.hasKey(key) {
        ("Saved to Keychain", Obsidian.ice, true)
      } else if model.isKeyUnreadable(key) {
        ("Keychain locked or unavailable", Obsidian.warn, true)
      } else {
        ("Not saved", Color.white.opacity(0.25), false)
      }
    return HStack(spacing: 8) {
      SettingsDot(color: color)
      Text(text)
    }
    .font(Obsidian.small)
    .foregroundStyle(bright ? Obsidian.text : Obsidian.secondary)
    .lineLimit(1)
    .fixedSize()
  }

  private func commit() {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    failed = !model.saveKey(text, for: key)
    text = ""
  }
}

// MARK: Assistant

/// The Claude model, from the models the Anthropic key can use (a text field when the list
/// isn't available), and its effort level.
private struct AssistantPage: View {
  @Bindable var model: AppModel

  var body: some View {
    SettingsPage(
      title: "Assistant", subtitle: "The model behind suggestions, and how long it thinks."
    ) {
      SettingsLine(label: "Model", description: "Which Claude writes suggestions.") {
        modelControl
      }
      VStack(alignment: .leading, spacing: 14) {
        HStack(alignment: .center) {
          LabelBlock(label: "Effort", description: "How long Claude thinks before it answers.")
          Spacer(minLength: 0)
          if !supportedEfforts.isEmpty {
            Text(model.settings.effort.shortLabel)
              .font(Obsidian.bodyMedium)
              .foregroundStyle(Obsidian.ice)
          }
        }
        if supportedEfforts.isEmpty {
          Text("Not available for this model.")
            .font(Obsidian.body)
            .foregroundStyle(Obsidian.secondary)
        } else {
          ObsidianSteps(
            title: "Effort",
            steps: Effort.allCases.map { ($0, $0.shortLabel) },
            enabled: Set(supportedEfforts),
            selection: $model.settings.effort)
        }
      }
      .padding(.vertical, 15)
      .overlay(alignment: .top) { Hairline() }
    } note: {
      SettingsNote(
        icon: .info, lead: nil,
        text:
          "Low effort shows suggestions fastest; higher levels think longer before the first "
          + "one appears. Without an Anthropic key, Akkad shows the transcript and translation only."
      )
    }
    .task { await model.loadClaudeModels() }
    .onChange(of: model.settings.llmModel) { _, _ in snapEffort() }
    .onChange(of: model.claudeModels) { _, _ in snapEffort() }
  }

  @ViewBuilder private var modelControl: some View {
    if model.claudeModels.isEmpty {
      VStack(alignment: .trailing, spacing: 6) {
        TextField("Model", text: $model.settings.llmModel, prompt: Text(AppModel.defaultModel))
          .textFieldStyle(.plain)
          .font(Obsidian.mono(13))
          .padding(.horizontal, 14)
          .frame(width: 220, height: 36)
          .background(Obsidian.bg0, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
          .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Obsidian.line))
        if let status = statusText {
          HStack(spacing: 4) {
            Text(status)
              .font(Obsidian.small)
              .foregroundStyle(Obsidian.secondary)
              .lineLimit(2)
              .multilineTextAlignment(.trailing)
            if case .failed = model.claudeModelsStatus {
              Button("Retry") { Task { await model.loadClaudeModels(force: true) } }
                .buttonStyle(ObsidianButtonStyle(kind: .accent))
            }
          }
          .frame(maxWidth: 220, alignment: .trailing)
        }
      }
    } else {
      Menu {
        Picker("Model", selection: $model.settings.llmModel) {
          ForEach(model.claudeModels) { info in
            Text(info.displayName).tag(info.id)
          }
          if selectedInfo == nil {
            Text(model.settings.llmModel).tag(model.settings.llmModel)
          }
        }
        .pickerStyle(.inline)
        .labelsHidden()
      } label: {
        Hovering { hover in
          HStack(spacing: 10) {
            Text(selectedInfo?.displayName ?? model.settings.llmModel)
              .font(Obsidian.bodyMedium)
              .foregroundStyle(Obsidian.text)
              .lineLimit(1)
            Spacer(minLength: 0)
            SettingsIconView(icon: .chevron, size: 16).foregroundStyle(Obsidian.secondary)
          }
          .padding(.leading, 14)
          .padding(.trailing, 12)
          .frame(width: 220, height: 36)
          .background(Obsidian.bg0, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
          .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
              .strokeBorder(hover ? Color.white.opacity(0.16) : Obsidian.line)
          )
          .contentShape(Rectangle())
        }
      }
      .menuStyle(.button)
      .buttonStyle(.plain)
      .menuIndicator(.hidden)
      .fixedSize()
      .accessibilityLabel("Model")
    }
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

  /// Moves the effort to a level the selected model accepts, so the control never shows an
  /// unsupported choice.
  private func snapEffort() {
    guard let info = selectedInfo, let effort = info.effort(for: model.settings.effort),
      effort != model.settings.effort
    else { return }
    model.settings.effort = effort
  }
}

// MARK: Island

/// How the island's card opens out of the orb and closes back into it, with the chosen style
/// playing below the controls.
private struct IslandPage: View {
  @Bindable var model: AppModel

  var body: some View {
    SettingsPage(title: "Island", subtitle: "How the card opens out of the orb and closes back.") {
      SettingsLine(
        label: "Animate",
        description: "Unfold the card out of the orb. With Reduce Motion on, it fades."
      ) {
        Toggle("Animate open and close", isOn: $model.settings.islandAnimates)
          .labelsHidden()
          .toggleStyle(ObsidianToggleStyle())
      }
      if model.settings.islandAnimates {
        VStack(alignment: .leading, spacing: 10) {
          HStack {
            Text("Style").font(Obsidian.label)
            Spacer(minLength: 12)
            ObsidianSegmented(
              title: "Style",
              options: IslandAnimation.allCases.map { ($0, $0.label) },
              selection: $model.settings.islandAnimation, width: 320)
          }
          Text(model.settings.islandAnimation.summary)
            .font(Obsidian.body)
            .foregroundStyle(Obsidian.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 14)
        .padding(.bottom, 13)
        .overlay(alignment: .top) { Hairline() }
        HStack {
          Text("Speed").font(Obsidian.label)
          Spacer(minLength: 12)
          ObsidianSegmented(
            title: "Speed",
            options: IslandAnimationSpeed.allCases.map { ($0, $0.label) },
            selection: $model.settings.islandAnimationSpeed, width: 228)
        }
        .padding(.vertical, 12)
        .overlay(alignment: .top) { Hairline() }
      }
    } note: {
      if model.settings.islandAnimates {
        GeometryReader { geometry in
          IslandAnimationPreview(
            animation: model.settings.islandAnimation, speed: model.settings.islandAnimationSpeed,
            size: geometry.size)
        }
        .frame(height: 178)
        .padding(.top, 4)
      } else {
        SettingsNote(
          icon: .info, lead: "Animation is off.",
          text: "The card fades in and out. Style and Speed come back when you turn Animate on.")
      }
    }
  }
}

// MARK: Session

private struct SessionPage: View {
  @Bindable var model: AppModel
  let latency: SettingsLatency

  var body: some View {
    SettingsPage(title: "Session", subtitle: "What Akkad listens to, and how fast it answers.") {
      SettingsLine(
        label: "Also transcribe my microphone",
        description: "Your words next to theirs, and context for suggestions. Use headphones."
      ) {
        Toggle("Also transcribe my microphone", isOn: $model.settings.micLaneEnabled)
          .labelsHidden()
          .toggleStyle(ObsidianToggleStyle())
      }
      SettingsLine(
        label: "Debug latency log",
        description: "Times each step of a session, from its next start."
      ) {
        Toggle("Debug latency log", isOn: $model.settings.debugLatencyLog)
          .labelsHidden()
          .toggleStyle(ObsidianToggleStyle())
      }
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Text("Latency").font(Obsidian.label)
          Spacer(minLength: 12)
          Text(latencyStatus)
            .font(Obsidian.small)
            .foregroundStyle(Obsidian.secondary)
            .lineLimit(1)
        }
        LatencyStrip(latency: latency)
      }
      .padding(.vertical, 15)
      .overlay(alignment: .top) { Hairline() }
    } note: {
      SettingsNote(
        icon: .info, lead: "Timings only.",
        text:
          "The latency log never keeps audio or text, stays in memory and is gone when the "
          + "session ends. Changes on this page apply to the next session.")
    }
  }

  private var latencyStatus: String {
    if model.latencyLog == nil {
      return model.settings.debugLatencyLog
        ? "Start a session to measure" : "Turn on the debug latency log to measure"
    }
    return latency.latest.isEmpty ? "No turns measured yet" : "Last turn"
  }
}

/// The latest turn's timings: hearing it, translating it, the first suggestion, and the
/// first two together; a bar shares the end-to-end time between hearing and translating.
private struct LatencyStrip: View {
  let latency: SettingsLatency

  private struct Cell {
    let label: String
    let value: Int?
    let dot: Color
    let help: String
  }

  var body: some View {
    let hear = latency.milliseconds(.committed)
    let translate = latency.milliseconds(.translated)
    let cells = [
      Cell(
        label: "Hear", value: hear, dot: Obsidian.ice.opacity(0.35),
        help: "From the end of their speech to the speech engine's final text."),
      Cell(
        label: "Translate", value: translate, dot: Obsidian.ice.opacity(0.6),
        help: "From a sentence's last word in the transcript to its translation on screen."),
      Cell(
        label: "Suggest", value: latency.milliseconds(.firstSuggestionToken),
        dot: Obsidian.secondary,
        help: "From pressing Suggest to the first suggestion on screen. Not part of end-to-end."),
      Cell(
        label: "End-to-end", value: latency.endToEnd, dot: Color.white.opacity(0.9),
        help: "Hear plus Translate: from the end of their speech to the translation on screen."),
    ]
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 0) {
        ForEach(Array(cells.enumerated()), id: \.offset) { index, cell in
          VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
              SettingsDot(color: cell.dot)
              Text(cell.label).font(Obsidian.small).foregroundStyle(Obsidian.secondary)
            }
            Milliseconds(
              value: cell.value, size: 24, color: index == 3 ? Obsidian.ice : Obsidian.text)
          }
          .padding(.leading, 14)
          .frame(maxWidth: .infinity, alignment: .leading)
          .overlay(alignment: .leading) {
            if index > 0 { Rectangle().fill(Obsidian.line).frame(width: 1) }
          }
          .help(cell.help)
          .accessibilityElement(children: .combine)
        }
      }
      GeometryReader { geometry in
        HStack(spacing: 4) {
          if let hear, let translate, hear + translate > 0 {
            let width = geometry.size.width - 4
            let total = CGFloat(hear + translate)
            Capsule().fill(Obsidian.ice.opacity(0.35))
              .frame(width: width * CGFloat(hear) / total)
            Capsule().fill(Obsidian.ice.opacity(0.6))
          } else {
            Capsule().fill(Obsidian.off)
          }
        }
      }
      .frame(height: 6)
      .padding(.horizontal, 14)
    }
    .padding(.vertical, 16)
    .background(Obsidian.bg0, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Obsidian.line))
  }
}

// MARK: Labels

extension IslandAnimationSpeed {
  var label: String {
    switch self {
    case .slow: "Slow"
    case .normal: "Normal"
    case .fast: "Fast"
    }
  }
}

extension IslandAnimation {
  var label: String {
    switch self {
    case .drop: "Drop"
    case .capsule: "Capsule"
    case .bridge: "Bridge"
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
  fileprivate var shortLabel: String {
    switch self {
    case .low: "Low"
    case .medium: "Medium"
    case .high: "High"
    case .xhigh: "Extra high"
    case .max: "Max"
    }
  }
}
