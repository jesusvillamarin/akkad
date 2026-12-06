import AkkadAudio
import Foundation

/// How much of a voice is in each of three bands, each 0…1: `low` is the voice's body (about
/// 100–400 Hz), `mid` its vowels (about 400–2000 Hz) and `high` its consonants and breath
/// (about 2–7 kHz). Each band is normalised against its own recent loudest, so a quiet voice
/// and a loud one both use the whole range.
public struct AudioBands: Sendable, Equatable {
  public var low: Float
  public var mid: Float
  public var high: Float

  public init(low: Float = 0, mid: Float = 0, high: Float = 0) {
    self.low = low
    self.mid = mid
    self.high = high
  }

  public static let zero = AudioBands()
}

/// A lane's loudness for the orb: the overall level (`LevelMeter`) and its bands
/// (`BandMeter`).
public struct LaneLevels: Sendable, Equatable {
  public var level: Float
  public var bands: AudioBands

  public init(level: Float = 0, bands: AudioBands = .zero) {
    self.level = level
    self.bands = bands
  }

  public static let zero = LaneLevels()
}

/// Splits a lane's audio into `AudioBands`.
///
/// Each band is two cascaded band-pass biquads, then a short energy envelope (so the reading
/// doesn't depend on where a chunk cuts a wave). At the end of each chunk a band's energy in
/// dBFS is placed in a window of `rangeDB` under a running peak: the peak jumps up to any
/// louder reading and decays by `peakDecayDBPerSecond` of audio time, but never below
/// `minimumPeakDBFS`, so room noise is not stretched to full scale. Like `LevelMeter`, a band
/// rises at once and falls by at most `releasePerSecond` of audio time, and everything runs
/// on audio time, so how the audio is cut into chunks doesn't matter.
///
/// Cheap: six biquads per sample, run on the audio pump after the audio went to the STT.
struct BandMeter: Sendable {
  /// The bands' centre frequencies, Hz.
  static let centres = (low: 200.0, mid: 900.0, high: 3500.0)
  /// The band-passes' quality factor: about two octaves wide at -3 dB per stage.
  static let quality = 1.0
  /// The energy envelope's time constant: smooths a cycle's ripple, keeps up with syllables.
  static let envelopeSeconds = 0.025
  /// A band this quiet or quieter reads 0.
  static let floorDBFS: Float = -60
  /// The running peak never falls below this: quieter audio can't read full scale.
  static let minimumPeakDBFS: Float = -36
  /// The window under the running peak that maps to 0…1.
  static let rangeDB: Float = 24
  /// How fast the running peak forgets a loud passage.
  static let peakDecayDBPerSecond: Float = 4
  /// How much a band may fall per second of audio.
  static let releasePerSecond: Float = 3
  /// Readings are rounded to this step, so a steady sound reads exactly the same each chunk
  /// (and is not published again).
  static let step: Float = 0.01

  private var sampleRate: Double = 0
  private var low = Band()
  private var mid = Band()
  private var high = Band()
  private(set) var bands = AudioBands.zero

  /// Folds one chunk in and returns the smoothed bands.
  mutating func feed(_ chunk: AudioChunk) -> AudioBands {
    guard !chunk.samples.isEmpty, chunk.sampleRate > 0 else { return bands }
    if chunk.sampleRate != sampleRate { tune(to: chunk.sampleRate) }
    let samples = chunk.samples.map { Double($0) / 32768 }
    let seconds = Float(chunk.durationSeconds)
    bands = AudioBands(
      low: low.feed(samples, seconds: seconds), mid: mid.feed(samples, seconds: seconds),
      high: high.feed(samples, seconds: seconds))
    return bands
  }

  /// Designs the filters for a sample rate (and forgets the old filter state).
  private mutating func tune(to rate: Double) {
    sampleRate = rate
    let smoothing = 1 - exp(-1 / (Self.envelopeSeconds * rate))
    low.tune(centre: Self.centres.low, rate: rate, smoothing: smoothing)
    mid.tune(centre: Self.centres.mid, rate: rate, smoothing: smoothing)
    high.tune(centre: Self.centres.high, rate: rate, smoothing: smoothing)
  }

  /// One band: the filters, its energy envelope, its running peak and its smoothed value
  /// (kept unrounded, so a release smaller than the rounding step still adds up).
  private struct Band: Sendable {
    private var first = Biquad()
    private var second = Biquad()
    private var energy = 0.0
    private var smoothing = 0.0
    private var peakDBFS = BandMeter.minimumPeakDBFS
    private var value: Float = 0

    mutating func tune(centre: Double, rate: Double, smoothing: Double) {
      // Above Nyquist the band can't exist: keep it silent rather than alias.
      let centre = min(centre, rate * 0.45)
      first = Biquad(bandPass: centre, quality: BandMeter.quality, rate: rate)
      second = first
      energy = 0
      self.smoothing = smoothing
    }

    /// Folds the chunk's samples in and returns the band's reading, rounded to `step`.
    mutating func feed(_ samples: [Double], seconds: Float) -> Float {
      for sample in samples {
        let filtered = second.process(first.process(sample))
        energy += (filtered * filtered - energy) * smoothing
      }
      let dBFS = energy > 0 ? Float(10 * log10(energy)) : -.infinity
      peakDBFS = max(
        dBFS, peakDBFS - BandMeter.peakDecayDBPerSecond * seconds, BandMeter.minimumPeakDBFS)
      let target: Float =
        dBFS < BandMeter.floorDBFS
        ? 0 : min(max((dBFS - (peakDBFS - BandMeter.rangeDB)) / BandMeter.rangeDB, 0), 1)
      value = max(target, value - BandMeter.releasePerSecond * seconds, 0)
      return (value / BandMeter.step).rounded() * BandMeter.step
    }
  }
}

/// A second-order filter section (transposed direct form II).
private struct Biquad: Sendable {
  private var b0 = 0.0
  private var b1 = 0.0
  private var b2 = 0.0
  private var a1 = 0.0
  private var a2 = 0.0
  private var z1 = 0.0
  private var z2 = 0.0

  init() {}

  /// A band-pass with 0 dB gain at `centre` (the usual audio-equaliser design).
  init(bandPass centre: Double, quality: Double, rate: Double) {
    let omega = 2 * Double.pi * centre / rate
    let alpha = sin(omega) / (2 * quality)
    let a0 = 1 + alpha
    b0 = alpha / a0
    b1 = 0
    b2 = -alpha / a0
    a1 = -2 * cos(omega) / a0
    a2 = (1 - alpha) / a0
  }

  mutating func process(_ input: Double) -> Double {
    let output = b0 * input + z1
    z1 = b1 * input - a1 * output + z2
    z2 = b2 * input - a2 * output
    return output
  }
}
