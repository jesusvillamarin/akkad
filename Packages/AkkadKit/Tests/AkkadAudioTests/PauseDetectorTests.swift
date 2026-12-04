import Foundation
import Testing

@testable import AkkadAudio

private let rate = 16_000.0
private let perChunk = 1_600  // 100 ms

private func tone() -> AudioChunk {
  let samples = (0..<perChunk).map { i in
    Int16(0.5 * 32767 * sin(2 * Double.pi * 440 * Double(i) / rate))
  }
  return AudioChunk(samples: samples, sampleRate: rate, time: .now)
}

private func silence() -> AudioChunk {
  AudioChunk(samples: [Int16](repeating: 0, count: perChunk), sampleRate: rate, time: .now)
}

private func feed(_ detector: inout PauseDetector, _ make: () -> AudioChunk, chunks: Int)
  -> [PauseEvent]
{
  (0..<chunks).compactMap { _ in detector.feed(make()) }
}

@Suite struct PauseDetectorTests {
  @Test func fullTurnSequence() {
    var d = PauseDetector()
    #expect(feed(&d, tone, chunks: 10).isEmpty)  // 1 s tone
    #expect(feed(&d, silence, chunks: 8) == [.pause])  // 800 ms
    #expect(feed(&d, silence, chunks: 8) == [.turnEnd])  // 1600 ms total
    #expect(feed(&d, silence, chunks: 10).isEmpty)  // each event once per run
    #expect(feed(&d, tone, chunks: 1) == [.speechResumed])
    #expect(feed(&d, tone, chunks: 5).isEmpty)
  }

  @Test func shortSilenceEmitsNothing() {
    var d = PauseDetector()
    _ = feed(&d, tone, chunks: 10)
    #expect(feed(&d, silence, chunks: 6).isEmpty)  // 600 ms
    #expect(feed(&d, tone, chunks: 1).isEmpty)  // no pause happened, so nothing to resume
  }

  @Test func leadingSilenceEmitsNothing() {
    var d = PauseDetector()
    #expect(feed(&d, silence, chunks: 30).isEmpty)
  }
}
