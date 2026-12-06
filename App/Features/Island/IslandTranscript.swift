import AkkadCore
import AkkadSession
import SwiftUI

// Calm to read: motion lives in the orb. Text changes in place (partials, translations
// landing) without animating; only a whole new line slides in.

extension AnyTransition {
  /// Entry and exit of a new line or the grey line.
  fileprivate static var islandLine: AnyTransition {
    .opacity.combined(with: .move(edge: .bottom))
  }
}

/// The live transcript: the latest lines in a window of fixed height, newest at the bottom,
/// older lines fading out at the top like subtitles. The grey line (what the other person is
/// saying and isn't a sentence yet) comes last.
struct LiveTranscript: View {
  let state: SessionState
  /// The user's language, which names the speakers.
  let language: Locale.Language
  /// Shown while there is nothing yet.
  let placeholder: String
  /// More lines than fit: the rest is clipped, so this only bounds the layout work.
  private static let renderedLines = 6
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let lines = state.lines.suffix(Self.renderedLines)
    let pending = state.pendingRemoteText
    VStack(alignment: .leading, spacing: 10) {
      if lines.isEmpty && pending.isEmpty {
        Text(placeholder)
          .font(.system(size: 14))
          .foregroundStyle(.tertiary)
          .frame(maxWidth: .infinity)
          .frame(height: IslandMetrics.transcriptHeight * 0.6)
      }
      ForEach(lines) { line in
        TranscriptLineView(line: line, language: language)
          .transition(.islandLine)
      }
      if !pending.isEmpty {
        PendingLine(text: pending)
          .transition(.islandLine)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    // Taller than the window when full: the overflow runs off the top.
    .fixedSize(horizontal: false, vertical: true)
    .frame(height: IslandMetrics.transcriptHeight, alignment: .bottom)
    .clipped()
    .mask(alignment: .top) {
      VStack(spacing: 0) {
        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
          .frame(height: 16)
        Color.black
      }
    }
    // Keyed on identity only: a partial or a translation landing never springs.
    .animation(reduceMotion ? nil : .spring(duration: 0.4, bounce: 0.1), value: lines.map(\.id))
    .animation(
      reduceMotion ? nil : .spring(duration: 0.4, bounce: 0.1), value: pending.isEmpty)
  }
}

/// The whole conversation of the session, scrollable, newest at the bottom. Follows new text
/// until the user scrolls up to read.
struct ExpandedTranscript: View {
  let state: SessionState
  let language: Locale.Language
  let placeholder: String
  @State private var position = ScrollPosition(edge: .bottom)

  var body: some View {
    let last = state.lines.last
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 14) {
        if state.lines.isEmpty && state.pendingRemoteText.isEmpty {
          Text(placeholder)
            .font(.system(size: 14))
            .foregroundStyle(.tertiary)
        }
        ForEach(state.lines) { line in
          TranscriptLineView(line: line, language: language)
        }
        if !state.pendingRemoteText.isEmpty {
          PendingLine(text: state.pendingRemoteText)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.vertical, 6)
    }
    .scrollPosition($position)
    // Text scrolling out at the edges fades instead of being cut.
    .mask {
      VStack(spacing: 0) {
        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
          .frame(height: 14)
        Color.black
        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
          .frame(height: 14)
      }
    }
    .onChange(of: last?.id) { follow() }
    .onChange(of: last?.translation) { follow() }
    .onChange(of: state.pendingRemoteText) { follow() }
  }

  private func follow() {
    if !position.isPositionedByUser { position.scrollTo(edge: .bottom) }
  }
}

/// One line of the conversation, with who said it. The other person's: "Them: " and the
/// translation in 18 pt, with the original in 14 pt, dimmer, under it. The user's own (only
/// with the microphone lane on): "You: " and what they said, quieter, as there is nothing to
/// translate. Both names are in the user's language (`SpeakerLabel`).
struct TranscriptLineView: View {
  let line: TranscriptLine
  let language: Locale.Language

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      switch line.speaker {
      case .remote:
        Text("\(name) \(translation)")
          .font(.system(size: 18, weight: .semibold))
          .foregroundStyle(.primary)
        Text(line.original)
          .font(.system(size: 14))
          .foregroundStyle(.secondary)
      case .me:
        Text("\(name) \(Text(line.original).foregroundStyle(.primary.opacity(0.8)))")
          .font(.system(size: 15, weight: .medium))
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .fixedSize(horizontal: false, vertical: true)
  }

  /// "Ellos:" in the colour of that speaker's wave.
  private var name: Text {
    Text("\(SpeakerLabel.text(for: line.speaker, in: language)):")
      .foregroundStyle(line.speaker == .me ? Color.pink : Color.blue)
  }

  /// The translation, or an ellipsis while it is on its way.
  private var translation: Text {
    guard let translation = line.translation else {
      return Text(verbatim: "…").foregroundStyle(.tertiary)
    }
    return Text(verbatim: translation)
  }
}

/// What the other person is saying right now, before it is a sentence: 14 pt, quiet. One
/// line, showing the latest words, so it never pushes the last sentence out of the window.
struct PendingLine: View {
  let text: String

  var body: some View {
    Text(text)
      .font(.system(size: 14))
      .foregroundStyle(.tertiary)
      .lineLimit(1)
      .truncationMode(.head)
      .frame(maxWidth: .infinity, alignment: .leading)
      .fixedSize(horizontal: false, vertical: true)
  }
}
