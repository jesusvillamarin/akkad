import AkkadCore
import Foundation

/// What a suggestion request knows about the conversation before the turn to answer: the
/// lines of the last few minutes verbatim, and a short summary of everything older.
public struct ConversationContext: Sendable, Equatable {
  /// A short summary of the older lines, or `nil` when there is none (yet).
  public var summary: String?
  /// The recent lines, oldest first.
  public var recent: [Segment]

  public init(summary: String? = nil, recent: [Segment] = []) {
    self.summary = summary
    self.recent = recent
  }

  /// How far back lines count as recent.
  public static let recentWindow: Duration = .seconds(300)
  /// The most characters of recent conversation, and of the turn to answer, a request carries.
  public static let maxRecentCharacters = 6000

  /// The newest `maxCharacters` of `text`, starting at a word boundary (a word cut in half is
  /// dropped). `text` itself when it fits. For a turn that has grown very long, such as a
  /// whole call heard without the microphone lane.
  public static func newest(_ text: String, maxCharacters: Int = maxRecentCharacters) -> String {
    guard text.count > maxCharacters else { return text }
    let tail = text.suffix(maxCharacters)
    let before = text[text.index(before: tail.startIndex)]
    guard !before.isWhitespace, !(tail.first?.isWhitespace ?? true),
      let space = tail.firstIndex(where: \.isWhitespace)
    else { return String(tail).trimmingCharacters(in: .whitespacesAndNewlines) }
    return String(tail[space...]).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Splits `lines` (oldest first) into the recent ones, sent word for word, and the older
  /// ones, which only go into the summary.
  ///
  /// A line is recent while its `startedAt` is within `window` of `now`, counting from the
  /// newest line backwards, and while the recent lines together stay within
  /// `maxRecentCharacters` (the cap that bounds the request, replacing a line-count limit).
  /// The first line that breaks either rule, and every line before it, is older. A single line
  /// longer than the cap is therefore older too.
  public static func split(
    _ lines: [Segment], now: ContinuousClock.Instant,
    window: Duration = ConversationContext.recentWindow,
    maxRecentCharacters: Int = ConversationContext.maxRecentCharacters
  ) -> (recent: [Segment], older: [Segment]) {
    var firstRecent = lines.endIndex
    var characters = 0
    for index in lines.indices.reversed() {
      let line = lines[index]
      guard now - line.startedAt <= window else { break }
      characters += line.text.count
      guard characters <= maxRecentCharacters else { break }
      firstRecent = index
    }
    return (Array(lines[firstRecent...]), Array(lines[..<firstRecent]))
  }
}
