import Testing

@testable import AkkadAudio

private let rate = 16_000.0

private func zeros(ms: Int = 100) -> AudioChunk {
  AudioChunk(
    samples: [Int16](repeating: 0, count: Int(rate) * ms / 1_000), sampleRate: rate, time: .now)
}

private func sound() -> AudioChunk {
  var samples = [Int16](repeating: 0, count: 1_600)
  samples[800] = 1  // a single non-zero sample is enough
  return AudioChunk(samples: samples, sampleRate: rate, time: .now)
}

/// One feed, outside `#expect` (the macro cannot call a mutating method).
private func feed(_ diagnoser: inout SilenceDiagnoser, _ chunk: AudioChunk, playing: Bool = true)
  -> Bool
{
  diagnoser.feed(chunk: chunk, appIsPlaying: playing)
}

/// Feeds `seconds` of zeros in 100 ms chunks and returns the last answer.
private func feedZeros(_ diagnoser: inout SilenceDiagnoser, seconds: Double, playing: Bool)
  -> Bool
{
  var result = false
  for _ in 0..<Int((seconds * 10).rounded()) {
    result = diagnoser.feed(chunk: zeros(), appIsPlaying: playing)
  }
  return result
}

@Suite struct SilenceDiagnoserTests {
  @Test func fiveSecondsOfZerosWhileAppPlaysSuggestsDeniedPermission() {
    var diagnoser = SilenceDiagnoser()
    #expect(!feedZeros(&diagnoser, seconds: 4.9, playing: true))
    #expect(feedZeros(&diagnoser, seconds: 0.1, playing: true))
    #expect(feedZeros(&diagnoser, seconds: 1, playing: true))  // stays true while it lasts
  }

  @Test func zerosWhileAppIsNotPlayingAreNormal() {
    var diagnoser = SilenceDiagnoser()
    #expect(!feedZeros(&diagnoser, seconds: 10, playing: false))
  }

  @Test func oneNonZeroChunkResets() {
    var diagnoser = SilenceDiagnoser()
    #expect(!feedZeros(&diagnoser, seconds: 4, playing: true))
    #expect(!feed(&diagnoser, sound()))
    #expect(!feedZeros(&diagnoser, seconds: 4, playing: true))
    #expect(feedZeros(&diagnoser, seconds: 1, playing: true))
  }

  @Test func appStoppingResets() {
    var diagnoser = SilenceDiagnoser()
    #expect(feedZeros(&diagnoser, seconds: 5, playing: true))
    #expect(!feed(&diagnoser, zeros(), playing: false))
    #expect(!feedZeros(&diagnoser, seconds: 4, playing: true))
  }

  @Test func countsAudioDurationNotChunks() {
    var diagnoser = SilenceDiagnoser(window: .seconds(1))
    // 10 ms chunks, as the tap delivers them: 99 are not enough, 100 are.
    for _ in 0..<99 { #expect(!feed(&diagnoser, zeros(ms: 10))) }
    #expect(feed(&diagnoser, zeros(ms: 10)))
  }

  @Test func emptyChunkChangesNothing() {
    var diagnoser = SilenceDiagnoser(window: .seconds(1))
    let empty = AudioChunk(samples: [], sampleRate: rate, time: .now)
    #expect(!feed(&diagnoser, empty))
    #expect(feedZeros(&diagnoser, seconds: 1, playing: true))
    #expect(feed(&diagnoser, empty))
  }
}
