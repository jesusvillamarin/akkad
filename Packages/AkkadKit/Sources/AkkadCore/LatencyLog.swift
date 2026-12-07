import Foundation

/// Points in a conversational turn we measure, in the order they normally happen.
public enum LatencyEvent: String, Sendable, Hashable, CaseIterable {
  case speechEnded
  case committed
  case translated
  case firstSuggestionToken
}

/// The distribution of one step's latency: median, 90th percentile and sample count.
public struct LatencyStat: Sendable, Equatable {
  public var p50: Duration
  public var p90: Duration
  public var count: Int

  public init(p50: Duration, p90: Duration, count: Int) {
    self.p50 = p50
    self.p90 = p90
    self.count = count
  }
}

/// In-memory latency marks, grouped by an id. Nothing is written to disk here; the caller
/// decides whether to persist a debug log.
///
/// The id is whatever one measurement belongs to: the session marks `committed` per turn,
/// from the end of speech in the audio; `firstSuggestionToken` per suggestion request, from
/// the press of the Suggest button, under the request's own id; and `translated` per
/// sentence, from when the sentence's last word reached the transcript. Each id has its own
/// `speechEnded`, so each event's samples count what it measures.
public actor LatencyLog {
  private var marks: [UUID: [LatencyEvent: ContinuousClock.Instant]] = [:]

  public init() {}

  /// Records `event` for `turn` (any measurement id). Marking the same event twice keeps the
  /// latest instant.
  public func mark(_ event: LatencyEvent, turn: UUID, at instant: ContinuousClock.Instant) {
    marks[turn, default: [:]][event] = instant
  }

  /// Time from `speechEnded` to each other event, keyed by the later event. Ids without a
  /// `speechEnded` mark are ignored.
  ///
  /// - p50 is the median; with an even sample count, the mean of the two middle values.
  /// - p90 is the nearest-rank percentile: the `ceil(0.9 × count)`-th smallest sample (with
  ///   fewer than 10 samples, that is the largest).
  public func summary() -> [LatencyEvent: LatencyStat] {
    var samples: [LatencyEvent: [Duration]] = [:]
    for events in marks.values {
      guard let start = events[.speechEnded] else { continue }
      for (event, instant) in events where event != .speechEnded {
        samples[event, default: []].append(start.duration(to: instant))
      }
    }
    return samples.mapValues(Self.stat)
  }

  /// The most recent sample of each event: the time from its id's `speechEnded` to the event,
  /// for the id whose event was marked last (by its instant, not by call order). Ids without a
  /// `speechEnded` mark are ignored.
  public func latest() -> [LatencyEvent: Duration] {
    var newest: [LatencyEvent: (at: ContinuousClock.Instant, sample: Duration)] = [:]
    for events in marks.values {
      guard let start = events[.speechEnded] else { continue }
      for (event, instant) in events where event != .speechEnded {
        if let current = newest[event], current.at >= instant { continue }
        newest[event] = (instant, start.duration(to: instant))
      }
    }
    return newest.mapValues(\.sample)
  }

  private static func stat(_ values: [Duration]) -> LatencyStat {
    let sorted = values.sorted()
    let middle = sorted.count / 2
    let median =
      sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    // ceil(0.9 × count) in integers, so no rounding error picks the wrong rank.
    let rank = (sorted.count * 9 + 9) / 10
    return LatencyStat(p50: median, p90: sorted[rank - 1], count: sorted.count)
  }
}
