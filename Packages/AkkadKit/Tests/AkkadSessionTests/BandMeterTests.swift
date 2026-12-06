import AkkadAudio
import Foundation
import Testing

@testable import AkkadSession

/// A 16 kHz chunk: the sum of sines at `hertz`, each with an RMS level of `dBFS`.
private func tones(_ hertz: [Double], dBFS: Double, milliseconds: Int = 100) -> AudioChunk {
  let peak = pow(10, dBFS / 20) * 2.0.squareRoot()
  let count = 16 * milliseconds
  let samples = (0..<count).map { index in
    let time = Double(index) / 16_000
    let value = hertz.reduce(0) { $0 + peak * sin(2 * Double.pi * $1 * time) }
    return Int16(min(max((value * 32768).rounded(), -32768), 32767))
  }
  return AudioChunk(samples: samples, sampleRate: 16_000, time: .now)
}

private func silence(milliseconds: Int) -> AudioChunk {
  AudioChunk(
    samples: [Int16](repeating: 0, count: 16 * milliseconds), sampleRate: 16_000, time: .now)
}

/// One tone per band, so every band has heard its loudest at `dBFS`.
private func voice(dBFS: Double, milliseconds: Int = 100) -> AudioChunk {
  tones([150, 900, 4500], dBFS: dBFS, milliseconds: milliseconds)
}

/// Feeds `chunk` repeatedly for `milliseconds` of audio and returns the last reading.
private func feed(
  _ meter: inout BandMeter, _ chunk: AudioChunk, forMilliseconds milliseconds: Int
) -> AudioBands {
  var bands = AudioBands.zero
  let chunkMilliseconds = Int((chunk.durationSeconds * 1000).rounded())
  for _ in 0..<(milliseconds / chunkMilliseconds) { bands = meter.feed(chunk) }
  return bands
}

@Suite struct BandMeterTests {
  @Test func silenceIsZero() {
    var meter = BandMeter()
    #expect(meter.feed(silence(milliseconds: 100)) == .zero)
    #expect(meter.feed(AudioChunk(samples: [], sampleRate: 16_000, time: .now)) == .zero)
  }

  @Test func aSteadyDirectCurrentIsNotVoice() {
    // No band hears a constant offset (the filters are band-passes).
    var meter = BandMeter()
    let offset = AudioChunk(
      samples: [Int16](repeating: 8000, count: 1600), sampleRate: 16_000, time: .now)
    let bands = feed(&meter, offset, forMilliseconds: 500)
    #expect(bands.low < 0.05 && bands.mid < 0.05 && bands.high < 0.05)
  }

  @Test func eachToneLightsItsOwnBand() {
    for (hertz, band) in [(150.0, \AudioBands.low), (900, \.mid), (4500, \.high)] {
      var meter = BandMeter()
      // Every band has heard a voice, so each is normalised to the same loudness...
      _ = feed(&meter, voice(dBFS: -20), forMilliseconds: 300)
      // ...then one tone alone, as loud: its band stays full, the others fall away.
      let bands = feed(&meter, tones([hertz], dBFS: -20), forMilliseconds: 600)
      #expect(bands[keyPath: band] > 0.85, "\(hertz) Hz")
      let others = [\AudioBands.low, \.mid, \.high].filter { $0 != band }
      for other in others { #expect(bands[keyPath: other] < 0.3, "\(hertz) Hz leaks") }
    }
  }

  @Test func aQuietVoiceAfterALoudOneFillsTheRangeAsThePeakDecays() {
    var meter = BandMeter()
    _ = feed(&meter, voice(dBFS: -14), forMilliseconds: 500)
    // 16 dB quieter: dim at first, against the loud peak...
    let early = feed(&meter, voice(dBFS: -30), forMilliseconds: 500)
    #expect(early.mid < 0.5)
    // ...and full again once the running peak has come down to it.
    let late = feed(&meter, voice(dBFS: -30), forMilliseconds: 6000)
    #expect(late.mid > 0.9)
  }

  @Test func roomNoiseIsNotStretchedToFullScale() {
    // The running peak never falls below a floor, so a whisper of noise stays dim.
    var meter = BandMeter()
    let bands = feed(&meter, voice(dBFS: -56), forMilliseconds: 10_000)
    #expect(bands.low < 0.3 && bands.mid < 0.3 && bands.high < 0.3)
  }

  @Test func releaseAndPeakDecayFollowAudioDurationNotChunkCount() {
    var coarse = BandMeter()
    var fine = BandMeter()
    _ = feed(&coarse, voice(dBFS: -14, milliseconds: 100), forMilliseconds: 500)
    _ = feed(&fine, voice(dBFS: -14, milliseconds: 10), forMilliseconds: 500)
    // The same quieter audio, cut into 100 ms or 10 ms chunks, reads the same.
    let one = feed(&coarse, voice(dBFS: -29, milliseconds: 100), forMilliseconds: 2000)
    let many = feed(&fine, voice(dBFS: -29, milliseconds: 10), forMilliseconds: 2000)
    #expect(abs(one.mid - many.mid) < 0.03)
    #expect(abs(one.low - many.low) < 0.03)
    // And silence falls away at the same rate.
    let coarseQuiet = feed(&coarse, silence(milliseconds: 100), forMilliseconds: 200)
    let fineQuiet = feed(&fine, silence(milliseconds: 10), forMilliseconds: 200)
    #expect(abs(coarseQuiet.high - fineQuiet.high) < 0.03)
    #expect(coarseQuiet.high > 0 && coarseQuiet.high < one.high)
  }

  @Test func releaseStillFallsInVeryShortChunks() {
    // A 1 ms chunk releases less than the readings' rounding step: the fall must not stall.
    var meter = BandMeter()
    _ = meter.feed(voice(dBFS: -20))
    let tiny = AudioChunk(samples: [Int16](repeating: 0, count: 16), sampleRate: 16_000, time: .now)
    var bands = AudioBands.zero
    for _ in 0..<500 { bands = meter.feed(tiny) }
    #expect(bands == .zero)
  }

  @Test func attackIsInstantAndReleaseIsGradual() {
    var meter = BandMeter()
    #expect(meter.feed(voice(dBFS: -20)).mid > 0.9)
    let after = meter.feed(silence(milliseconds: 100))
    #expect(abs(after.mid - (1 - BandMeter.releasePerSecond * 0.1)) < 0.05)
  }
}

@Suite struct LanePublisherTests {
  @Test func publishesTheBandsWithTheLevel() {
    var publisher = LevelPublisher()
    let published = publisher.feed(voice(dBFS: -20), now: .now)
    #expect(published?.level ?? 0 > 0.7)
    #expect(published?.bands.mid ?? 0 > 0.9)
  }

  @Test func aBandChangeAloneIsPublished() {
    var publisher = LevelPublisher()
    let start = ContinuousClock.now
    _ = publisher.feed(tones([150], dBFS: -20), now: start)
    // About as loud overall, but the voice moved to another band: worth publishing.
    let moved = publisher.feed(tones([4500], dBFS: -20), now: start + .milliseconds(100))
    #expect(moved?.bands.high ?? 0 > 0.9)
  }

  @Test func silenceAfterSilencePublishesNothing() {
    var publisher = LevelPublisher()
    let start = ContinuousClock.now
    #expect(publisher.feed(silence(milliseconds: 100), now: start) == nil)
    #expect(publisher.feed(silence(milliseconds: 100), now: start + .seconds(1)) == nil)
  }
}
