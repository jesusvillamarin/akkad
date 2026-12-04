@preconcurrency import AVFoundation
import Darwin
import Synchronization

/// State shared by the capture's control queue and its consumer: whether the target app is
/// playing, and the inputs of the capture status.
final class CaptureShared: Sendable {
  let appIsPlaying = Atomic<Bool>(false)
  private let model = Mutex(CaptureStatusModel())
  private let continuation: AsyncStream<CaptureStatus>.Continuation

  init(continuation: AsyncStream<CaptureStatus>.Continuation) {
    self.continuation = continuation
  }

  /// Applies `change` and yields the status if it changed. Yields under the lock so updates
  /// from different queues arrive in the order they were made.
  func update(_ change: (inout CaptureStatusModel) -> Void) {
    let continuation = continuation
    model.withLock { model in
      let before = model.status
      change(&model)
      if let after = model.status, after != before { continuation.yield(after) }
    }
  }

  var current: CaptureStatusModel { model.withLock { $0 } }

  func finish() { continuation.finish() }
}

/// Drains the sample ring on its own queue, resamples each slice to 16 kHz mono Int16 and
/// yields one `AudioChunk` per slice (about 10 ms with a 48 kHz tap).
///
/// The IO block wakes it with `signal()`, a `DispatchSource` data-add: wakes merge, never
/// block and never allocate, and there is no polling delay.
///
/// When the ring's sample rate changes (the tap was rebuilt with a new format), the old
/// converter is flushed first, so the samples it still holds come out instead of being dropped.
///
/// It also feeds the `SilenceDiagnoser`. Once it has heard any non-zero audio it stops
/// suspecting the permission for the rest of the session: a granted tap delivers exact zeros
/// whenever nobody on the call speaks.
final class TapConsumer: @unchecked Sendable {
  // Unchecked Sendable: everything below `continuation` is confined to `queue`.
  private let queue = DispatchQueue(label: "dev.akkad.audio.tap.consumer", qos: .userInteractive)
  private let wake: any DispatchSourceUserDataAdd
  private let ring: SampleRing
  private let shared: CaptureShared
  private let continuation: AsyncStream<AudioChunk>.Continuation

  private let resampler = Resampler()
  private let scratch: UnsafeMutablePointer<Float>
  private var inputFormat: AVAudioFormat?
  private var lastSliceEnd: ContinuousClock.Instant?
  private var diagnoser = SilenceDiagnoser()
  private var hasHeardAudio = false
  private var isPermissionSuspected = false
  private var isFinished = false

  init(ring: SampleRing, shared: CaptureShared, continuation: AsyncStream<AudioChunk>.Continuation)
  {
    self.ring = ring
    self.shared = shared
    self.continuation = continuation
    scratch = .allocate(capacity: ring.sliceCapacity)
    wake = DispatchSource.makeUserDataAddSource(queue: queue)
    wake.setEventHandler { [weak self] in self?.drain() }
    wake.activate()
  }

  deinit {
    wake.cancel()
    scratch.deallocate()
  }

  /// Wakes the consumer. Safe to call from the IO block.
  func signal() {
    wake.add(data: 1)
  }

  /// Drains what is left, flushes the converter and finishes the chunk stream.
  func finish() {
    queue.sync {
      drain()
      flushConverter()
      isFinished = true
      continuation.finish()
    }
    wake.cancel()
  }

  /// Drains the ring now (tests).
  func drainNow() {
    queue.sync { drain() }
  }

  private func drain() {
    guard !isFinished else { return }
    while let slice = ring.read(into: scratch) {
      if inputFormat?.sampleRate != slice.sampleRate {
        flushConverter()
        inputFormat = AVAudioFormat(
          commonFormat: .pcmFormatFloat32, sampleRate: slice.sampleRate, channels: 1,
          interleaved: false)
      }
      guard let inputFormat,
        let buffer = AVAudioPCMBuffer(
          pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(slice.frames)),
        let samples = buffer.floatChannelData?[0]
      else { continue }
      buffer.frameLength = AVAudioFrameCount(slice.frames)
      samples.update(from: scratch, count: slice.frames)
      let time = Self.captureTime(of: slice)
      lastSliceEnd = time + .seconds(Double(slice.frames) / slice.sampleRate)
      // A slice that fails to convert is dropped; the next one may still work.
      if let chunk = try? resampler.convert(buffer, at: time) { deliver(chunk) }
    }
  }

  private func flushConverter() {
    guard inputFormat != nil else { return }
    if let tail = try? resampler.flush(at: lastSliceEnd ?? .now) { deliver(tail) }
  }

  private func deliver(_ chunk: AudioChunk) {
    guard !chunk.samples.isEmpty else { return }
    continuation.yield(chunk)
    if !hasHeardAudio && chunk.samples.contains(where: { $0 != 0 }) { hasHeardAudio = true }
    let suspected =
      hasHeardAudio
      ? false
      : diagnoser.feed(
        chunk: chunk, appIsPlaying: shared.appIsPlaying.load(ordering: .relaxed))
    guard suspected != isPermissionSuspected else { return }
    isPermissionSuspected = suspected
    shared.update { $0.isPermissionSuspected = suspected }
  }

  /// The slice's capture time on the continuous clock, from the IO buffer's host time.
  static func captureTime(of slice: SliceInfo) -> ContinuousClock.Instant {
    let now = ContinuousClock.now
    let nowTicks = mach_absolute_time()
    let ageTicks = nowTicks > slice.hostTime ? nowTicks - slice.hostTime : 0
    let age = Double(ageTicks) * hostTickSeconds
    return now - .seconds(age) + .seconds(Double(slice.frameOffset) / slice.sampleRate)
  }

  private static let hostTickSeconds: Double = {
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    return Double(timebase.numer) / Double(timebase.denom) / 1e9
  }()
}
