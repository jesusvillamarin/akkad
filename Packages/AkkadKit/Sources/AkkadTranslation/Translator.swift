import AkkadCore
import Foundation

/// Which way a translation goes within a `LanguagePair`.
public enum Direction: Sendable {
  /// What the other person said, into the user's language.
  case theirsToMine
  /// What the user said, into the other person's language.
  case mineToTheirs

  public func source(in pair: LanguagePair) -> Locale.Language {
    self == .theirsToMine ? pair.theirs : pair.mine
  }

  public func target(in pair: LanguagePair) -> Locale.Language {
    self == .theirsToMine ? pair.mine : pair.theirs
  }
}

/// Translates one stable piece of speech (usually a sentence).
public protocol Translator: Sendable {
  func translate(_ text: String, pair: LanguagePair, direction: Direction) async throws -> String
  /// Loads what the first translation of `pair` (both directions) would otherwise wait for.
  /// Never throws and never downloads; a session calls it at start without waiting on it.
  func warmUp(pair: LanguagePair) async
}

extension Translator {
  /// Nothing to warm (the default; a cloud translator must not pay for dummy requests).
  public func warmUp(pair: LanguagePair) async {}
}
