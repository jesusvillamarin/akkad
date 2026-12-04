import Darwin
import Foundation
import Testing

@testable import AkkadAudio

/// A consumer wired to a fresh ring, with streams that keep everything for inspection.
private struct Harness {
  let ring = SampleRing()
  let shared: CaptureShared
  let consumer: TapConsumer
  let chunks: AsyncStream<AudioChunk>
  let statuses: AsyncStream<CaptureStatus>

  init() {
    let (statuses, statusContinuation) = AsyncStream.makeStream(of: CaptureStatus.self)
    let (chunks, chunkContinuation) = AsyncStream.makeStream(of: AudioChunk.self)
    shared = CaptureShared(continuation: statusContinuation)
    consumer = TapConsumer(ring: ring, shared: shared, continuation: chunkContinuation)
    self.chunks = chunks
    self.statuses = statuses
  }

  /// Writes `seconds` of a sine (or zeros) in IO-sized buffers of `frames`.
  func play(seconds: Double, rate: Double, frames: Int, amplitude: Float = 0.5) {
    let total = Int(seconds * rate)
    var written = 0
    while written < total {
      let count = min(frames, total - written)
      let buffer = (0..<count).map { index in
        amplitude * Float(sin(2 * Double.pi * 440 * Double(written + index) / rate))
      }
      buffer.withUnsafeBufferPointer {
        ring.write(
          $0.baseAddress!, frames: count, channels: 1, sampleRate: rate,
          hostTime: mach_absolute_time())
      }
      written += count
      consumer.drainNow()
    }
  }

  func finishAndCollect() async -> [AudioChunk] {
    consumer.finish()
    var result: [AudioChunk] = []
    for await chunk in chunks { result.append(chunk) }
    return result
  }
}

@Suite struct TapConsumerTests {
  @Test func resamplesTenMillisecondSlicesTo16kChunks() async {
    let harness = Harness()
    harness.play(seconds: 1, rate: 48_000, frames: 480)
    let chunks = await harness.finishAndCollect()
    let total = chunks.reduce(0) { $0 + $1.samples.count }
    #expect(abs(total - 16_000) <= 1)
    #expect(chunks.allSatisfy { $0.sampleRate == 16_000 && $0.samples.count <= 400 })
    #expect(chunks.count >= 95)  // about one chunk per 10 ms buffer
    let times = chunks.map(\.time)
    // Each time comes from two clock reads; allow for a preempted thread on a busy runner.
    #expect(zip(times, times.dropFirst()).allSatisfy { $1 >= $0 - .milliseconds(5) })
  }

  @Test func formatChangeFlushesTheOldConverter() async {
    let harness = Harness()
    // The tap is rebuilt at 44.1 kHz (an output device change) mid-stream.
    harness.play(seconds: 0.5, rate: 48_000, frames: 480)
    harness.play(seconds: 0.5, rate: 44_100, frames: 441)
    harness.play(seconds: 0.5, rate: 48_000, frames: 4_096)  // big buffers get sliced
    let chunks = await harness.finishAndCollect()
    let total = chunks.reduce(0) { $0 + $1.samples.count }
    #expect(abs(total - 24_000) <= 3)
  }

  @Test func permissionSuspicionClearsForGoodOnceAudioIsHeard() async {
    let harness = Harness()
    harness.shared.update {
      $0.isActive = true
      $0.isAppPresent = true
      $0.isTapReady = true
    }
    harness.shared.appIsPlaying.store(true, ordering: .relaxed)
    harness.play(seconds: 5.5, rate: 48_000, frames: 480, amplitude: 0)
    harness.play(seconds: 0.2, rate: 48_000, frames: 480)
    // A granted tap is silent whenever nobody speaks: this must not raise it again.
    harness.play(seconds: 6, rate: 48_000, frames: 480, amplitude: 0)
    _ = await harness.finishAndCollect()
    harness.shared.finish()
    var statuses: [CaptureStatus] = []
    for await status in harness.statuses { statuses.append(status) }
    #expect(statuses == [.running, .permissionLikelyDenied, .running])
  }

  @Test func statusPriority() {
    var model = CaptureStatusModel()
    #expect(model.status == nil)
    model.isActive = true
    #expect(model.status == .waitingForApp)
    model.isAppPresent = true
    #expect(model.status == .waitingForApp)  // no tap built yet: never `.running`
    model.isTapReady = true
    #expect(model.status == .running)
    model.isPermissionSuspected = true
    #expect(model.status == .permissionLikelyDenied)
    model.isRebuilding = true
    #expect(model.status == .rebuilding)
    model.failure = "boom"
    #expect(model.status == .failed("boom"))
  }

  @Test func statusIsYieldedOnlyWhenItChanges() async {
    let harness = Harness()
    harness.shared.update { $0.isActive = true }
    harness.shared.update { $0.isAppPresent = false }
    harness.shared.update { $0.isAppPresent = true }
    harness.shared.update { $0.isAppPresent = true }
    // The app opened audio before the tap existed: build it through the rebuild path.
    harness.shared.update { $0.isRebuilding = true }
    harness.shared.update {
      $0.isRebuilding = false
      $0.isTapReady = true
    }
    harness.shared.update { $0.isRebuilding = true }
    harness.shared.update { $0.isTapReady = false }
    harness.shared.update {
      $0.isRebuilding = false
      $0.isTapReady = true
    }
    harness.shared.finish()
    var statuses: [CaptureStatus] = []
    for await status in harness.statuses { statuses.append(status) }
    #expect(statuses == [.waitingForApp, .rebuilding, .running, .rebuilding, .running])
  }
}
