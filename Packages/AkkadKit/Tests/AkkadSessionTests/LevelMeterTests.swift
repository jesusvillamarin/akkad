import AkkadAudio
import Foundation
import Testing

@testable import AkkadSession

/// A 16 kHz sine whose RMS level is `dBFS`, lasting `milliseconds`.
private func sine(dBFS: Double, milliseconds: Int = 100) -> AudioChunk {
  let rms = pow(10, dBFS / 20)
  let peak = rms * 2.0.squareRoot()
  let count = 16 * milliseconds
  let samples = (0..<count).map { index in
    Int16((peak * 32768 * sin(2 * Double.pi * 440 * Double(index) / 16_000)).rounded())
  }
  return AudioChunk(samples: samples, sampleRate: 16_000, time: .now)
}

/// A constant full-scale-ish chunk: far above the ceiling, so the level reads 1.
private func fullScale(milliseconds: Int) -> AudioChunk {
  AudioChunk(
    samples: [Int16](repeating: 30_000, count: 16 * milliseconds), sampleRate: 16_000,
    time: .now)
}

private func silence(milliseconds: Int) -> AudioChunk {
  AudioChunk(
    samples: [Int16](repeating: 0, count: 16 * milliseconds), sampleRate: 16_000, time: .now)
}

@Suite struct LevelMeterTests {
  @Test func meterMapsLoudChunkNearOne() {
    var meter = LevelMeter()
    #expect(meter.feed(sine(dBFS: -10)) >= 0.95)
  }

  @Test func meterMapsTheDecibelRangeLinearly() {
    var quiet = LevelMeter()
    #expect(abs(quiet.feed(sine(dBFS: -35)) - 0.5) < 0.02)
    var tooQuiet = LevelMeter()
    #expect(tooQuiet.feed(sine(dBFS: -70)) == 0)
    var tooLoud = LevelMeter()
    #expect(tooLoud.feed(fullScale(milliseconds: 100)) == 1)
  }

  @Test func meterSilenceIsZero() {
    var meter = LevelMeter()
    #expect(meter.feed(silence(milliseconds: 100)) == 0)
    #expect(meter.feed(AudioChunk(samples: [], sampleRate: 16_000, time: .now)) == 0)
  }

  @Test func meterReleasesGradually() {
    var meter = LevelMeter()
    _ = meter.feed(sine(dBFS: -10))
    let level = meter.feed(silence(milliseconds: 100))
    #expect(abs(level - 0.85) <= 0.02)
  }

  @Test func releaseFollowsAudioDurationNotChunkCount() {
    var coarse = LevelMeter()
    var fine = LevelMeter()
    _ = coarse.feed(fullScale(milliseconds: 100))
    _ = fine.feed(fullScale(milliseconds: 100))
    let one = coarse.feed(silence(milliseconds: 200))
    var ten: Float = 1
    for _ in 0..<20 { ten = fine.feed(silence(milliseconds: 10)) }
    #expect(abs(one - 0.7) <= 0.02)
    #expect(abs(ten - 0.7) <= 0.02)
  }

  @Test func attackIsInstant() {
    var meter = LevelMeter()
    _ = meter.feed(silence(milliseconds: 100))
    #expect(meter.feed(sine(dBFS: -10)) >= 0.95)
  }

  @Test func publisherEmitsFirstThenAtMostEveryFiftyMilliseconds() {
    var publisher = LevelPublisher()
    let start = ContinuousClock.now
    // Each chunk is louder than the last, so every level differs from the published one.
    func louder(_ step: Int) -> AudioChunk { sine(dBFS: -50 + Double(step), milliseconds: 10) }
    #expect(publisher.feed(louder(0), now: start) != nil)
    #expect(publisher.feed(louder(1), now: start + .milliseconds(10)) == nil)
    #expect(publisher.feed(louder(2), now: start + .milliseconds(49)) == nil)
    #expect(publisher.feed(louder(3), now: start + .milliseconds(50)) != nil)
    #expect(publisher.feed(louder(4), now: start + .milliseconds(60)) == nil)
  }

  @Test func publisherSkipsAnUnchangedLevel() {
    var publisher = LevelPublisher()
    let start = ContinuousClock.now
    // Silence while the published levels are already 0: nothing to publish.
    for step in 0..<5 {
      #expect(
        publisher.feed(silence(milliseconds: 100), now: start + .milliseconds(100 * step)) == nil)
    }
    let steady = sine(dBFS: -5)
    #expect(publisher.feed(steady, now: start + .seconds(1))?.level == 1)
    // Once the bands have settled on the steady tone, the same chunk is not news.
    for step in 1...5 { _ = publisher.feed(steady, now: start + .seconds(1 + step)) }
    #expect(publisher.feed(steady, now: start + .seconds(7)) == nil)
    // Falling back to 0 is a change and is published.
    #expect(publisher.feed(silence(milliseconds: 1000), now: start + .seconds(8)) == .zero)
    #expect(publisher.feed(silence(milliseconds: 100), now: start + .seconds(9)) == nil)
  }

  @Test func publisherKeepsMeteringChunksItDoesNotEmit() {
    var publisher = LevelPublisher()
    let start = ContinuousClock.now
    _ = publisher.feed(sine(dBFS: -10, milliseconds: 10), now: start)
    // 40 ms of silence arrive within the throttle window; the release still applies.
    for step in 1...4 {
      #expect(
        publisher.feed(silence(milliseconds: 10), now: start + .milliseconds(10 * step)) == nil)
    }
    let level = publisher.feed(silence(milliseconds: 10), now: start + .milliseconds(50))
    #expect(abs((level?.level ?? 0) - (1 - 0.15 * 0.5)) <= 0.03)
  }
}
