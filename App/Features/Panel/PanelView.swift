import AkkadAssist
import AkkadCore
import AkkadSession
import AppKit
import SwiftUI

/// The floating panel (design §5.7): status bar (with the translator in use), the latest
/// lines (translation large, original small), the grey line still being spoken, term notes,
/// reply suggestions (click to copy), the say-it card and its footer (hold to dictate, or
/// type). Built to be read at a glance during a call.
struct PanelView: View {
  let model: AppModel

  private var state: SessionState { model.state }

  var body: some View {
    VStack(spacing: 0) {
      StatusBar(model: model)
      Divider()
      if state.status == .permissionNeeded {
        PermissionHelpView(model: model)
      } else {
        TranscriptView(state: state, isFooterShown: isFooterShown)
      }
      if !state.suggestions.isEmpty || state.assistantNotice != nil {
        Divider()
        SuggestionsView(
          suggestions: state.suggestions, notice: state.assistantNotice)
      }
      if let card = state.sayIt {
        Divider()
        SayItCardView(card: card, isListening: model.isDictating)
      }
      if model.isRunning {
        Divider()
        SayItFooter(model: model)
      }
    }
    .frame(minWidth: 300, minHeight: 260)
  }

  /// Sections below the transcript, which shrink its viewport when they appear.
  private var isFooterShown: Bool {
    !state.suggestions.isEmpty || state.assistantNotice != nil || state.sayIt != nil
      || (model.isRunning && model.showsMuteTip)
  }
}

/// A small coloured dot for the session status.
struct StatusDot: View {
  let status: SessionStatus

  var body: some View {
    Circle()
      .fill(status.dotColor)
      .frame(width: 8, height: 8)
      .accessibilityHidden(true)
  }
}

// MARK: Status bar

private struct StatusBar: View {
  let model: AppModel

  var body: some View {
    let status = model.displayedStatus
    let shown = model.displayedSettings
    let pair = shown.languagePair
    let pairLabel = "\(pair.theirs.shortCode) → \(pair.mine.shortCode)"
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 8) {
        StatusDot(status: status)
        Text(label(for: status))
          .font(.callout.weight(.medium))
          .lineLimit(1)
          .layoutPriority(1)
        Text("· \(shown.targetApp.shortName) · \(pairLabel)")
          .font(.callout)
          .foregroundStyle(.secondary)
          .lineLimit(1)
        if let translation = model.sessionTranslation {
          // Never truncated: the app and pair above give way first.
          Text("· \(translation.label)")
            .font(.callout)
            .foregroundStyle(.tertiary)
            .fixedSize()
            .help(translation.help)
            .accessibilityLabel("Translation: \(translation.label)")
        }
        Spacer(minLength: 4)
        if model.isRunning {
          PanelIconButton(symbol: "pause.fill", help: "Stop listening") {
            Task { await model.stop() }
          }
        } else {
          PanelIconButton(symbol: "play.fill", help: "Start listening") {
            Task { await model.start(.keepTranscript) }
          }
          .disabled(model.isBusy)
        }
        PanelIconButton(symbol: "gearshape", help: "Settings") { model.showSettings() }
        PanelIconButton(symbol: "xmark", help: "Stop and close") { model.closePanel() }
      }
      if let message = status.errorMessage {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(message)
            .font(.caption)
            .foregroundStyle(.red)
            .lineLimit(2)
          Spacer(minLength: 4)
          Button("Restart") { Task { await model.restart() } }
            .controlSize(.small)
            .disabled(model.isBusy)
        }
      }
      if let message = model.setupMessage {
        Text(message)
          .font(.caption)
          .foregroundStyle(.orange)
          .lineLimit(3)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(.horizontal, 14)
    // The hidden title bar's strip above (safe area) already gives room, and a drag handle.
    .padding(.top, 2)
    .padding(.bottom, 8)
  }
}

extension StatusBar {
  /// The first on-device start may download speech models, which takes a while.
  fileprivate func label(for status: SessionStatus) -> String {
    if status == .starting, model.displayedSettings.engine == .onDevice {
      return "Preparing on-device speech…"
    }
    return status.label
  }
}

private struct PanelIconButton: View {
  let symbol: String
  let help: String
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 11, weight: .semibold))
        .frame(width: 22, height: 22)
        .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .foregroundStyle(.secondary)
    .help(help)
    .accessibilityLabel(help)
  }
}

// MARK: Transcript

private struct TranscriptView: View {
  /// How many lines stay on screen; older ones scroll away.
  static let visibleLines = 6
  private static let bottomID = "bottom"

  let state: SessionState
  let isFooterShown: Bool

  var body: some View {
    let lines = state.lines.suffix(Self.visibleLines)
    ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          if lines.isEmpty && state.pendingRemoteText.isEmpty {
            Text("What they say appears here, translated.")
              .font(.callout)
              .foregroundStyle(.tertiary)
          }
          ForEach(lines) { line in
            LineView(line: line)
          }
          if !state.pendingRemoteText.isEmpty {
            Text(state.pendingRemoteText)
              .font(.body)
              .italic()
              .foregroundStyle(.secondary)
              .lineSpacing(2)
          }
          if !state.terms.isEmpty {
            TermsView(terms: state.terms)
          }
          Color.clear.frame(height: 1).id(Self.bottomID)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
      }
      // Stays pinned to the newest content as it grows (partials, translations, terms) and
      // when the viewport shrinks because suggestions appear.
      .defaultScrollAnchor(.bottom)
      // Belt and braces for the discrete events: a new line, its translation landing, and
      // the sections below appearing or going. Not animated, and not on every partial.
      .onChange(of: BottomKey(lines: lines, isFooterShown: isFooterShown)) {
        proxy.scrollTo(Self.bottomID, anchor: .bottom)
      }
    }
    .frame(maxHeight: .infinity)
  }
}

/// What changes when something new lands at the bottom of the transcript.
private struct BottomKey: Equatable {
  let lastID: UUID?
  let isLastTranslated: Bool
  let isFooterShown: Bool

  init(lines: ArraySlice<TranscriptLine>, isFooterShown: Bool) {
    lastID = lines.last?.id
    isLastTranslated = lines.last?.translation != nil
    self.isFooterShown = isFooterShown
  }
}

private struct LineView: View {
  let line: TranscriptLine

  var body: some View {
    switch line.speaker {
    case .remote:
      VStack(alignment: .leading, spacing: 3) {
        Text(line.original)
          .font(.callout)
          .foregroundStyle(.secondary)
        Text(line.translation ?? "…")
          .font(.title3)
          .foregroundStyle(line.translation == nil ? .tertiary : .primary)
          .lineSpacing(3)
      }
      .fixedSize(horizontal: false, vertical: true)
    case .me:
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Text("You")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.tertiary)
        Text(line.original)
          .font(.callout)
          .foregroundStyle(.secondary)
      }
      .fixedSize(horizontal: false, vertical: true)
    }
  }
}

private struct TermsView: View {
  let terms: [TermNote]

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      ForEach(Array(terms.enumerated()), id: \.offset) { _, note in
        Label {
          Text("\(Text(note.term).fontWeight(.semibold)): \(note.explanation)")
        } icon: {
          Image(systemName: "book.closed")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}

// MARK: Suggestions

private struct SuggestionsView: View {
  let suggestions: [ReplySuggestion]
  let notice: String?
  @State private var copied: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      if !suggestions.isEmpty {
        Text("You could reply")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        ForEach(Array(suggestions.enumerated()), id: \.offset) { _, suggestion in
          suggestionRow(suggestion)
        }
      }
      if let notice {
        Label(notice, systemImage: "exclamationmark.circle")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(14)
  }

  private func suggestionRow(_ suggestion: ReplySuggestion) -> some View {
    Button {
      copy(suggestion.text)
    } label: {
      VStack(alignment: .leading, spacing: 2) {
        Text(suggestion.text)
          .font(.body)
          .foregroundStyle(.primary)
        if !suggestion.translation.isEmpty {
          Text(suggestion.translation)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
      .overlay(alignment: .topTrailing) {
        if copied == suggestion.text {
          Text("Copied")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.green.opacity(0.85), in: Capsule())
            .foregroundStyle(.white)
            .padding(5)
            .transition(.opacity)
        }
      }
      .contentShape(RoundedRectangle(cornerRadius: 8))
    }
    .buttonStyle(.plain)
    .help("Click to copy")
  }

  private func copy(_ text: String) {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
    withAnimation(.easeOut(duration: 0.15)) { copied = text }
    Task {
      try? await Task.sleep(for: .seconds(1.2))
      guard copied == text else { return }
      withAnimation(.easeOut(duration: 0.3)) { copied = nil }
    }
  }
}

// MARK: Say it

/// The "say it for me" card: the sentence to read aloud in their language, large, with Copy
/// (to paste in the call's chat); what the user said, small; and whether Akkad is still
/// listening or translating.
private struct SayItCardView: View {
  let card: SayItCard
  /// The hotkey or mic button is held.
  let isListening: Bool
  @State private var isCopied = false

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      if card.isWorking {
        Label(
          isListening ? "Listening…" : "Translating…",
          systemImage: isListening ? "mic.fill" : "ellipsis"
        )
        .font(.caption.weight(.semibold))
        .foregroundStyle(isListening ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
      }
      if !card.source.isEmpty {
        Text(card.source)
          .font(.callout)
          .foregroundStyle(.secondary)
      }
      if let translation = card.translation {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(translation)
            .font(.title2.weight(.semibold))
            .foregroundStyle(.primary)
            .lineSpacing(2)
            .frame(maxWidth: .infinity, alignment: .leading)
          Button {
            copy(translation)
          } label: {
            Label(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc")
              .font(.caption.weight(.semibold))
          }
          .buttonStyle(.borderless)
          .foregroundStyle(isCopied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
          .help("Copy to paste in the call's chat")
        }
      } else if !card.isWorking {
        Text(card.notice ?? "Couldn't translate that. Try again.")
          .font(.callout)
          .foregroundStyle(.orange)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(14)
    .onChange(of: card.translation) { isCopied = false }
  }

  private func copy(_ text: String) {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
    isCopied = true
    Task {
      try? await Task.sleep(for: .seconds(1.2))
      isCopied = false
    }
  }
}

/// The bottom line while a session runs: hold the mic (or the hotkey) to dictate, or open a
/// text field to type. Shows the one-time tip to mute the call above it.
private struct SayItFooter: View {
  let model: AppModel
  /// Kept when the field closes without submitting (for example a click into Meet).
  @State private var draft = ""
  @FocusState private var isFieldFocused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      if model.showsMuteTip {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
          Label("Mute Meet with ⌘D while you dictate", systemImage: "lightbulb")
            .font(.caption)
            .foregroundStyle(.secondary)
          Spacer(minLength: 4)
          PanelIconButton(symbol: "xmark", help: "Dismiss tip") { model.dismissMuteTip() }
        }
      }
      HStack(spacing: 8) {
        if model.isTypingSayIt {
          textField
        } else {
          HoldToTalkButton(
            isActive: model.isDictating,
            isEnabled: model.state.isMicAvailable,
            onPress: { model.pressSayIt() },
            onRelease: { model.releaseSayIt() })
          Text(model.sayItHint)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
          Spacer(minLength: 4)
          PanelIconButton(symbol: "keyboard", help: "Type to say it") {
            model.beginTypingSayIt()
          }
        }
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
  }

  private var textField: some View {
    let mine = model.displayedSettings.languagePair.mine.setupName
    return Group {
      TextField("Type in \(mine), press Return", text: $draft)
        .textFieldStyle(.plain)
        .font(.callout)
        .focused($isFieldFocused)
        .onSubmit(submit)
        .onExitCommand { model.endTypingSayIt() }
        // The panel became key just before the field appeared; focus it on the next tick.
        .task { isFieldFocused = true }
      PanelIconButton(symbol: "xmark", help: "Close") { model.endTypingSayIt() }
    }
  }

  private func submit() {
    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    if !text.isEmpty {
      model.sayItTyped(text)
      draft = ""
    }
    model.endTypingSayIt()
  }
}

/// The mic button: dictation runs while it is held down.
private struct HoldToTalkButton: View {
  let isActive: Bool
  let isEnabled: Bool
  let onPress: () -> Void
  let onRelease: () -> Void

  var body: some View {
    Image(systemName: isActive ? "mic.fill" : "mic")
      .font(.system(size: 13, weight: .semibold))
      .foregroundStyle(isActive ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
      .opacity(isEnabled ? 1 : 0.4)
      .frame(width: 26, height: 26)
      .background(isActive ? Color.red.opacity(0.15) : Color.clear, in: Circle())
      .overlay {
        if isEnabled { PressAndHoldArea(onPress: onPress, onRelease: onRelease) }
      }
      .help(isEnabled ? "Hold to say it" : "The microphone is off")
      .accessibilityElement()
      .accessibilityLabel(isActive ? "Stop and translate" : "Say it")
      .accessibilityAddTraits(.isButton)
      // VoiceOver can't hold: its action toggles dictation instead.
      .accessibilityAction {
        guard isEnabled else { return }
        if isActive { onRelease() } else { onPress() }
      }
  }
}

/// A transparent AppKit view that reports mouse down and up. A SwiftUI gesture could start a
/// window drag instead (the panel is movable by its background) and wouldn't get the first
/// click while the panel isn't key; this view takes the first click, never moves the window
/// and gets the mouse-up even when the pointer has left it.
private struct PressAndHoldArea: NSViewRepresentable {
  let onPress: () -> Void
  let onRelease: () -> Void

  func makeNSView(context: Context) -> PressAndHoldView {
    let view = PressAndHoldView()
    view.onPress = onPress
    view.onRelease = onRelease
    return view
  }

  func updateNSView(_ view: PressAndHoldView, context: Context) {
    view.onPress = onPress
    view.onRelease = onRelease
  }
}

private final class PressAndHoldView: NSView {
  var onPress: () -> Void = {}
  var onRelease: () -> Void = {}
  private var isPressed = false

  override var mouseDownCanMoveWindow: Bool { false }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func mouseDown(with event: NSEvent) {
    guard !isPressed else { return }
    isPressed = true
    onPress()
  }

  override func mouseUp(with event: NSEvent) {
    endPress()
  }

  /// Removed mid-press (the session ended): count it as a release.
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    if newWindow == nil { endPress() }
  }

  private func endPress() {
    guard isPressed else { return }
    isPressed = false
    onRelease()
  }
}
