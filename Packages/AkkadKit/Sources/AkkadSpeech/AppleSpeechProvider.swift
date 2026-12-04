@preconcurrency import AVFoundation
import AkkadAudio
import Foundation
import Speech

public enum AppleSpeechError: Error, Equatable {
  /// On-device transcription isn't available on this Mac.
  case unavailable
  /// No on-device model exists for the language (BCP 47 identifier).
  case unsupportedLanguage(String)
  /// The analyzer reported no audio format it can take.
  case noCompatibleAudioFormat
}

/// On-device speech-to-text with Apple's `SpeechTranscriber` (macOS 26+). Free and private:
/// audio never leaves the Mac. Emits `.partial` (volatile results) and `.committed` (final
/// results); never `.turnEnded`, `.connectionLost` or `.reconnected`.
///
/// Holds no state; every `start` call owns its own transcriber and analyzer.
public final class AppleSpeechProvider: SpeechToTextProvider, Sendable {
  public init() {}

  /// True when this Mac can transcribe `language` on device (the model may still need a
  /// one-time download, which `start` performs).
  public static func isSupported(_ language: Locale.Language) async -> Bool {
    guard SpeechTranscriber.isAvailable else { return false }
    return await resolveLocale(language) != nil
  }

  /// True when the model for `language` is already installed (no download needed).
  public static func isInstalled(_ language: Locale.Language) async -> Bool {
    guard SpeechTranscriber.isAvailable, let locale = await resolveLocale(language) else {
      return false
    }
    return await AssetInventory.status(forModules: [makeTranscriber(locale)]) == .installed
  }

  /// Reserves the locale and downloads its model if needed, so a later `start` in `language`
  /// doesn't download mid-press. Call at session start for every language the session may
  /// use (the user's, for say-it). Throws `unavailable` / `unsupportedLanguage`, or the
  /// download's error.
  public static func prepare(_ language: Locale.Language) async throws {
    guard SpeechTranscriber.isAvailable else { throw AppleSpeechError.unavailable }
    guard let locale = await resolveLocale(language) else {
      throw AppleSpeechError.unsupportedLanguage(language.maximalIdentifier)
    }
    try await install(locale)
  }

  public func prepare(language: Locale.Language) async throws {
    try await Self.prepare(language)
  }

  /// Using a locale's assets needs one of the app's locale reservations. The install request
  /// reserves automatically, but returns nil (no reservation) when the model is already on the
  /// Mac, e.g. installed by another app. Failure to reserve surfaces later, in the analyzer.
  private static func install(_ locale: Locale) async throws {
    _ = try? await AssetInventory.reserve(locale: locale)
    // First use of a language downloads its model; nil request means already installed.
    if let request = try await AssetInventory.assetInstallationRequest(
      supporting: [makeTranscriber(locale)])
    {
      try await request.downloadAndInstall()
    }
  }

  public func start(language: Locale.Language, audio: AsyncStream<AudioChunk>) async throws
    -> AsyncStream<SpeechEvent>
  {
    guard SpeechTranscriber.isAvailable else { throw AppleSpeechError.unavailable }
    guard let locale = await Self.resolveLocale(language) else {
      throw AppleSpeechError.unsupportedLanguage(language.maximalIdentifier)
    }
    let transcriber = Self.makeTranscriber(locale)
    // A no-op when `prepare` already installed it.
    try await Self.install(locale)

    guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
    else {
      throw AppleSpeechError.noCompatibleAudioFormat
    }
    let analyzer = SpeechAnalyzer(modules: [transcriber])
    // Loads the model now so the first words aren't delayed by it.
    try await analyzer.prepareToAnalyze(in: format)

    let (events, eventsContinuation) = AsyncStream<SpeechEvent>.makeStream()
    let (input, inputContinuation) = AsyncStream<AnalyzerInput>.makeStream()

    // The event stream finishes only here, after the last final result, so the trailing
    // `.committed` is never dropped. Results are consumed before any audio is fed.
    let resultsTask = Task {
      var lastPartial: String?
      do {
        for try await result in transcriber.results {
          let text = String(result.text.characters)
            .trimmingCharacters(in: .whitespacesAndNewlines)
          if result.isFinal {
            lastPartial = nil
            if !text.isEmpty { eventsContinuation.yield(.committed(text)) }
          } else if text != lastPartial {
            lastPartial = text
            eventsContinuation.yield(.partial(text))
          }
        }
      } catch {
        eventsContinuation.yield(.failed("on-device speech: \(error.localizedDescription)"))
      }
      eventsContinuation.finish()
    }

    do {
      try await analyzer.start(inputSequence: input)
    } catch {
      inputContinuation.finish()
      resultsTask.cancel()
      await analyzer.cancelAndFinishNow()
      eventsContinuation.finish()
      throw error
    }

    let feedTask = Task {
      let converter = AnalyzerBufferConverter(outputFormat: format)
      for await chunk in audio {
        // A chunk that fails to convert is dropped; the next one may still work.
        if let buffer = try? converter.convert(chunk) {
          inputContinuation.yield(AnalyzerInput(buffer: buffer))
        }
      }
      if let tail = try? converter.flush() {
        inputContinuation.yield(AnalyzerInput(buffer: tail))
      }
      inputContinuation.finish()

      if Task.isCancelled {
        await analyzer.cancelAndFinishNow()
        return
      }
      do {
        // Finalizes the volatile tail into a last final result, then ends `results`.
        try await analyzer.finalizeAndFinishThroughEndOfInput()
      } catch {
        await analyzer.cancelAndFinishNow()
      }
    }

    eventsContinuation.onTermination = { termination in
      // Whatever ended the events (normal end, a results error, or the consumer leaving), stop
      // feeding: nobody will read what the analyzer makes of more audio. On the normal path
      // the feed task is already done, so this is a no-op.
      feedTask.cancel()
      inputContinuation.finish()
      // A consumer that stops listening also tears down the analyzer mid-flight.
      guard case .cancelled = termination else { return }
      resultsTask.cancel()
      Task { await analyzer.cancelAndFinishNow() }
    }

    return events
  }

  static func makeTranscriber(_ locale: Locale) -> SpeechTranscriber {
    SpeechTranscriber(
      locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults],
      attributeOptions: [])
  }

  /// Maps a language (e.g. `en`, `es-MX`) to a locale the transcriber supports. Tries the
  /// framework's own equivalence first, then any supported locale with the same language code,
  /// preferring the requested region or, without one, the language's most likely region.
  static func resolveLocale(_ language: Locale.Language) async -> Locale? {
    if let match = await SpeechTranscriber.supportedLocale(
      equivalentTo: Locale(identifier: language.minimalIdentifier))
    {
      return match
    }
    guard let code = language.languageCode else { return nil }
    let candidates = await SpeechTranscriber.supportedLocales.filter {
      $0.language.languageCode == code
    }
    let region = language.region ?? Locale.Language(identifier: language.maximalIdentifier).region
    return candidates.first { $0.language.region == region } ?? candidates.first
  }
}

/// Converts mono Int16 chunks into buffers in the analyzer's format. Converter state carries
/// over between chunks of the same sample rate so resampled audio stitches without gaps.
/// Owned by a single task; not thread-safe.
final class AnalyzerBufferConverter {
  let outputFormat: AVAudioFormat
  private var converter: AVAudioConverter?
  private var inputFormat: AVAudioFormat?

  init(outputFormat: AVAudioFormat) {
    self.outputFormat = outputFormat
  }

  /// Returns nil for an empty chunk or when the converter holds the samples back for now.
  func convert(_ chunk: AudioChunk) throws -> AVAudioPCMBuffer? {
    guard !chunk.samples.isEmpty, chunk.sampleRate > 0 else { return nil }
    let format = try inputFormat(sampleRate: chunk.sampleRate)
    let frames = AVAudioFrameCount(chunk.samples.count)
    guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
      let channel = input.int16ChannelData?[0]
    else {
      throw AnalyzerBufferConverterError.bufferAllocationFailed
    }
    input.frameLength = frames
    chunk.samples.withUnsafeBufferPointer { source in
      channel.update(from: source.baseAddress!, count: source.count)
    }
    return try run(input: input, endOfStream: false)
  }

  /// Drains samples the converter still holds (end of stream) and resets it.
  func flush() throws -> AVAudioPCMBuffer? {
    guard let format = inputFormat, let converter else { return nil }
    let empty = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
    empty.frameLength = 0
    let output = try run(input: empty, endOfStream: true)
    converter.reset()
    return output
  }

  private func inputFormat(sampleRate: Double) throws -> AVAudioFormat {
    if let inputFormat, inputFormat.sampleRate == sampleRate, converter != nil {
      return inputFormat
    }
    guard
      let format = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true),
      let new = AVAudioConverter(from: format, to: outputFormat)
    else {
      throw AnalyzerBufferConverterError.converterUnavailable
    }
    new.primeMethod = .normal
    converter = new
    inputFormat = format
    return format
  }

  private func run(input: AVAudioPCMBuffer, endOfStream: Bool) throws -> AVAudioPCMBuffer? {
    guard let converter else { throw AnalyzerBufferConverterError.converterUnavailable }
    let ratio = outputFormat.sampleRate / input.format.sampleRate
    // Headroom covers samples held back from earlier calls (filter latency).
    let capacity = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 4096
    guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
      throw AnalyzerBufferConverterError.bufferAllocationFailed
    }

    nonisolated(unsafe) var supplied = false
    nonisolated(unsafe) let source = input
    var error: NSError?
    let status = converter.convert(to: output, error: &error) { _, inputStatus in
      if !supplied && source.frameLength > 0 {
        supplied = true
        inputStatus.pointee = .haveData
        return source
      }
      inputStatus.pointee = endOfStream ? .endOfStream : .noDataNow
      return nil
    }
    if status == .error {
      throw AnalyzerBufferConverterError.conversionFailed(error?.localizedDescription ?? "unknown")
    }
    return output.frameLength > 0 ? output : nil
  }
}

enum AnalyzerBufferConverterError: Error, Equatable {
  case converterUnavailable
  case bufferAllocationFailed
  case conversionFailed(String)
}
