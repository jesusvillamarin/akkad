import AkkadSession
import AppKit
import SwiftUI

/// The say-it text field of the Typing layout. Return translates what was typed into the
/// other person's language (the card under it shows the result) and clears the field;
/// Escape closes the field and hands focus back to the call.
struct SayItField: View {
  /// The user's language, from the language pair.
  let language: String
  /// Lives in the island, so text typed and not sent survives a click into another app.
  @Binding var draft: String
  let onSubmit: @MainActor (String) -> Void
  let onClose: @MainActor () -> Void
  @FocusState private var isFocused: Bool

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "translate")
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.secondary)
      TextField("Type in \(language), press Return", text: $draft)
        .textFieldStyle(.plain)
        .font(.system(size: 15))
        .focused($isFocused)
        .onSubmit(submit)
        .onExitCommand(perform: onClose)
        // The panel became key just before the field appeared; focus it on the next tick.
        .task { isFocused = true }
    }
    .padding(.horizontal, 14)
    .frame(height: IslandMetrics.fieldHeight)
    .background(.primary.opacity(0.08), in: Capsule())
  }

  private func submit() {
    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    onSubmit(text)
    draft = ""
  }
}

/// The "say it for me" card: the sentence to read aloud in their language at 22 pt, with
/// Copy (to paste in the call's chat); what the user said, small; and whether Akkad is still
/// listening or translating. Also shown for ⌥Space dictation, outside the Typing layout.
struct SayItCardView: View {
  let card: SayItCard
  /// The say-it hotkey is held.
  let isListening: Bool
  /// The one-time tip to mute the call while dictating.
  let showsMuteTip: Bool
  let onDismiss: @MainActor () -> Void
  let onDismissTip: @MainActor () -> Void
  @State private var isCopied = false

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      if card.isWorking {
        Label(
          isListening ? "Listening…" : "Translating…",
          systemImage: isListening ? "mic.fill" : "ellipsis"
        )
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(isListening ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
      }
      if !card.source.isEmpty {
        Text(card.source)
          .font(.system(size: 14))
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      if let translation = card.translation {
        Text(translation)
          .font(.system(size: 22, weight: .semibold))
          .foregroundStyle(.primary)
          .lineLimit(3)
          // Leaves room for the buttons.
          .padding(.trailing, 56)
      } else if !card.isWorking {
        Text(card.notice ?? "Couldn't translate that. Try again.")
          .font(.system(size: 14))
          .foregroundStyle(.orange)
      }
      if card.isWorking && isListening && showsMuteTip {
        HStack(spacing: 6) {
          Label("Mute Meet with ⌘D while you dictate", systemImage: "lightbulb")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
          Button(action: onDismissTip) {
            Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
          }
          .buttonStyle(.plain)
          .foregroundStyle(.tertiary)
          .accessibilityLabel("Dismiss tip")
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .topLeading)
    .padding(12)
    .frame(height: IslandMetrics.cardHeight, alignment: .topLeading)
    .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    .overlay(alignment: .topTrailing) {
      HStack(spacing: 2) {
        if let translation = card.translation {
          cardButton(
            symbol: isCopied ? "checkmark" : "doc.on.doc",
            help: "Copy to paste in the call's chat"
          ) { copy(translation) }
        }
        cardButton(symbol: "xmark", help: "Dismiss", action: onDismiss)
      }
      .padding(6)
    }
    .onChange(of: card.translation) { isCopied = false }
  }

  private func cardButton(symbol: String, help: String, action: @escaping () -> Void)
    -> some View
  {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.secondary)
        .frame(width: 24, height: 24)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(help)
    .accessibilityLabel(help)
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
