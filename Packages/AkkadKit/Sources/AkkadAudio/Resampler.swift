@preconcurrency import AVFoundation

public enum ResamplerError: Error, Equatable {
  case converterUnavailable
  case bufferAllocationFailed
  case conversionFailed(String)
}

/// Converts any PCM buffer (float32 or int16, mono or multichannel, any sample rate)
/// into mono Int16 at `targetRate`. Owned by a single task; not thread-safe.
public final class Resampler {
  public let targetRate: Double
  private let outputFormat: AVAudioFormat
  private var converter: AVAudioConverter?
  private var converterInputFormat: AVAudioFormat?

  public init(targetRate: Double = 16_000) {
    self.targetRate = targetRate
    // Int16 mono non-interleaved == interleaved for one channel.
    self.outputFormat = AVAudioFormat(
      commonFormat: .pcmFormatInt16, sampleRate: targetRate, channels: 1, interleaved: true)!
  }

  /// Converts one buffer. Converter state (filter history) carries over between calls with the
  /// same input format, so consecutive buffers stitch without gaps. A few samples of filter
  /// latency may stay inside the converter; `flush(at:)` drains them.
  public func convert(_ buffer: AVAudioPCMBuffer, at time: ContinuousClock.Instant) throws
    -> AudioChunk
  {
    let converter = try converter(for: buffer.format)
    let samples = try run(converter, input: buffer, endOfStream: false)
    return AudioChunk(samples: samples, sampleRate: targetRate, time: time)
  }

  /// Drains samples still held by the converter (end of stream) and resets it.
  /// Not needed during a live session; used when a stream ends or the source changes.
  public func flush(at time: ContinuousClock.Instant) throws -> AudioChunk {
    guard let converter, let format = converterInputFormat else {
      return AudioChunk(samples: [], sampleRate: targetRate, time: time)
    }
    let empty = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
    empty.frameLength = 0
    let samples = try run(converter, input: empty, endOfStream: true)
    converter.reset()
    return AudioChunk(samples: samples, sampleRate: targetRate, time: time)
  }

  private func converter(for format: AVAudioFormat) throws -> AVAudioConverter {
    if let converter, let current = converterInputFormat, current == format {
      return converter
    }
    guard let new = AVAudioConverter(from: format, to: outputFormat) else {
      throw ResamplerError.converterUnavailable
    }
    // .normal keeps the stream length exact: a full stream plus flush yields exactly
    // inputFrames * ratio samples (.none overshoots by ~11 samples, .pre undershoots by ~11).
    new.primeMethod = .normal
    converter = new
    converterInputFormat = format
    return new
  }

  private func run(_ converter: AVAudioConverter, input: AVAudioPCMBuffer, endOfStream: Bool)
    throws -> [Int16]
  {
    let ratio = targetRate / input.format.sampleRate
    // Headroom covers samples the converter held back from earlier calls (filter latency).
    let capacity = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 4096
    guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
      throw ResamplerError.bufferAllocationFailed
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
      // Single-shot: no more data for now (live) or ever (flush).
      inputStatus.pointee = endOfStream ? .endOfStream : .noDataNow
      return nil
    }
    if status == .error {
      throw ResamplerError.conversionFailed(error?.localizedDescription ?? "unknown")
    }
    guard let channel = output.int16ChannelData?[0] else { return [] }
    return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
  }
}
