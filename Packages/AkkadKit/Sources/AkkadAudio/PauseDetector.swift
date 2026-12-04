import Foundation

public enum PauseEvent: Sendable, Equatable {
  case pause
  case turnEnd
  case speechResumed
}

/// Detects pauses and end-of-turn from a stream of audio chunks.
///
/// Loudness is the RMS dBFS of each chunk (Int16 full scale = 32768). Silence time is the sum
/// of chunk durations (samples / sampleRate, in integer nanoseconds), never wall clock, so it is deterministic.
///
/// Rules:
/// - Silence before any speech emits nothing.
/// - `.pause` once when accumulated silence first reaches `pauseAfter` after speech.
/// - `.turnEnd` once when it reaches `turnEndAfter`.
/// - `.speechResumed` on the first non-silent chunk after a `.pause` was emitted.
/// - `feed` returns at most one event. A single chunk that crosses both thresholds returns
///   `.pause` first and `.turnEnd` on the next silent chunk (no event is lost, one is delayed);
///   chunks are expected to be short (about 100 ms), so this is not an issue in practice.
public struct PauseDetector: Sendable {
  public let silenceThresholdDBFS: Float
  public let pauseAfter: Duration
  public let turnEndAfter: Duration

  private var hasSpoken = false
  private var silenceNanos: Int64 = 0
  private var pauseEmitted = false
  private var turnEndEmitted = false

  public init(
    silenceThresholdDBFS: Float = -45,
    pauseAfter: Duration = .milliseconds(700),
    turnEndAfter: Duration = .milliseconds(1500)
  ) {
    self.silenceThresholdDBFS = silenceThresholdDBFS
    self.pauseAfter = pauseAfter
    self.turnEndAfter = turnEndAfter
  }

  public mutating func feed(_ chunk: AudioChunk) -> PauseEvent? {
    guard !chunk.samples.isEmpty, chunk.sampleRate > 0 else { return nil }

    if Self.dBFS(of: chunk.samples) >= silenceThresholdDBFS {
      let wasPaused = pauseEmitted
      hasSpoken = true
      silenceNanos = 0
      pauseEmitted = false
      turnEndEmitted = false
      return wasPaused ? .speechResumed : nil
    }

    guard hasSpoken else { return nil }
    silenceNanos += Int64((Double(chunk.samples.count) * 1e9 / chunk.sampleRate).rounded())

    if !pauseEmitted && silenceNanos >= Self.nanos(pauseAfter) {
      pauseEmitted = true
      return .pause
    }
    if pauseEmitted && !turnEndEmitted && silenceNanos >= Self.nanos(turnEndAfter) {
      turnEndEmitted = true
      return .turnEnd
    }
    return nil
  }

  static func dBFS(of samples: [Int16]) -> Float {
    var sum: Double = 0
    for s in samples {
      let v = Double(s) / 32768.0
      sum += v * v
    }
    let rms = (sum / Double(samples.count)).squareRoot()
    return rms > 0 ? Float(20 * log10(rms)) : -.infinity
  }

  // Integer nanoseconds: avoids floating-point drift when summing 100 ms chunks.
  private static func nanos(_ d: Duration) -> Int64 {
    let c = d.components
    return c.seconds * 1_000_000_000 + c.attoseconds / 1_000_000_000
  }
}
