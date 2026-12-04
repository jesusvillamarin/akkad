/// A block of mono 16-bit PCM audio at a known sample rate.
public struct AudioChunk: Sendable {
  public let samples: [Int16]
  public let sampleRate: Double
  public let time: ContinuousClock.Instant

  public init(samples: [Int16], sampleRate: Double, time: ContinuousClock.Instant) {
    self.samples = samples
    self.sampleRate = sampleRate
    self.time = time
  }

  /// Audio duration in seconds, derived from the sample count (never wall clock).
  public var durationSeconds: Double {
    sampleRate > 0 ? Double(samples.count) / sampleRate : 0
  }
}
