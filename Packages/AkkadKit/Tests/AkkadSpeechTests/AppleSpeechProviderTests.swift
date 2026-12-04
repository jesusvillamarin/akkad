import AVFoundation
import AkkadAudio
import Foundation
import Testing

@testable import AkkadSpeech

// MARK: - Word error rate

/// Word-level Levenshtein distance divided by the reference word count. Case and punctuation
/// are ignored. An empty reference scores 0 against an empty hypothesis, else 1.
func wordErrorRate(_ reference: String, _ hypothesis: String) -> Double {
  let ref = normalizedWords(reference)
  let hyp = normalizedWords(hypothesis)
  guard !ref.isEmpty else { return hyp.isEmpty ? 0 : 1 }
  guard !hyp.isEmpty else { return 1 }

  // Single-row dynamic programming over hypothesis words.
  var previous = Array(0...hyp.count)
  for i in 1...ref.count {
    var current = [i] + Array(repeating: 0, count: hyp.count)
    for j in 1...hyp.count {
      let substitution = previous[j - 1] + (ref[i - 1] == hyp[j - 1] ? 0 : 1)
      current[j] = min(substitution, previous[j] + 1, current[j - 1] + 1)
    }
    previous = current
  }
  return Double(previous[hyp.count]) / Double(ref.count)
}

private func normalizedWords(_ text: String) -> [String] {
  let stripped = text.lowercased().unicodeScalars.filter {
    !CharacterSet.punctuationCharacters.contains($0) && !CharacterSet.symbols.contains($0)
  }
  return String(String.UnicodeScalarView(stripped))
    .split(whereSeparator: { $0.isWhitespace })
    .map(String.init)
}

@Suite struct WordErrorRateTests {
  @Test func identicalTextIsZero() {
    #expect(wordErrorRate("we need to refactor", "we need to refactor") == 0)
  }

  @Test func caseAndPunctuationAreIgnored() {
    #expect(wordErrorRate("Hello, world! It's fine.", "hello world its fine") == 0)
  }

  @Test func oneSubstitutionInFourWordsIsAQuarter() {
    #expect(wordErrorRate("we need to refactor", "we need to restart") == 0.25)
  }

  @Test func deletionAndInsertionEachCountOnce() {
    #expect(wordErrorRate("we need to refactor", "we need refactor") == 0.25)
    #expect(wordErrorRate("we need to refactor", "we really need to refactor") == 0.25)
  }

  @Test func emptyInputs() {
    #expect(wordErrorRate("", "") == 0)
    #expect(wordErrorRate("", "hello") == 1)
    #expect(wordErrorRate("hello there", "") == 1)
  }
}

// MARK: - Apple provider against a recorded fixture

private let english = Locale.Language(identifier: "en")

/// Repo root is five levels up: file -> AkkadSpeechTests -> Tests -> AkkadKit -> Packages -> root.
private func fixtureURL(_ name: String) -> URL {
  URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()  // Tests/AkkadSpeechTests
    .deletingLastPathComponent()  // Tests
    .deletingLastPathComponent()  // Packages/AkkadKit
    .deletingLastPathComponent()  // Packages
    .deletingLastPathComponent()  // repo root
    .appendingPathComponent("Fixtures/audio")
    .appendingPathComponent(name)
}

/// The fixture test never downloads a model: it runs only when the files exist and the
/// on-device English model is already installed.
private func englishFixtureAndModelAvailable() async -> Bool {
  let files = ["en-01.wav", "en-01.txt"].map { fixtureURL($0).path }
  guard files.allSatisfy({ FileManager.default.fileExists(atPath: $0) }) else { return false }
  guard await AppleSpeechProvider.isSupported(english) else { return false }
  return await AppleSpeechProvider.isInstalled(english)
}

/// Decodes a WAV of any format into mono Int16 at 16 kHz.
private func loadMono16k(_ url: URL) throws -> [Int16] {
  let file = try AVAudioFile(forReading: url)
  let buffer = try #require(
    AVAudioPCMBuffer(
      pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
  try file.read(into: buffer)
  let resampler = Resampler(targetRate: 16_000)
  let now = ContinuousClock.now
  return try resampler.convert(buffer, at: now).samples + resampler.flush(at: now).samples
}

@Suite struct AppleSpeechProviderTests {
  @Test(
    .enabled("needs Fixtures/audio/en-01.wav + .txt and the installed on-device English model") {
      await englishFixtureAndModelAvailable()
    },
    .timeLimit(.minutes(2))
  )
  func transcribesEnglishFixture() async throws {
    let samples = try loadMono16k(fixtureURL("en-01.wav"))
    let reference = try String(contentsOf: fixtureURL("en-01.txt"), encoding: .utf8)
    #expect(!samples.isEmpty)

    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await AppleSpeechProvider().start(language: english, audio: audio)

    // 100 ms chunks, paced at 2x real time so volatile results have room to appear.
    let feeder = Task {
      for start in stride(from: 0, to: samples.count, by: 1_600) {
        let slice = Array(samples[start..<min(start + 1_600, samples.count)])
        audioContinuation.yield(AudioChunk(samples: slice, sampleRate: 16_000, time: .now))
        try? await Task.sleep(for: .milliseconds(50))
      }
      audioContinuation.finish()
    }

    var partials = 0
    var committed: [String] = []
    for await event in events {
      switch event {
      case .partial: partials += 1
      case .committed(let text): committed.append(text)
      case .turnEnded, .connectionLost, .reconnected, .failed: break
      }
    }
    await feeder.value

    let hypothesis = committed.joined(separator: " ")
    let wer = wordErrorRate(reference, hypothesis)
    #expect(partials > 0)
    #expect(wer <= 0.25, "WER \(wer) for: \(hypothesis)")
  }
}

@Suite struct AppleSpeechPrepareTests {
  @Test(.timeLimit(.minutes(1))) func preparingAnUnsupportedLanguageThrowsWithoutDownloading()
    async
  {
    // Klingon has no on-device model: `prepare` must say so (or that speech is unavailable).
    let klingon = Locale.Language(identifier: "tlh")
    await #expect {
      try await AppleSpeechProvider.prepare(klingon)
    } throws: { error in
      guard let error = error as? AppleSpeechError else { return false }
      return error == .unavailable || error == .unsupportedLanguage(klingon.maximalIdentifier)
    }
    #expect(await !AppleSpeechProvider.isInstalled(klingon))
  }

  @Test(
    .enabled("needs the installed on-device English model") {
      await AppleSpeechProvider.isInstalled(english)
    },
    .timeLimit(.minutes(1))
  )
  func preparingAnInstalledLanguageSucceeds() async throws {
    try await AppleSpeechProvider().prepare(language: english)
    #expect(await AppleSpeechProvider.isInstalled(english))
  }

  @Test func providersWithNothingToPrepareSucceed() async throws {
    try await ElevenLabsRealtimeProvider(apiKey: "k").prepare(language: english)
  }
}
