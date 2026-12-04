import AVFoundation
import Foundation
import Testing

@testable import AkkadAudio

private func makeStereoFloatSine(
  seconds: Double, rate: Double, freq: Double = 440, amp: Float = 0.5
) -> AVAudioPCMBuffer {
  // float32, non-interleaved
  let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
  let frames = AVAudioFrameCount(seconds * rate)
  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
  buffer.frameLength = frames
  for ch in 0..<2 {
    let data = buffer.floatChannelData![ch]
    for i in 0..<Int(frames) {
      data[i] = amp * Float(sin(2 * Double.pi * freq * Double(i) / rate))
    }
  }
  return buffer
}

private func rms(_ samples: [Int16]) -> Double {
  let sum = samples.reduce(0.0) { $0 + (Double($1) / 32768) * (Double($1) / 32768) }
  return (sum / Double(samples.count)).squareRoot()
}

@Suite struct ResamplerTests {
  @Test func stereo48kFloatBecomesMono16kInt16() throws {
    let resampler = Resampler()
    let now = ContinuousClock.now
    let chunk = try resampler.convert(makeStereoFloatSine(seconds: 1, rate: 48_000), at: now)
    // Converter filter latency may leave a few samples inside; flush drains them.
    let tail = try resampler.flush(at: now)
    let total = chunk.samples.count + tail.samples.count

    #expect(abs(total - 16_000) <= 1)
    #expect(chunk.sampleRate == 16_000)
    #expect(chunk.time == now)

    let expectedRMS = 0.5 / 2.0.squareRoot()  // sine amplitude 0.5
    let actual = rms(chunk.samples + tail.samples)
    #expect(abs(actual - expectedRMS) / expectedRMS < 0.05)
  }

  @Test func reconfiguresWhenInputFormatChanges() throws {
    let resampler = Resampler()
    let now = ContinuousClock.now
    let a = try resampler.convert(makeStereoFloatSine(seconds: 0.5, rate: 48_000), at: now)
    let b = try resampler.convert(makeStereoFloatSine(seconds: 0.5, rate: 44_100), at: now)
    // The converter may hold back up to a few thousand input frames; never more than 20 %.
    #expect((6_400...8_100).contains(a.samples.count))
    #expect((6_400...8_100).contains(b.samples.count))
    #expect(abs(rms(b.samples) - 0.5 / 2.0.squareRoot()) < 0.02)
  }

  @Test func monoInt16PassesThroughAtTargetRate() throws {
    let format = AVAudioFormat(
      commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600)!
    buffer.frameLength = 1_600
    for i in 0..<1_600 { buffer.int16ChannelData![0][i] = Int16(i % 100) }
    let chunk = try Resampler().convert(buffer, at: .now)
    #expect(chunk.samples.count == 1_600)
    #expect(chunk.samples == (0..<1_600).map { Int16($0 % 100) })
  }
}
