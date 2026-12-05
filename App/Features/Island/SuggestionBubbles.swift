import AkkadAssist
import AppKit
import SwiftUI

/// The reply suggestions as glass bubbles under the island, appearing one by one as they
/// stream: the line to say in their language (15 pt) and its translation (12 pt, dimmer).
/// Click copies; a copied one fades away. ✕ dismisses them all, and the next request clears
/// them anyway. A notice ("Nothing to answer yet", "Check your Anthropic key") sits below.
struct SuggestionBubbles: View {
  let suggestions: [ReplySuggestion]
  /// Texts already copied: their bubbles are gone.
  let used: Set<String>
  let notice: String?
  let onUse: @MainActor (String) -> Void
  let onDismiss: @MainActor () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    // Copied replies are gone: with none left (and no notice) nothing, ✕ included, remains.
    if suggestions.contains(where: { !used.contains($0.text) }) || notice != nil {
      GlassEffectContainer(spacing: IslandMetrics.bubbleGap) {
        VStack(spacing: IslandMetrics.bubbleGap) {
          // Identified by position: a reply's text changes while it streams in.
          ForEach(Array(suggestions.enumerated()), id: \.offset) { _, suggestion in
            if !used.contains(suggestion.text) {
              SuggestionBubble(suggestion: suggestion, onUse: onUse)
                .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .top)))
            }
          }
          if let notice {
            Label(notice, systemImage: "exclamationmark.circle")
              .font(.system(size: 13))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 14)
              .frame(height: IslandMetrics.noticeHeight)
              .islandGlass(in: Capsule())
              .transition(.opacity)
          }
        }
      }
      .frame(width: IslandMetrics.width)
      .overlay(alignment: .topTrailing) {
        Button(action: onDismiss) {
          Image(systemName: "xmark")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.secondary)
            .frame(width: 22, height: 22)
            .islandGlass(in: Circle(), isInteractive: true)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Dismiss")
        .accessibilityLabel("Dismiss suggestions")
      }
      .animation(
        reduceMotion ? nil : IslandMetrics.spring, value: suggestions.count
      )
      .animation(reduceMotion ? nil : IslandMetrics.spring, value: used)
    }
  }
}

private struct SuggestionBubble: View {
  let suggestion: ReplySuggestion
  let onUse: @MainActor (String) -> Void
  @State private var isCopied = false

  var body: some View {
    Button {
      copy()
    } label: {
      VStack(alignment: .leading, spacing: 2) {
        Text(suggestion.text)
          .font(.system(size: 15))
          .foregroundStyle(.primary)
          .lineLimit(2)
        if !suggestion.translation.isEmpty {
          Text(suggestion.translation)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
      }
      .multilineTextAlignment(.leading)
      .padding(.horizontal, 18)
      .padding(.vertical, 10)
      .frame(minWidth: 140, maxWidth: IslandMetrics.width - 88, alignment: .leading)
      .frame(maxHeight: IslandMetrics.bubbleHeight)
      .overlay(alignment: .topTrailing) {
        if isCopied {
          Text("Copied")
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(.green.opacity(0.85), in: Capsule())
            .foregroundStyle(.white)
            .padding(8)
            .transition(.opacity)
        }
      }
      .islandGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous), isInteractive: true)
      .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
    .buttonStyle(.plain)
    .help("Click to copy")
    .accessibilityHint("Copies the reply")
  }

  private func copy() {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(suggestion.text, forType: .string)
    withAnimation(.easeOut(duration: 0.15)) { isCopied = true }
    // The model hides it a moment later.
    onUse(suggestion.text)
  }
}

// MARK: Term chips

/// The jargon the last request explained, as small chips on the trailing side of the island.
/// Hover (or a click) shows the explanation in a callout drawn inside the island's own
/// window. Never a popover: that is a window of its own, which could take focus from the call.
///
/// The row is as wide as the island's content: when the terms don't fit, they share the room
/// and each shows an ellipsis, so the row never overflows.
struct TermChipRow: View {
  let terms: [TermNote]
  /// The explanation opens below the row instead of above it: the row is above the
  /// transcript when the island opened upward.
  let calloutBelow: Bool
  /// The chip whose explanation shows.
  @State private var shown: Int?
  @State private var pending: Task<Void, Never>?

  init(terms: [TermNote], calloutBelow: Bool = false) {
    self.terms = terms
    self.calloutBelow = calloutBelow
  }

  var body: some View {
    HStack(spacing: 6) {
      Spacer(minLength: 0)
      ForEach(Array(terms.enumerated()), id: \.offset) { index, note in
        chip(note)
          .onHover { setHovered($0, index: index) }
          .onTapGesture { shown = shown == index ? nil : index }
      }
    }
    .frame(height: IslandMetrics.chipRowHeight)
    .overlay(alignment: calloutBelow ? .topTrailing : .bottomTrailing) {
      if let shown, terms.indices.contains(shown) {
        callout(terms[shown])
          // Beside the row, inside the island (over the transcript, which is taller).
          .offset(y: (calloutBelow ? 1 : -1) * (IslandMetrics.chipRowHeight + 6))
          .transition(.opacity)
          .allowsHitTesting(false)
      }
    }
    .animation(.easeOut(duration: 0.15), value: shown)
    .transition(.opacity)
  }

  private func chip(_ note: TermNote) -> some View {
    Label {
      Text(note.term)
        .lineLimit(1)
        .truncationMode(.tail)
    } icon: {
      Image(systemName: "book.closed")
    }
    .font(.system(size: 12, weight: .medium))
    .foregroundStyle(.secondary)
    .padding(.horizontal, 10)
    .frame(height: IslandMetrics.chipRowHeight)
    .background(.primary.opacity(0.1), in: Capsule())
    .contentShape(Capsule())
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(note.term): \(note.explanation)")
  }

  private func callout(_ note: TermNote) -> some View {
    Text("\(Text(note.term).fontWeight(.semibold)): \(note.explanation)")
      .font(.system(size: 13))
      .foregroundStyle(.primary)
      .lineLimit(3)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: 300, alignment: .leading)
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      // Solid enough to read over the transcript it covers.
      .background(
        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .fill(Color(nsColor: .windowBackgroundColor).opacity(0.94))
      )
      .overlay(
        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .strokeBorder(.primary.opacity(0.15), lineWidth: 0.5)
      )
      .shadow(color: .black.opacity(0.25), radius: 8, y: 2)
  }

  /// The explanation opens after a short hover, so passing over a chip doesn't flash it.
  private func setHovered(_ hovered: Bool, index: Int) {
    pending?.cancel()
    if hovered {
      pending = Task {
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        shown = index
      }
    } else if shown == index {
      shown = nil
    }
  }
}
