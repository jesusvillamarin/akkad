// latency-bench: streams a WAV fixture in real time through a speech-to-text provider and the
// sentence segmenter, then prints how long each step took and the word error rate.
//
// Usage:
//   latency-bench --provider elevenlabs|apple --fixture Fixtures/audio/es-01.wav --lang es [--runs 3]
//
// The ElevenLabs key comes from ELEVENLABS_API_KEY or the Keychain (service dev.akkad.keys,
// account elevenLabs). The key is never printed.

import AVFoundation
import AkkadAudio
import AkkadCore
import AkkadSpeech
import AkkadTranslation
import Foundation

// MARK: - Arguments

struct Options {
  var provider = "elevenlabs"
  var fixture = ""
  var lang = "en"
  var runs = 1
}

func parseOptions() -> Options {
  var options = Options()
  var args = CommandLine.arguments.dropFirst().makeIterator()
  while let arg = args.next() {
    switch arg {
    case "--provider": options.provider = args.next() ?? options.provider
    case "--fixture": options.fixture = args.next() ?? ""
    case "--lang": options.lang = args.next() ?? options.lang
    case "--runs": options.runs = Int(args.next() ?? "") ?? 1
    default:
      FileHandle.standardError.write(Data("unknown argument: \(arg)\n".utf8))
      exit(2)
    }
  }
  guard !options.fixture.isEmpty else {
    FileHandle.standardError.write(
      Data("usage: latency-bench --provider elevenlabs|apple --fixture <wav> --lang <code>\n".utf8))
    exit(2)
  }
  return options
}

// MARK: - Fixture

func loadMono16k(_ url: URL) throws -> [Int16] {
  let file = try AVAudioFile(forReading: url)
  let frames = AVAudioFrameCount(file.length)
  guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames)
  else { return [] }
  try file.read(into: buffer)
  let resampler = Resampler(targetRate: 16_000)
  let now = ContinuousClock.now
  let head = try resampler.convert(buffer, at: now)
  let tail = try resampler.flush(at: now)
  return head.samples + tail.samples
}

func isVoiced(_ samples: ArraySlice<Int16>) -> Bool {
  guard !samples.isEmpty else { return false }
  var sum = 0.0
  for sample in samples {
    let value = Double(sample) / 32768
    sum += value * value
  }
  let rms = (sum / Double(samples.count)).squareRoot()
  return 20 * log10(max(rms, 1e-9)) >= -45
}

// MARK: - Word error rate

func words(_ text: String) -> [String] {
  text.lowercased()
    .components(separatedBy: CharacterSet.alphanumerics.inverted)
    .filter { !$0.isEmpty }
}

func wordErrorRate(_ reference: String, _ hypothesis: String) -> Double {
  let ref = words(reference)
  let hyp = words(hypothesis)
  guard !ref.isEmpty else { return hyp.isEmpty ? 0 : 1 }
  var row = Array(0...hyp.count)
  for i in 1...ref.count {
    var previous = row[0]
    row[0] = i
    for j in stride(from: 1, through: hyp.count, by: 1) {
      let current = row[j]
      row[j] = min(row[j] + 1, row[j - 1] + 1, previous + (ref[i - 1] == hyp[j - 1] ? 0 : 1))
      previous = current
    }
  }
  return Double(row[hyp.count]) / Double(ref.count)
}

// MARK: - One run

struct RunResult {
  var firstPartial: Duration?
  var commitAfterSpeechEnd: Duration?
  var lastSentenceAfterSpeechEnd: Duration?
  var sentenceEmits: [Duration] = []  // emit time relative to speech end (negative = before)
  var transcript = ""
  var sentences: [String] = []
}

actor Recorder {
  private var segmenter = SentenceSegmenter()
  private(set) var result = RunResult()
  private var firstVoice: ContinuousClock.Instant?
  private var speechEnd: ContinuousClock.Instant?

  func voiced(start: ContinuousClock.Instant, end: ContinuousClock.Instant) {
    if firstVoice == nil { firstVoice = start }
    speechEnd = end
  }

  func handle(_ event: SpeechEvent) {
    let now = ContinuousClock.now
    switch event {
    case .partial(let text):
      if result.firstPartial == nil, !text.isEmpty, let firstVoice {
        result.firstPartial = now - firstVoice
      }
      record(segmenter.onPartial(text, at: now), at: now)
    case .committed(let text):
      if let speechEnd { result.commitAfterSpeechEnd = now - speechEnd }
      result.transcript += (result.transcript.isEmpty ? "" : " ") + text
      record(segmenter.onCommitted(text), at: now)
    case .turnEnded, .connectionLost, .reconnected:
      break
    case .failed(let reason):
      // The stream ends right after: say why, or the run just looks short.
      FileHandle.standardError.write(Data("speech provider failed: \(reason)\n".utf8))
    }
  }

  func tick() {
    let now = ContinuousClock.now
    record(segmenter.onTick(at: now), at: now)
  }

  private func record(_ units: [SentenceUnit], at now: ContinuousClock.Instant) {
    for unit in units {
      result.sentences.append(unit.text)
      if let speechEnd {
        result.sentenceEmits.append(now - speechEnd)
        result.lastSentenceAfterSpeechEnd = now - speechEnd
      }
    }
  }
}

func runOnce(provider: SpeechToTextProvider, samples: [Int16], language: Locale.Language)
  async throws -> RunResult
{
  let recorder = Recorder()
  let (audio, continuation) = AsyncStream<AudioChunk>.makeStream()
  let events = try await provider.start(language: language, audio: audio)

  let chunkSize = 1_600  // 100 ms at 16 kHz
  let trailingSilence = [Int16](repeating: 0, count: 16_000 * 2)
  let all = samples + trailingSilence
  let producer = Task {
    var offset = 0
    let clock = ContinuousClock()
    var deadline = clock.now
    while offset < all.count {
      let slice = all[offset..<min(offset + chunkSize, all.count)]
      let start = clock.now
      continuation.yield(AudioChunk(samples: Array(slice), sampleRate: 16_000, time: start))
      if isVoiced(slice) { await recorder.voiced(start: start, end: start + .milliseconds(100)) }
      offset += chunkSize
      deadline += .milliseconds(100)
      try? await clock.sleep(until: deadline)
    }
    continuation.finish()
  }
  let ticker = Task {
    while !Task.isCancelled {
      try? await Task.sleep(for: .milliseconds(100))
      await recorder.tick()
    }
  }
  for await event in events { await recorder.handle(event) }
  ticker.cancel()
  await producer.value
  return await recorder.result
}

// MARK: - Report

func seconds(_ duration: Duration?) -> String {
  guard let duration else { return "—" }
  let value = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
  return String(format: "%.2f s", value)
}

func percentile(_ values: [Duration], _ p: Double) -> Duration? {
  guard !values.isEmpty else { return nil }
  let sorted = values.sorted()
  let index = Int((Double(sorted.count - 1) * p).rounded())
  return sorted[index]
}

// MARK: - Main

let options = parseOptions()
let fixtureURL = URL(fileURLWithPath: options.fixture)
let referenceURL = fixtureURL.deletingPathExtension().appendingPathExtension("txt")
let reference = (try? String(contentsOf: referenceURL, encoding: .utf8)) ?? ""
let samples = try loadMono16k(fixtureURL)
let language = Locale.Language(identifier: options.lang)

let provider: SpeechToTextProvider
switch options.provider {
case "elevenlabs":
  let envKey = ProcessInfo.processInfo.environment["ELEVENLABS_API_KEY"]
  guard let key = envKey ?? (try? KeychainStore().get(.elevenLabs)), !key.isEmpty else {
    FileHandle.standardError.write(
      Data("no ElevenLabs key in ELEVENLABS_API_KEY or the Keychain (dev.akkad.keys)\n".utf8))
    exit(1)
  }
  provider = ElevenLabsRealtimeProvider(apiKey: key)
case "apple":
  provider = AppleSpeechProvider()
default:
  FileHandle.standardError.write(Data("unknown provider \(options.provider)\n".utf8))
  exit(2)
}

print(
  "provider: \(options.provider)  fixture: \(fixtureURL.lastPathComponent)  lang: \(options.lang)"
    + "  audio: \(String(format: "%.1f", Double(samples.count) / 16_000)) s  runs: \(options.runs)")

var results: [RunResult] = []
for run in 1...options.runs {
  let result = try await runOnce(provider: provider, samples: samples, language: language)
  results.append(result)
  let wer =
    reference.isEmpty
    ? "—" : String(format: "%.0f%%", wordErrorRate(reference, result.transcript) * 100)
  print(
    "run \(run): first partial \(seconds(result.firstPartial))"
      + " | commit after speech end \(seconds(result.commitAfterSpeechEnd))"
      + " | last sentence after speech end \(seconds(result.lastSentenceAfterSpeechEnd))"
      + " | sentences \(result.sentences.count) | WER \(wer)")
  print("  transcript: \(result.transcript)")
}

let firstPartials = results.compactMap(\.firstPartial)
let commits = results.compactMap(\.commitAfterSpeechEnd)
let lastSentences = results.compactMap(\.lastSentenceAfterSpeechEnd)
let wers = results.map { wordErrorRate(reference, $0.transcript) }
print(
  "summary: first partial p50 \(seconds(percentile(firstPartials, 0.5)))"
    + " | commit p50 \(seconds(percentile(commits, 0.5))) p90 \(seconds(percentile(commits, 0.9)))"
    + " | last sentence p50 \(seconds(percentile(lastSentences, 0.5)))"
    + " | WER mean \(String(format: "%.0f%%", wers.reduce(0, +) / Double(max(wers.count, 1)) * 100))"
)
