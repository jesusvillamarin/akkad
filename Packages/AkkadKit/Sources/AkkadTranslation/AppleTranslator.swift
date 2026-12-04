import AkkadCore
import Foundation
import Translation

public enum AppleTranslatorError: Error, Equatable, Sendable {
  /// The on-device model for this direction is not installed. Akkad never downloads it
  /// mid-session; setup installs it.
  case notInstalled(source: String, target: String)
}

/// On-device translation with Apple's Translation framework (macOS 26
/// `TranslationSession(installedSource:target:)`).
///
/// Only installed language models are used; nothing is ever downloaded here. One session per
/// direction is created on first use and reused, so the model loads once.
public final class AppleTranslator: Translator {
  private let sessions = SessionCache()

  public init() {}

  /// Availability of the pair for both directions: `.unsupported` if either direction is
  /// unsupported, else `.supported` if either still needs a download, else `.installed`.
  public static func status(_ pair: LanguagePair) async -> LanguageAvailability.Status {
    let availability = LanguageAvailability()
    let statuses = [
      await availability.status(from: pair.theirs, to: pair.mine),
      await availability.status(from: pair.mine, to: pair.theirs),
    ]
    if statuses.contains(.unsupported) { return .unsupported }
    if statuses.contains(.supported) { return .supported }
    return .installed
  }

  public func translate(_ text: String, pair: LanguagePair, direction: Direction) async throws
    -> String
  {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
    return try await sessions.translate(
      text, from: direction.source(in: pair), to: direction.target(in: pair))
  }

  /// Creates the session for both directions and translates one word in each, so the first
  /// real sentence doesn't pay the model's cold start (it queues behind the warm-up at worst).
  /// A direction whose model isn't installed is skipped (nothing is downloaded).
  public func warmUp(pair: LanguagePair) async {
    async let theirsToMine = try? translate("OK", pair: pair, direction: .theirsToMine)
    async let mineToTheirs = try? translate("OK", pair: pair, direction: .mineToTheirs)
    _ = await (theirsToMine, mineToTheirs)
  }

  /// "source>target" of each direction with a loaded session, sorted. For tests.
  var loadedDirections: [String] {
    get async { await sessions.keys }
  }
}

/// One `Lane` per direction, created after checking the model is installed.
private actor SessionCache {
  private var lanes: [String: Lane] = [:]

  var keys: [String] { lanes.keys.sorted() }

  func translate(_ text: String, from source: Locale.Language, to target: Locale.Language)
    async throws -> String
  {
    let key = "\(source.minimalIdentifier)>\(target.minimalIdentifier)"
    let lane: Lane
    if let cached = lanes[key] {
      lane = cached
    } else {
      // Check first: never let a session start a download.
      let status = await LanguageAvailability().status(from: source, to: target)
      guard status == .installed else {
        throw AppleTranslatorError.notInstalled(
          source: source.minimalIdentifier, target: target.minimalIdentifier)
      }
      lane = lanes[key] ?? Lane(source: source, target: target)
      lanes[key] = lane
    }
    return try await lane.translate(text)
  }
}

/// Owns one `TranslationSession` inside a single task and feeds it requests in order.
/// `TranslationSession` is not `Sendable`, so it never leaves that task; reusing it keeps the
/// model loaded between sentences.
private final class Lane: Sendable {
  private struct Job: Sendable {
    let text: String
    let continuation: CheckedContinuation<String, Error>
  }

  private let jobs: AsyncStream<Job>.Continuation

  init(source: Locale.Language, target: Locale.Language) {
    let (stream, jobs) = AsyncStream<Job>.makeStream()
    self.jobs = jobs
    Task.detached {
      let session = TranslationSession(installedSource: source, target: target)
      for await job in stream {
        do {
          job.continuation.resume(returning: try await session.translate(job.text).targetText)
        } catch {
          job.continuation.resume(throwing: error)
        }
      }
    }
  }

  deinit { jobs.finish() }

  func translate(_ text: String) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
      jobs.yield(Job(text: text, continuation: continuation))
    }
  }
}
