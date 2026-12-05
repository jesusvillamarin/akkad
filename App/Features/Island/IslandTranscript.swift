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
      }
      ForEach(lines) { line in
        TranscriptLineView(line: line)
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
          .frame(height: 24)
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
          TranscriptLineView(line: line)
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

/// One line of the conversation. The other person's: the translation in 18 pt and the
/// original in 14 pt, dimmer, under it. The user's own: the original only, right-aligned and
/// tinted.
struct TranscriptLineView: View {
  let line: TranscriptLine

  /// The user's lane takes the orb's "me" hue.
  private static let mine = Color(.sRGB, red: 1, green: 0.55, blue: 0.5)

  var body: some View {
    switch line.speaker {
    case .remote:
      VStack(alignment: .leading, spacing: 2) {
        if let translation = line.translation {
          Text(translation)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(.primary)
        } else {
          // Translating.
          Text("…")
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(.tertiary)
        }
        Text(line.original)
          .font(.system(size: 14))
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .fixedSize(horizontal: false, vertical: true)
    case .me:
      Text(line.original)
        .font(.system(size: 15))
        .foregroundStyle(Self.mine)
        .multilineTextAlignment(.trailing)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 48)
        .fixedSize(horizontal: false, vertical: true)
    }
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
