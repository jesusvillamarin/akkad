import Foundation
import NaturalLanguage

/// One stable piece of source text, ready to be translated.
public struct SentenceUnit: Sendable, Equatable {
  public let id: UUID
  public let text: String
  /// When the sentence's final text first appeared in the partials (about when the speaker
  /// finished saying it), for sentences emitted because they stayed stable. `nil` for flushed
  /// text (pause, commit), where the caller knows better when the speech ended.
  public let completedAt: ContinuousClock.Instant?

  public init(id: UUID = UUID(), text: String, completedAt: ContinuousClock.Instant? = nil) {
    self.id = id
    self.text = text
    self.completedAt = completedAt
  }
}

/// Turns the growing partial transcript of one utterance into stable sentences.
///
/// Input semantics (matching the STT providers):
/// - `onPartial(_:at:)` receives the FULL current uncommitted text of the current utterance,
///   not a delta.
/// - `onCommitted(_:)` receives the finalized text of that utterance. The next partial starts a
///   NEW utterance, so all per-utterance state is reset after a commit.
///
/// A sentence is emitted as soon as it is complete (ends with `.`, `?`, `!`, `…` or `。`,
/// optionally followed by closing quotes/brackets) and its exact text has stayed unchanged for
/// `stableAfter`. Sentences are always emitted in order, each at most once.
///
/// Revisions: the STT may rewrite earlier words. A sentence that was already emitted is never
/// re-emitted or retracted. If a later partial no longer starts with the text that was emitted,
/// the segmenter continues from the character offset right after the emitted part (snapped
/// forward to the next whitespace if that offset falls inside a word). This is best effort: a
/// revision that changes the length of the already-emitted part can drop or repeat a few words.
public struct SentenceSegmenter: Sendable {
  public let stableAfter: Duration

  /// Latest full text of the current utterance.
  private var utterance: [Character] = []
  /// Number of leading characters of `utterance` already emitted (or flushed).
  private var emittedCount = 0
  /// Complete, not yet emitted sentences of the current remainder, in order.
  private var candidates: [Candidate] = []

  private struct Candidate: Sendable {
    var text: String
    /// Absolute character offset in `utterance` where this sentence ends (trailing space included).
    var end: Int
    /// When this exact text first appeared unchanged.
    var since: ContinuousClock.Instant
  }

  public init(stableAfter: Duration = .milliseconds(300)) {
    self.stableAfter = stableAfter
  }

  /// Text that has not been emitted yet (stable-pending sentences plus the unfinished tail).
  /// Shown as the grey "still being heard" line.
  public var pendingText: String {
    String(utterance[emittedCount...]).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// `text` is the full current text of the utterance.
  public mutating func onPartial(_ text: String, at: ContinuousClock.Instant) -> [SentenceUnit] {
    adopt(text)
    refreshCandidates(at: at)
    return drainStable(at: at)
  }

  /// Call every ~100 ms so a sentence is emitted even when no new partial arrives.
  public mutating func onTick(at: ContinuousClock.Instant) -> [SentenceUnit] {
    drainStable(at: at)
  }

  /// The utterance is final: emit everything not yet emitted and start over.
  public mutating func onCommitted(_ text: String) -> [SentenceUnit] {
    adopt(text)
    let units = flushRemainder()
    utterance = []
    emittedCount = 0
    candidates = []
    return units
  }

  /// Silence: emit everything not yet emitted, including an unfinished tail without punctuation.
  /// Later partials of the same utterance that still contain this text will not re-emit it.
  public mutating func onPause() -> [SentenceUnit] {
    flushRemainder()
  }

  // MARK: - Internals

  /// Replaces the utterance text and keeps `emittedCount` pointing right after the emitted part.
  private mutating func adopt(_ text: String) {
    let new = Array(text)
    if emittedCount > 0 {
      let prefixUnchanged =
        new.count >= emittedCount && new[..<emittedCount] == utterance[..<emittedCount]
      if !prefixUnchanged {
        // The emitted part was revised. Continue after the same character offset, never going
        // back, and never starting in the middle of a word.
        var offset = min(emittedCount, new.count)
        if offset > 0, offset < new.count, !new[offset - 1].isWhitespace, !new[offset].isWhitespace
        {
          while offset < new.count, !new[offset].isWhitespace { offset += 1 }
        }
        emittedCount = offset
      }
    }
    utterance = new
  }

  /// Rebuilds the list of complete sentences, keeping the "first seen" time of those whose
  /// text did not change (same position, same text).
  private mutating func refreshCandidates(at: ContinuousClock.Instant) {
    let split = Self.split(String(utterance[emittedCount...]))
    var rebuilt: [Candidate] = []
    for (index, sentence) in split.complete.enumerated() {
      let since: ContinuousClock.Instant
      if index < candidates.count, candidates[index].text == sentence.text {
        since = candidates[index].since
      } else {
        since = at
      }
      rebuilt.append(
        Candidate(text: sentence.text, end: emittedCount + sentence.end, since: since))
    }
    candidates = rebuilt
  }

  private mutating func drainStable(at: ContinuousClock.Instant) -> [SentenceUnit] {
    var units: [SentenceUnit] = []
    while let first = candidates.first, at - first.since >= stableAfter {
      units.append(SentenceUnit(text: first.text, completedAt: first.since))
      emittedCount = first.end
      candidates.removeFirst()
    }
    return units
  }

  /// Emits every sentence of the remainder (and the unfinished tail) regardless of stability.
  private mutating func flushRemainder() -> [SentenceUnit] {
    let split = Self.split(String(utterance[emittedCount...]))
    var units = split.complete.map { SentenceUnit(text: $0.text) }
    if !split.tail.isEmpty { units.append(SentenceUnit(text: split.tail)) }
    emittedCount = utterance.count
    candidates = []
    return units
  }

  // MARK: - Sentence detection

  private static let terminators: Set<Character> = [".", "?", "!", "…", "。", "？", "！"]
  private static let closers: Set<Character> = ["\"", "'", ")", "]", "”", "’", "»"]
  /// Abbreviations whose trailing period does not end a sentence (guard on top of NLTokenizer).
  /// Title abbreviations, matched case-sensitively so a sentence ending in a
  /// unit ("The delay was 300 ms.") still counts as finished.
  private static let abbreviations: Set<String> = [
    "Dr.", "Mr.", "Mrs.", "Ms.", "Prof.", "Sr.", "Sra.", "Srta.", "Dra.", "e.g.", "i.e.",
  ]

  private struct Split {
    var complete: [(text: String, end: Int)]
    var tail: String
  }

  /// Splits `text` into complete sentences plus the unfinished tail. Once a range does not
  /// end with terminal punctuation, everything from there on is the tail.
  private static func split(_ text: String) -> Split {
    let tokenizer = NLTokenizer(unit: .sentence)
    tokenizer.string = text
    var ranges: [Range<String.Index>] = []
    tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
      ranges.append(range)
      return true
    }

    var complete: [(text: String, end: Int)] = []
    var start = text.startIndex
    for (index, range) in ranges.enumerated() {
      let piece = text[start..<range.upperBound].trimmingCharacters(in: .whitespacesAndNewlines)
      if endsWithTerminator(piece) {
        if endsWithAbbreviation(piece) {
          if index < ranges.count - 1 { continue }  // merge with the next range
          break  // trailing "Dr." at the end: still unfinished
        }
        complete.append((piece, text.distance(from: text.startIndex, to: range.upperBound)))
        start = range.upperBound
      } else {
        break
      }
    }
    let tail = text[start...].trimmingCharacters(in: .whitespacesAndNewlines)
    return Split(complete: complete, tail: tail)
  }

  private static func endsWithTerminator(_ sentence: String) -> Bool {
    guard let last = sentence.last(where: { !closers.contains($0) }) else { return false }
    return terminators.contains(last)
  }

  private static func endsWithAbbreviation(_ sentence: String) -> Bool {
    guard let lastWord = sentence.split(whereSeparator: { $0.isWhitespace }).last else {
      return false
    }
    return abbreviations.contains(String(lastWord))
  }
}
