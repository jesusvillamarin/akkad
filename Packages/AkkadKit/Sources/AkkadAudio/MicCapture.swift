@preconcurrency import AVFoundation
import Darwin
import Foundation
import os

public enum MicCaptureError: Error, Equatable, CustomStringConvertible {
  /// Microphone access is denied or restricted (System Settings > Privacy & Security).
  case permissionDenied
  /// The default input device reports no channels or a zero sample rate (no microphone).
  case noInputDevice
  /// The engine could not be configured or started.
  case engineFailed(String)

  public var description: String {
    switch self {
    case .permissionDenied: "microphone permission denied"
    case .noInputDevice: "no microphone input device"
    case .engineFailed(let detail): "microphone engine failed: \(detail)"
    }
  }
}

// MARK: - Permission

enum MicAuthorization: Sendable, Equatable {
  case authorized
  case notDetermined
  /// Denied by the user, or restricted by policy: either way the app cannot ask again.
  case denied
}

/// Microphone access, behind a protocol so the decision logic runs without hardware or a prompt.
protocol MicrophonePermission: Sendable {
  func authorization() -> MicAuthorization
  /// Shows the system prompt. Only called while `authorization()` is `.notDetermined`.
  func requestAccess() async -> Bool
}

struct SystemMicrophonePermission: MicrophonePermission {
  func authorization() -> MicAuthorization {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: .authorized
    case .notDetermined: .notDetermined
    case .denied, .restricted: .denied
    @unknown default: .denied
    }
  }

  func requestAccess() async -> Bool {
    await AVCaptureDevice.requestAccess(for: .audio)
  }
}

enum MicrophoneAccess {
  /// Returns when the microphone may be used. Asks (once, through the system prompt) only when
  /// the user has not decided yet; never asks again after a refusal.
  static func ensure(_ permission: some MicrophonePermission) async throws {
    switch permission.authorization() {
    case .authorized:
      return
    case .denied:
      throw MicCaptureError.permissionDenied
    case .notDetermined:
      guard await permission.requestAccess() else { throw MicCaptureError.permissionDenied }
    }
  }
}

// MARK: - Format, copy and rebuild rules

/// What the capture needs to know about the input node's format.
struct MicInputFormat: Equatable, Sendable {
  var sampleRate: Double
  var channelCount: Int
  var isFloat32: Bool

  init(sampleRate: Double, channelCount: Int, isFloat32: Bool = true) {
    self.sampleRate = sampleRate
    self.channelCount = channelCount
    self.isFloat32 = isFloat32
  }

  init(_ format: AVAudioFormat) {
    self.init(
      sampleRate: format.sampleRate, channelCount: Int(format.channelCount),
      isFloat32: format.commonFormat == .pcmFormatFloat32)
  }

  /// A zero rate or no channels means there is no input device; anything but float32 cannot go
  /// through the ring.
  func validate() throws {
    guard sampleRate > 0, channelCount > 0 else { throw MicCaptureError.noInputDevice }
    guard isFloat32 else {
      throw AudioCaptureError.unsupportedFormat(
        "\(sampleRate) Hz, \(channelCount) ch, not 32-bit float")
    }
  }

  enum ConfigurationChange: Equatable {
    /// Running with the format the tap was installed with: nothing happened that matters.
    case ignore
    /// Stopped by the change, but the input is the same: starting it again is enough. This
    /// keeps voice processing as it is, so it cannot post another change.
    case restart
    /// The input moved to another format: the tap is stale, so build a new engine.
    case rebuild
  }

  /// What an `AVAudioEngineConfigurationChange` calls for. The engine stops itself before it
  /// posts the notification, and enabling voice processing can post it right after a start, so a
  /// running engine on an unchanged format must not be touched.
  static func configurationChange(
    engineIsRunning: Bool, tap: Self, input: Self
  ) -> ConfigurationChange {
    guard tap == input else { return .rebuild }
    return engineIsRunning ? .ignore : .restart
  }
}

/// The input tap's work: no allocation, one short lock inside `SampleRing.write`.
enum MicIO {
  /// Copies one tap buffer into the ring, which cuts it into slices of at most 20 ms.
  ///
  /// Tap buffers are non-interleaved float32. Only the first channel is used: with voice
  /// processing on, it is the processed microphone signal, and averaging in the others would
  /// lower its level. An interleaved buffer (not expected from the engine) is averaged to mono
  /// by the ring.
  static func copy(_ buffer: AVAudioPCMBuffer, hostTime: UInt64, into ring: SampleRing) {
    let frames = Int(buffer.frameLength)
    guard frames > 0, let channels = buffer.floatChannelData else { return }
    let format = buffer.format
    ring.write(
      channels[0], frames: frames, channels: format.isInterleaved ? Int(format.channelCount) : 1,
      sampleRate: format.sampleRate, hostTime: hostTime)
  }
}

/// Two limits on engine rebuilds. A failed build is retried a few times in a row before the
/// capture gives up. And configuration changes handled (restarts and rebuilds, whatever their
/// outcome) are capped per time window, so a device that keeps reconfiguring itself, or a change
/// that our own restart provokes, ends in a failure instead of an endless loop.
struct MicRebuildPolicy: Equatable {
  enum Outcome: Equatable {
    case retry
    case giveUp
  }

  let maxAttempts: Int
  let maxChanges: Int
  let window: Duration
  private(set) var failures = 0
  private var changes: [ContinuousClock.Instant] = []

  init(maxAttempts: Int = 5, maxChanges: Int = 3, window: Duration = .seconds(10)) {
    self.maxAttempts = maxAttempts
    self.maxChanges = maxChanges
    self.window = window
  }

  /// Counts one handled configuration change. False when it is more than `maxChanges` within
  /// `window`: the capture should fail instead of handling it.
  mutating func allowChange(at now: ContinuousClock.Instant) -> Bool {
    changes.removeAll { now - $0 >= window }
    guard changes.count < maxChanges else { return false }
    changes.append(now)
    return true
  }

  /// Counts one failed build. After the last allowed attempt the count starts over.
  mutating func recordFailure() -> Outcome {
    failures += 1
    guard failures < maxAttempts else {
      failures = 0
      return .giveUp
    }
    return .retry
  }

  mutating func recordSuccess() {
    failures = 0
  }

  /// Forgets both counts (a new session).
  mutating func reset() {
    failures = 0
    changes = []
  }
}

// MARK: - Capture

/// Captures the user's own voice (the local side of the call) with `AVAudioEngine`.
///
/// - Echo cancellation: voice processing on the input node removes the call audio that comes out
///   of the speakers, so the remote side is not transcribed as "me". Other-audio ducking is set
///   to the minimum, with advanced ducking off, so Chrome's volume is not lowered.
/// - Data path: the same as `ProcessTapCapture`. The input tap copies each buffer into a
///   `SampleRing` (cut into slices of at most 20 ms) and wakes a `TapConsumer`, which resamples
///   to 16 kHz mono Int16 and yields `AudioChunk`s. The tap's buffer size is only a request:
///   the engine decides how often it calls the tap, so chunks can arrive in bursts.
/// - Permission: checked in `start()`. Not yet decided shows the system prompt; denied (or
///   restricted) sets the status to `.failed("microphone permission denied")` and throws
///   `MicCaptureError.permissionDenied`, before an engine exists.
/// - Recovery: `AVAudioEngineConfigurationChange` (a headset plugged in, the default input
///   changed) builds a new engine, because the old tap's format is stale. The status goes
///   `.rebuilding`, then `.running`. A failed build is retried a few times before `.failed`.
/// - Status: there is no target app, so the status is `.running`, `.rebuilding` or `.failed`.
///   A silent microphone is not a permission problem, so `.permissionLikelyDenied` never occurs.
///
/// Threading: the engine and the fields marked "control" are confined to `control`. The
/// notification observer holds the capture weakly and hops onto `control`.
public final class MicCapture: AudioCapture, @unchecked Sendable {
  public let status: AsyncStream<CaptureStatus>

  private let echoCancellation: Bool
  private let permission: any MicrophonePermission
  private let shared: CaptureShared
  private let ring = SampleRing()
  private let control = DispatchQueue(label: "dev.akkad.audio.mic.control")

  // Control.
  private var session: UInt64 = 0
  /// Counts `stop()` calls, so a `start()` that waited on the permission prompt can tell that it
  /// was stopped in the meantime.
  private var stopCount: UInt64 = 0
  private var isActive = false
  private var consumer: TapConsumer?
  private var graph: MicGraph?
  /// Numbers the engines built, so a notification can be matched to the engine that posted it.
  private var buildCount: UInt64 = 0
  private var isRebuildScheduled = false
  private var rebuildPolicy = MicRebuildPolicy()

  private static let rebuildDelay = DispatchTimeInterval.milliseconds(100)
  private static let rebuildRetryDelay = DispatchTimeInterval.milliseconds(500)
  private static let tapBufferSize: AVAudioFrameCount = 1_024
  static let unstableConfigurationMessage = "audio configuration keeps changing"

  public convenience init(echoCancellation: Bool = true) {
    self.init(echoCancellation: echoCancellation, permission: SystemMicrophonePermission())
  }

  init(echoCancellation: Bool, permission: any MicrophonePermission) {
    self.echoCancellation = echoCancellation
    self.permission = permission
    let (status, continuation) = AsyncStream.makeStream(
      of: CaptureStatus.self, bufferingPolicy: .bufferingNewest(8))
    self.status = status
    shared = CaptureShared(continuation: continuation)
  }

  deinit {
    // Nothing else holds the capture now: the observer only holds it weakly.
    graph?.teardown()
    consumer?.finish()
    shared.finish()
  }

  /// Throws `CancellationError` when `stop()` was called while the permission prompt was open:
  /// the caller asked to stop, so the microphone must not come on once the user answers.
  public func start() async throws -> AsyncStream<AudioChunk> {
    let stopCountAtStart = await withCheckedContinuation { continuation in
      control.async { [self] in continuation.resume(returning: stopCount) }
    }
    do {
      try await MicrophoneAccess.ensure(permission)
    } catch {
      await announceFailure(String(describing: error))
      throw error
    }
    return try await withCheckedThrowingContinuation { continuation in
      control.async { [self] in
        continuation.resume(
          with: Result {
            guard stopCount == stopCountAtStart else { throw CancellationError() }
            return try startOnControl()
          })
      }
    }
  }

  public func stop() async {
    await withCheckedContinuation { continuation in
      control.async { [self] in
        stopCount &+= 1
        stopOnControl()
        continuation.resume()
      }
    }
  }

  // MARK: Start and stop (control)

  private func startOnControl() throws -> AsyncStream<AudioChunk> {
    guard !isActive else { throw AudioCaptureError.alreadyRunning }
    session &+= 1
    let session = session
    // About 5 s of 10 ms chunks; a stalled reader loses the oldest audio, not the newest.
    let (stream, chunks) = AsyncStream.makeStream(
      of: AudioChunk.self, bufferingPolicy: .bufferingNewest(500))
    ring.reset()
    rebuildPolicy.reset()
    let consumer = TapConsumer(ring: ring, shared: shared, continuation: chunks)
    self.consumer = consumer
    isActive = true
    do {
      try buildGraph()
    } catch {
      isActive = false
      self.consumer = nil
      consumer.finish()
      reportFailure(String(describing: error))
      throw error
    }
    shared.update {
      $0 = CaptureStatusModel()
      $0.isActive = true
      // No target app for the mic: the input device stands in for it.
      $0.isAppPresent = true
      $0.isTapReady = true
    }
    chunks.onTermination = { [weak self] termination in
      // The reader went away: stop capturing. `.finished` is our own `stop()`.
      guard case .cancelled = termination else { return }
      self?.control.async { [weak self] in
        guard let self, self.session == session else { return }
        self.stopOnControl()
      }
    }
    return stream
  }

  private func stopOnControl() {
    guard isActive else { return }
    isActive = false
    session &+= 1
    graph?.teardown()
    graph = nil
    consumer?.finish()
    consumer = nil
    isRebuildScheduled = false
    rebuildPolicy.reset()
    shared.update { $0 = CaptureStatusModel() }
  }

  // MARK: Failure status

  /// Yields `.failed` for a start that did not begin capturing, then goes back to "not active"
  /// so that the next `start()` begins from a clean status. Control.
  private func reportFailure(_ message: String) {
    shared.update {
      $0 = CaptureStatusModel()
      $0.isActive = true
      $0.failure = message
    }
    shared.update { $0 = CaptureStatusModel() }
  }

  /// A refused start that never reached `startOnControl()`.
  private func announceFailure(_ message: String) async {
    await withCheckedContinuation { continuation in
      control.async { [self] in
        // A running capture keeps its own status.
        if !isActive { reportFailure(message) }
        continuation.resume()
      }
    }
  }

  // MARK: Rebuild (control)

  /// Coalesces bursts of notifications into one rebuild.
  private func scheduleRebuild(_ reason: String) {
    guard isActive, !isRebuildScheduled else { return }
    log.info("Rebuilding the engine: \(reason, privacy: .public)")
    isRebuildScheduled = true
    shared.update { $0.isRebuilding = true }
    let session = session
    control.asyncAfter(deadline: .now() + Self.rebuildDelay) { [weak self] in
      guard let self, self.session == session else { return }
      self.rebuild()
    }
  }

  private func rebuild() {
    isRebuildScheduled = false
    guard isActive else { return }
    graph?.teardown()
    graph = nil
    shared.update { $0.isTapReady = false }
    do {
      try buildGraph()
      rebuildPolicy.recordSuccess()
      shared.update {
        $0.isRebuilding = false
        $0.isTapReady = true
        $0.failure = nil
      }
    } catch {
      let detail = String(describing: error)
      switch rebuildPolicy.recordFailure() {
      case .retry:
        log.error("Building the engine failed, retrying: \(detail, privacy: .public)")
        // The new default input may still be settling.
        isRebuildScheduled = true
        let session = session
        control.asyncAfter(deadline: .now() + Self.rebuildRetryDelay) { [weak self] in
          guard let self, self.session == session else { return }
          self.rebuild()
        }
      case .giveUp:
        log.error("Building the engine failed, giving up: \(detail, privacy: .public)")
        shared.update {
          $0.isRebuilding = false
          $0.failure = detail
        }
      }
    }
  }

  private func configurationChanged(ofBuild build: UInt64) {
    // A notification from an engine that has been replaced since is stale. A rebuild already
    // scheduled will see the new configuration anyway.
    guard isActive, !isRebuildScheduled, let graph, graph.build == build else { return }
    let input = MicInputFormat(graph.engine.inputNode.outputFormat(forBus: 0))
    let change = MicInputFormat.configurationChange(
      engineIsRunning: graph.engine.isRunning, tap: graph.format, input: input)
    guard change != .ignore else { return }
    guard rebuildPolicy.allowChange(at: .now) else {
      log.error("The audio configuration keeps changing: giving up")
      self.graph?.teardown()
      self.graph = nil
      shared.update {
        $0.isRebuilding = false
        $0.isTapReady = false
        $0.failure = Self.unstableConfigurationMessage
      }
      return
    }
    if change == .restart {
      // The input is the same and only the engine stopped: start it in place. Voice processing
      // stays enabled, so this does not provoke another notification.
      log.info("Restarting the engine in place")
      shared.update { $0.isRebuilding = true }
      do {
        try graph.engine.start()
        shared.update { $0.isRebuilding = false }
        return
      } catch {
        let detail = String(describing: error)
        log.error("Restarting in place failed: \(detail, privacy: .public)")
      }
    }
    scheduleRebuild("audio configuration changed")
  }

  // MARK: Engine (control)

  private func buildGraph() throws {
    guard let consumer else { return }
    buildCount &+= 1
    let graph = MicGraph(engine: AVAudioEngine(), build: buildCount)
    do {
      let input = graph.engine.inputNode
      // Before the format is read: voice processing changes it.
      try input.setVoiceProcessingEnabled(echoCancellation)
      if echoCancellation {
        input.voiceProcessingOtherAudioDuckingConfiguration =
          AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
            enableAdvancedDucking: false, duckingLevel: .min)
      }
      let format = input.outputFormat(forBus: 0)
      let micFormat = MicInputFormat(format)
      try micFormat.validate()
      graph.format = micFormat

      let ring = ring
      // A nil format follows the node, so a device switch cannot make the two disagree (that
      // raises an Objective-C exception); `MicIO.copy` reads the rate from each buffer anyway.
      input.installTap(onBus: 0, bufferSize: Self.tapBufferSize, format: nil) { buffer, when in
        let hostTime = when.isHostTimeValid ? when.hostTime : mach_absolute_time()
        MicIO.copy(buffer, hostTime: hostTime, into: ring)
        consumer.signal()
      }
      graph.hasTap = true

      let build = graph.build
      graph.observer = NotificationCenter.default.addObserver(
        forName: .AVAudioEngineConfigurationChange, object: graph.engine, queue: nil
      ) { [weak self] _ in
        self?.control.async { [weak self] in self?.configurationChanged(ofBuild: build) }
      }

      graph.engine.prepare()
      try graph.engine.start()
    } catch {
      graph.teardown()
      if error is MicCaptureError || error is AudioCaptureError { throw error }
      throw MicCaptureError.engineFailed(String(describing: error))
    }
    assert(self.graph == nil, "the previous engine must be torn down first")
    self.graph = graph
    let micFormat = graph.format
    let aec = echoCancellation
    log.info(
      "Microphone running at \(micFormat.sampleRate) Hz, \(micFormat.channelCount) ch, AEC \(aec)")
  }
}

private let log = Logger(subsystem: "dev.akkad.Akkad", category: "audio-mic")

/// One engine and what was installed on it. Owned and torn down on the capture's control queue.
private final class MicGraph {
  let engine: AVAudioEngine
  var format = MicInputFormat(sampleRate: 0, channelCount: 0)
  var hasTap = false
  var observer: (any NSObjectProtocol)?

  /// Which build made this graph (`MicCapture.buildCount`).
  let build: UInt64

  init(engine: AVAudioEngine, build: UInt64) {
    self.engine = engine
    self.build = build
  }

  func teardown() {
    if let observer {
      NotificationCenter.default.removeObserver(observer)
      self.observer = nil
    }
    if hasTap {
      engine.inputNode.removeTap(onBus: 0)
      hasTap = false
    }
    engine.stop()
  }
}
