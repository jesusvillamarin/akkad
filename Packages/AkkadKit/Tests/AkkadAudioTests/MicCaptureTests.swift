@preconcurrency import AVFoundation
import Darwin
import Synchronization
import Testing

@testable import AkkadAudio

/// A permission that answers from a script and counts how often the prompt was shown.
private final class StubPermission: MicrophonePermission {
  private let current: MicAuthorization
  private let answer: Bool
  private let prompts = Mutex(0)

  init(_ current: MicAuthorization, answer: Bool = false) {
    self.current = current
    self.answer = answer
  }

  var promptCount: Int { prompts.withLock { $0 } }

  func authorization() -> MicAuthorization { current }

  func requestAccess() async -> Bool {
    prompts.withLock { $0 += 1 }
    return answer
  }
}

/// An undecided permission whose prompt stays open until the test answers it.
private final class GatedPermission: MicrophonePermission {
  private let answers: AsyncStream<Bool>
  private let reply: AsyncStream<Bool>.Continuation
  private let prompts = Mutex(0)

  init() {
    (answers, reply) = AsyncStream.makeStream(of: Bool.self)
  }

  var promptCount: Int { prompts.withLock { $0 } }

  func answer(_ granted: Bool) { reply.yield(granted) }

  func authorization() -> MicAuthorization { .notDetermined }

  func requestAccess() async -> Bool {
    prompts.withLock { $0 += 1 }
    for await granted in answers { return granted }
    return false
  }
}

@Suite struct MicrophoneAccessTests {
  @Test func authorizedPassesWithoutAPrompt() async throws {
    let permission = StubPermission(.authorized)
    try await MicrophoneAccess.ensure(permission)
    #expect(permission.promptCount == 0)
  }

  @Test func deniedThrowsWithoutAPrompt() async {
    let permission = StubPermission(.denied)
    await #expect(throws: MicCaptureError.permissionDenied) {
      try await MicrophoneAccess.ensure(permission)
    }
    #expect(permission.promptCount == 0)
  }

  @Test func undecidedAsksOnceAndFollowsTheAnswer() async throws {
    let granted = StubPermission(.notDetermined, answer: true)
    try await MicrophoneAccess.ensure(granted)
    #expect(granted.promptCount == 1)

    let refused = StubPermission(.notDetermined, answer: false)
    await #expect(throws: MicCaptureError.permissionDenied) {
      try await MicrophoneAccess.ensure(refused)
    }
    #expect(refused.promptCount == 1)
  }

  @Test func deniedStartFailsTheStatusAndThrowsBeforeAnyEngine() async {
    let permission = StubPermission(.denied)
    let capture = MicCapture(echoCancellation: true, permission: permission)
    await #expect(throws: MicCaptureError.permissionDenied) {
      _ = try await capture.start()
    }
    var statuses = capture.status.makeAsyncIterator()
    #expect(await statuses.next() == .failed("microphone permission denied"))
    // Nothing is running, so stopping is a no-op, and the failure does not stick.
    await capture.stop()
    #expect(permission.promptCount == 0)
  }

  @Test func stopWhileThePromptIsOpenCancelsTheStart() async throws {
    let permission = GatedPermission()
    let capture = MicCapture(echoCancellation: true, permission: permission)
    let start = Task { _ = try await capture.start() }
    while permission.promptCount == 0 { await Task.yield() }
    await capture.stop()
    // The user allows the microphone afterwards: the start must not turn it on.
    permission.answer(true)
    await #expect(throws: CancellationError.self) { try await start.value }
  }

  @Test func deniedStartCanBeRetriedWithTheSameResult() async {
    let capture = MicCapture(echoCancellation: false, permission: StubPermission(.denied))
    for _ in 0..<2 {
      await #expect(throws: MicCaptureError.permissionDenied) {
        _ = try await capture.start()
      }
    }
    var statuses = capture.status.makeAsyncIterator()
    #expect(await statuses.next() == .failed("microphone permission denied"))
    #expect(await statuses.next() == .failed("microphone permission denied"))
  }

  @Test func errorsDescribeThemselvesForTheStatusLine() {
    #expect(String(describing: MicCaptureError.permissionDenied) == "microphone permission denied")
    #expect(String(describing: MicCaptureError.noInputDevice).contains("input device"))
    #expect(String(describing: MicCaptureError.engineFailed("boom")).contains("boom"))
  }
}

@Suite struct MicInputFormatTests {
  @Test func acceptsFloatInputAtAnyRate() throws {
    try MicInputFormat(sampleRate: 48_000, channelCount: 1).validate()
    try MicInputFormat(sampleRate: 44_100, channelCount: 2).validate()
  }

  @Test func noDeviceIsZeroRateOrNoChannels() {
    #expect(throws: MicCaptureError.noInputDevice) {
      try MicInputFormat(sampleRate: 0, channelCount: 1).validate()
    }
    #expect(throws: MicCaptureError.noInputDevice) {
      try MicInputFormat(sampleRate: 48_000, channelCount: 0).validate()
    }
  }

  @Test func rejectsNonFloatInput() {
    let format = MicInputFormat(sampleRate: 48_000, channelCount: 1, isFloat32: false)
    #expect(throws: AudioCaptureError.self) { try format.validate() }
  }

  @Test func readsAnAVAudioFormat() throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
    #expect(MicInputFormat(format) == MicInputFormat(sampleRate: 44_100, channelCount: 2))
    let int16 = try #require(
      AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true))
    #expect(!MicInputFormat(int16).isFloat32)
  }

  @Test func configurationChangeCallsForTheLeastThatWorks() {
    let tap = MicInputFormat(sampleRate: 48_000, channelCount: 1)
    let headset = MicInputFormat(sampleRate: 16_000, channelCount: 1)
    func change(running: Bool, input: MicInputFormat) -> MicInputFormat.ConfigurationChange {
      MicInputFormat.configurationChange(engineIsRunning: running, tap: tap, input: input)
    }
    // The engine stopped itself on the same format: start it again in place.
    #expect(change(running: false, input: tap) == .restart)
    // Still running with the format the tap was installed with: nothing to do.
    #expect(change(running: true, input: tap) == .ignore)
    // The input moved to another format: the tap is stale, running or not.
    #expect(change(running: true, input: headset) == .rebuild)
    #expect(change(running: false, input: headset) == .rebuild)
    #expect(
      change(running: false, input: MicInputFormat(sampleRate: 48_000, channelCount: 2))
        == .rebuild)
  }
}

@Suite struct MicRebuildPolicyTests {
  @Test func retriesThenGivesUpAndStartsOver() {
    var policy = MicRebuildPolicy(maxAttempts: 3)
    #expect(policy.recordFailure() == .retry)
    #expect(policy.recordFailure() == .retry)
    #expect(policy.recordFailure() == .giveUp)
    #expect(policy.failures == 0)
    #expect(policy.recordFailure() == .retry)
  }

  @Test func successClearsTheCount() {
    var policy = MicRebuildPolicy(maxAttempts: 3)
    #expect(policy.recordFailure() == .retry)
    #expect(policy.recordFailure() == .retry)
    policy.recordSuccess()
    #expect(policy.recordFailure() == .retry)
    #expect(policy.recordFailure() == .retry)
    #expect(policy.recordFailure() == .giveUp)
  }

  @Test func capsConfigurationChangesPerWindow() {
    var policy = MicRebuildPolicy(maxChanges: 3, window: .seconds(10))
    let start = ContinuousClock.now
    // A loop of 100 ms changes: three are handled, the fourth fails the capture.
    #expect(policy.allowChange(at: start) == true)
    #expect(policy.allowChange(at: start + .milliseconds(100)) == true)
    #expect(policy.allowChange(at: start + .milliseconds(200)) == true)
    #expect(policy.allowChange(at: start + .milliseconds(300)) == false)
    // Refused changes do not extend the window: it clears once the first ones are 10 s old.
    #expect(policy.allowChange(at: start + .milliseconds(9_900)) == false)
    #expect(policy.allowChange(at: start + .seconds(10)) == true)
  }

  @Test func slowChangesAreNeverCapped() {
    var policy = MicRebuildPolicy(maxChanges: 3, window: .seconds(10))
    let start = ContinuousClock.now
    for index in 0..<20 {
      #expect(policy.allowChange(at: start + .seconds(index * 4)) == true)
    }
  }

  @Test func changeCapIsIndependentOfRetriesAndResets() {
    var policy = MicRebuildPolicy(maxAttempts: 3, maxChanges: 1, window: .seconds(10))
    let start = ContinuousClock.now
    #expect(policy.allowChange(at: start) == true)
    // A successful build must not forget the change: that is how a loop of successes hid.
    policy.recordSuccess()
    #expect(policy.allowChange(at: start + .milliseconds(100)) == false)
    policy.reset()
    #expect(policy.allowChange(at: start + .milliseconds(200)) == true)
  }
}

/// A ring and consumer fed through `MicIO.copy`, the way the engine's tap feeds them.
private struct Harness {
  let ring = SampleRing()
  let consumer: TapConsumer
  let chunks: AsyncStream<AudioChunk>

  init() {
    let (_, statusContinuation) = AsyncStream.makeStream(of: CaptureStatus.self)
    let (chunks, chunkContinuation) = AsyncStream.makeStream(of: AudioChunk.self)
    consumer = TapConsumer(
      ring: ring, shared: CaptureShared(continuation: statusContinuation),
      continuation: chunkContinuation)
    self.chunks = chunks
  }

  /// Plays `seconds` of a 440 Hz sine through `MicIO.copy` in tap buffers of `frames`. Channel
  /// `c` has amplitude `amplitudes[c]`; an interleaved buffer carries all channels in one.
  func play(
    seconds: Double, rate: Double, frames: Int, amplitudes: [Float], interleaved: Bool = false
  ) throws {
    let format = try #require(
      AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: rate,
        channels: AVAudioChannelCount(amplitudes.count), interleaved: interleaved))
    let total = Int(seconds * rate)
    var written = 0
    while written < total {
      let count = min(frames, total - written)
      let buffer = try #require(
        AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
      buffer.frameLength = AVAudioFrameCount(count)
      let data = try #require(buffer.floatChannelData)
      for frame in 0..<count {
        let sine = Float(sin(2 * Double.pi * 440 * Double(written + frame) / rate))
        for (channel, amplitude) in amplitudes.enumerated() {
          if interleaved {
            data[0][frame * amplitudes.count + channel] = amplitude * sine
          } else {
            data[channel][frame] = amplitude * sine
          }
        }
      }
      MicIO.copy(buffer, hostTime: mach_absolute_time(), into: ring)
      consumer.drainNow()
      written += count
    }
  }

  func finishAndCollect() async -> [AudioChunk] {
    consumer.finish()
    var result: [AudioChunk] = []
    for await chunk in chunks { result.append(chunk) }
    return result
  }
}

private func peak(_ chunks: [AudioChunk]) -> Int {
  chunks.flatMap(\.samples).map { abs(Int($0)) }.max() ?? 0
}

@Suite struct MicIOTests {
  @Test func largeTapBuffersAreSlicedAndResampledTo16k() async throws {
    let harness = Harness()
    // The engine may deliver 100 ms buffers whatever size was requested.
    try harness.play(seconds: 1, rate: 48_000, frames: 4_800, amplitudes: [0.5])
    let chunks = await harness.finishAndCollect()
    let total = chunks.reduce(0) { $0 + $1.samples.count }
    #expect(abs(total - 16_000) <= 1)
    // No slice is longer than 20 ms: at most 320 samples at 16 kHz.
    #expect(chunks.allSatisfy { $0.sampleRate == 16_000 && $0.samples.count <= 320 })
    #expect(chunks.count >= 50)
  }

  @Test func aTapBufferIsCutIntoTwentyMillisecondSlices() throws {
    // 4800 frames at 48 kHz are five 20 ms slices.
    let ring = SampleRing()
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
    buffer.frameLength = 4_800
    MicIO.copy(buffer, hostTime: mach_absolute_time(), into: ring)
    #expect(ring.bufferedSlices == 5)
  }

  @Test func onlyTheFirstChannelOfANonInterleavedBufferIsUsed() async throws {
    let harness = Harness()
    // Voice processing can deliver more than one channel; channel 0 is the voice.
    try harness.play(seconds: 0.5, rate: 48_000, frames: 4_800, amplitudes: [0.5, 0])
    let chunks = await harness.finishAndCollect()
    // Averaging the two channels would halve the level.
    #expect(peak(chunks) > Int(0.45 * 32_767))
  }

  @Test func interleavedChannelsAreAveraged() async throws {
    let harness = Harness()
    try harness.play(
      seconds: 0.5, rate: 48_000, frames: 4_800, amplitudes: [0.5, -0.5], interleaved: true)
    let chunks = await harness.finishAndCollect()
    #expect(peak(chunks) < 200)  // Opposite channels cancel: only converter noise is left.
    #expect(!chunks.isEmpty)
  }

  @Test func aRateChangeMidStreamKeepsEveryFrame() async throws {
    let harness = Harness()
    // The default input changed to a 44.1 kHz microphone after a rebuild.
    try harness.play(seconds: 0.5, rate: 48_000, frames: 4_800, amplitudes: [0.5])
    try harness.play(seconds: 0.5, rate: 44_100, frames: 4_410, amplitudes: [0.5])
    let chunks = await harness.finishAndCollect()
    let total = chunks.reduce(0) { $0 + $1.samples.count }
    #expect(abs(total - 16_000) <= 3)
  }

  @Test func anEmptyBufferWritesNothing() throws {
    let ring = SampleRing()
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
    buffer.frameLength = 0
    MicIO.copy(buffer, hostTime: mach_absolute_time(), into: ring)
    #expect(ring.bufferedSlices == 0)
  }
}
