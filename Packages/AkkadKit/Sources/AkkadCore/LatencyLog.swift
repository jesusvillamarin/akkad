import Foundation

/// Points in a conversational turn we measure, in the order they normally happen.
public enum LatencyEvent: String, Sendable, Hashable, CaseIterable {
  case speechEnded
  case committed
  case translated
  case firstSuggestionToken
}

/// In-memory per-turn latency marks. Nothing is written to disk here; the caller decides whether
/// to persist a debug log.
public actor LatencyLog {
  private var marks: [UUID: [LatencyEvent: ContinuousClock.Instant]] = [:]

  public init() {}

  /// Records `event` for `turn`. Marking the same event twice keeps the latest instant.
  public func mark(_ event: LatencyEvent, turn: UUID, at instant: ContinuousClock.Instant) {
    marks[turn, default: [:]][event] = instant
  }

  /// Median (p50) time from `speechEnded` to each other event, keyed by the later event.
  /// Turns without a `speechEnded` mark are ignored. With an even sample count the median is the
  /// mean of the two middle values.
  public func summary() -> [LatencyEvent: Duration] {
    var samples: [LatencyEvent: [Duration]] = [:]
    for events in marks.values {
      guard let start = events[.speechEnded] else { continue }
      for (event, instant) in events where event != .speechEnded {
        samples[event, default: []].append(start.duration(to: instant))
      }
    }
    return samples.mapValues(Self.median)
  }

  private static func median(_ values: [Duration]) -> Duration {
    let sorted = values.sorted()
    let middle = sorted.count / 2
    if sorted.count.isMultiple(of: 2) {
      return (sorted[middle - 1] + sorted[middle]) / 2
    }
    return sorted[middle]
  }
}
