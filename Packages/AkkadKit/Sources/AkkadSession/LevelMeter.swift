import AkkadAudio
import Foundation

/// Turns a lane's audio into a smoothed 0…1 level for the orb.
///
/// A chunk's RMS level maps linearly in dB from `floorDBFS` (0) to `ceilingDBFS` (1), clamped.
/// The level rises instantly and falls by at most `releasePerSecond` of audio time, so it
/// does not flicker between chunks and the fall does not depend on how the audio was cut
/// into chunks.
struct LevelMeter: Sendable {
  /// This level or quieter reads 0 (room noise).
  static let floorDBFS: Float = -60
  /// This level or louder reads 1 (loud speech).
  static let ceilingDBFS: Float = -10
  /// How much the level may fall per second of audio: 0.15 per 100 ms.
  static let releasePerSecond: Float = 1.5

  private(set) var level: Float = 0

  /// Folds one chunk in and returns the smoothed level.
  mutating func feed(_ chunk: AudioChunk) -> Float {
    guard !chunk.samples.isEmpty else { return level }
    let target = Self.level(of: chunk)
    let floor = level - Self.releasePerSecond * Float(chunk.durationSeconds)
    level = max(target, floor, 0)
    return level
  }

  /// The chunk's own level, before smoothing.
  static func level(of chunk: AudioChunk) -> Float {
    var sum: Double = 0
    for sample in chunk.samples {
      let value = Double(sample) / 32768
      sum += value * value
    }
    let rms = (sum / Double(chunk.samples.count)).squareRoot()
    guard rms > 0 else { return 0 }
    let dBFS = Float(20 * log10(rms))
    return min(max((dBFS - floorDBFS) / (ceilingDBFS - floorDBFS), 0), 1)
  }
}

/// A `LevelMeter` and a `BandMeter` that say when a lane's levels are worth publishing: when
/// they differ from the last ones published (which start at 0, like the state), at most once
/// per `interval`. Every chunk is metered, published or not, so silence publishes nothing.
struct LevelPublisher: Sendable {
  static let interval: Duration = .milliseconds(50)

  private var meter = LevelMeter()
  private var bandMeter = BandMeter()
  private var lastPublished: ContinuousClock.Instant?
  private var published = LaneLevels.zero

  /// The smoothed levels when they are due to be published at `now`, else `nil`.
  mutating func feed(_ chunk: AudioChunk, now: ContinuousClock.Instant) -> LaneLevels? {
    let levels = LaneLevels(level: meter.feed(chunk), bands: bandMeter.feed(chunk))
    guard levels != published else { return nil }
    if let lastPublished, now - lastPublished < Self.interval { return nil }
    lastPublished = now
    published = levels
    return levels
  }
}
