// The tap description, the private aggregate device and the IO block follow the M1 tap spike
// (Tools/tap-spike), whose process listing is adapted from fastrepl/anarlog (MIT, see NOTICE).

import AkkadCore
import CoreAudio
import Darwin
import Foundation
import Synchronization
import os

extension TargetApp {
  /// Bundle IDs for `CATapDescription.bundleIDs`, which takes whole bundle IDs, not prefixes.
  /// Fixed per app: the tap never follows `ProcessMatcher`. Chrome's list is the one verified on
  /// real Meet calls (Tools/tap-spike/FINDINGS.md); unverified apps use their prefixes as-is.
  var tapBundleIDs: Set<String> {
    switch self {
    case .chrome:
      ["com.google.Chrome", "com.google.Chrome.helper", "com.google.Chrome.helper.Renderer"]
    default:
      Set(bundleIDPrefixes)
    }
  }
}

/// Captures a call app's audio (the remote side of the call) with a Core Audio process tap.
///
/// - Tap: `CATapDescription.bundleIDs` with process restore, mono mixdown, unmuted, private,
///   not exclusive (the spike's winning mode). macOS keeps tapping the app's processes when they
///   restart, so no PID tracking is needed.
/// - Device: a private aggregate device holding only the tap (auto-start, drift compensation).
/// - Data path: the IO block downmixes into a `SampleRing` and wakes a `TapConsumer`, which
///   resamples to 16 kHz mono Int16 and yields `AudioChunk`s of about 10 ms.
/// - Recovery: the tap is rebuilt (status `.rebuilding`, then `.running`) when the default
///   output device changes, the tap's format changes or coreaudiod restarts. A failed build is
///   retried a few times before the status becomes `.failed`.
/// - Status: `.waitingForApp` while no audio process of the app exists or no tap is built yet
///   (the tap is built before the app plays when macOS allows it, so audio flows as soon as it
///   does); `.permissionLikelyDenied` from `SilenceDiagnoser`, until real audio is heard.
/// - `ProcessMatcher` only feeds `appIsPlaying` and the status. It matches by bundle-ID prefix,
///   so Chrome Beta or Canary playing counts as Chrome playing (accepted for M1); their audio is
///   not tapped, because the tap list is fixed.
///
/// Threading: Core Audio objects and the fields marked "control" are confined to `control`;
/// property listeners and the refresh timer run there too and hold the capture weakly.
public final class ProcessTapCapture: AudioCapture, @unchecked Sendable {
  public let status: AsyncStream<CaptureStatus>

  private let target: TargetApp
  private let listing: any AudioProcessListing
  private let shared: CaptureShared
  private let ring = SampleRing()
  private let control = DispatchQueue(label: "dev.akkad.audio.tap.control")
  private let io = DispatchQueue(label: "dev.akkad.audio.tap.io", qos: .userInteractive)

  // Control.
  private var session: UInt64 = 0
  private var isActive = false
  private var consumer: TapConsumer?
  private var graph: TapGraph?
  private var refreshTimer: (any DispatchSourceTimer)?
  private var isRebuildScheduled = false
  private var failedRebuilds = 0

  private static let rebuildDelay = DispatchTimeInterval.milliseconds(100)
  private static let rebuildRetryDelay = DispatchTimeInterval.milliseconds(500)
  private static let maxRebuildAttempts = 5

  public init(target: TargetApp, listing: any AudioProcessListing = SystemAudioProcessList()) {
    self.target = target
    self.listing = listing
    let (status, continuation) = AsyncStream.makeStream(
      of: CaptureStatus.self, bufferingPolicy: .bufferingNewest(8))
    self.status = status
    shared = CaptureShared(continuation: continuation)
  }

  deinit {
    // Nothing else holds the capture now: listeners and timers only hold it weakly.
    refreshTimer?.cancel()
    graph?.teardown()
    consumer?.finish()
    shared.finish()
  }

  public func start() async throws -> AsyncStream<AudioChunk> {
    try await withCheckedThrowingContinuation { continuation in
      control.async { [self] in
        continuation.resume(with: Result { try startOnControl() })
      }
    }
  }

  public func stop() async {
    await withCheckedContinuation { continuation in
      control.async { [self] in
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
    let consumer = TapConsumer(ring: ring, shared: shared, continuation: chunks)
    self.consumer = consumer
    isActive = true

    let matched = matchedProcesses() ?? []
    var isTapReady = false
    do {
      try buildGraph()
      isTapReady = true
    } catch {
      // A bundle-ID tap may not be creatable before the app has opened audio: wait for it
      // and build from the refresh path. With the app present, the failure is real.
      guard matched.isEmpty else {
        isActive = false
        self.consumer = nil
        consumer.finish()
        throw error
      }
      let detail = String(describing: error)
      log.info("Tap not built yet, waiting for the app: \(detail, privacy: .public)")
    }
    shared.update {
      $0 = CaptureStatusModel()
      $0.isActive = true
      $0.isAppPresent = !matched.isEmpty
      $0.isTapReady = isTapReady
    }
    shared.appIsPlaying.store(matched.contains(where: \.isRunningOutput), ordering: .relaxed)
    startRefreshTimer()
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
    refreshTimer?.cancel()
    refreshTimer = nil
    graph?.teardown()
    graph = nil
    consumer?.finish()
    consumer = nil
    isRebuildScheduled = false
    failedRebuilds = 0
    shared.appIsPlaying.store(false, ordering: .relaxed)
    shared.update { $0 = CaptureStatusModel() }
  }

  // MARK: Processes (control)

  /// The target's audio processes, or nil when Core Audio cannot list them right now.
  private func matchedProcesses() -> [AudioProcessInfo]? {
    guard let processes = try? listing.current() else { return nil }
    let ids = Set(ProcessMatcher.match(processes, target: target))
    return processes.filter { ids.contains($0.objectID) }
  }

  private func startRefreshTimer() {
    let timer = DispatchSource.makeTimerSource(queue: control)
    // `IsRunningOutput` has no list-level notification, so poll it once a second.
    timer.schedule(deadline: .now() + 1, repeating: 1)
    timer.setEventHandler { [weak self] in self?.refreshProcesses() }
    timer.activate()
    refreshTimer = timer
  }

  private func refreshProcesses() {
    guard isActive, let matched = matchedProcesses() else { return }
    shared.appIsPlaying.store(matched.contains(where: \.isRunningOutput), ordering: .relaxed)
    shared.update { $0.isAppPresent = !matched.isEmpty }
    // No tap yet (it could not be built before the app opened audio): build it now, through
    // the same retrying path as a rebuild. `.failed` stays until the next `start()`.
    if graph == nil, !matched.isEmpty, shared.current.failure == nil {
      scheduleRebuild("the app opened audio")
    }
  }

  // MARK: Rebuild (control)

  /// Coalesces bursts (an output change also changes the tap format) into one rebuild.
  private func scheduleRebuild(_ reason: String) {
    guard isActive, !isRebuildScheduled else { return }
    log.info("Rebuilding the tap: \(reason, privacy: .public)")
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
      failedRebuilds = 0
      shared.update {
        $0.isRebuilding = false
        $0.isTapReady = true
        $0.failure = nil
      }
    } catch {
      failedRebuilds += 1
      let detail = String(describing: error)
      log.error(
        "Building the tap failed (attempt \(self.failedRebuilds)): \(detail, privacy: .public)")
      if failedRebuilds < Self.maxRebuildAttempts {
        // coreaudiod may still be coming back up.
        isRebuildScheduled = true
        let session = session
        control.asyncAfter(deadline: .now() + Self.rebuildRetryDelay) { [weak self] in
          guard let self, self.session == session else { return }
          self.rebuild()
        }
        return
      }
      failedRebuilds = 0
      shared.update {
        $0.isRebuilding = false
        // Without the app there is nothing to fail at: wait for it instead.
        if $0.isAppPresent { $0.failure = "\(error)" }
      }
    }
  }

  private func tapFormatChanged() {
    guard let graph else { return }
    // The IO block reads the channel layout from each buffer, but its sample rate is fixed.
    if let format = try? HAL.streamFormat(ofTap: graph.tap),
      format.mSampleRate == graph.sampleRate, Self.isSupported(format)
    {
      return
    }
    scheduleRebuild("tap format changed")
  }

  // MARK: Core Audio objects (control)

  private func buildGraph() throws {
    guard let consumer else { return }
    let graph = TapGraph()
    do {
      let uuid = UUID()
      let description = CATapDescription()
      description.bundleIDs = target.tapBundleIDs.sorted()
      description.isProcessRestoreEnabled = true
      // Explicit: an exclusive tap with no processes would tap the whole system.
      description.isExclusive = false
      description.isMixdown = true
      description.isMono = true
      description.isPrivate = true
      description.muteBehavior = .unmuted
      description.uuid = uuid
      description.name = "Akkad call audio"
      try HAL.check(
        AudioHardwareCreateProcessTap(description, &graph.tap), "AudioHardwareCreateProcessTap")

      let format = try HAL.streamFormat(ofTap: graph.tap)
      guard Self.isSupported(format) else {
        throw AudioCaptureError.unsupportedFormat(
          "\(format.mSampleRate) Hz, \(format.mChannelsPerFrame) ch, "
            + "\(format.mBitsPerChannel)-bit, flags \(format.mFormatFlags)")
      }
      graph.sampleRate = format.mSampleRate

      let aggregate: [String: Any] = [
        kAudioAggregateDeviceNameKey: "Akkad call audio",
        kAudioAggregateDeviceUIDKey: "dev.akkad.audio.tap.\(uuid.uuidString)",
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceTapAutoStartKey: true,
        kAudioAggregateDeviceTapListKey: [
          [kAudioSubTapUIDKey: uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
        ],
      ]
      try HAL.check(
        AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &graph.aggregate),
        "AudioHardwareCreateAggregateDevice")

      addListeners(to: graph)

      let ring = ring
      let sampleRate = format.mSampleRate
      try HAL.check(
        AudioDeviceCreateIOProcIDWithBlock(&graph.procID, graph.aggregate, io) {
          _, input, inputTime, _, _ in
          TapIO.copy(input, time: inputTime, sampleRate: sampleRate, into: ring)
          consumer.signal()
        }, "AudioDeviceCreateIOProcIDWithBlock")
      try HAL.check(AudioDeviceStart(graph.aggregate, graph.procID), "AudioDeviceStart")
    } catch {
      graph.teardown()
      throw error
    }
    assert(self.graph == nil, "the previous tap must be torn down first")
    self.graph = graph
    log.info("Tap running at \(graph.sampleRate) Hz")
  }

  private static func isSupported(_ format: AudioStreamBasicDescription) -> Bool {
    format.mFormatID == kAudioFormatLinearPCM
      && format.mFormatFlags & kAudioFormatFlagIsFloat != 0 && format.mBitsPerChannel == 32
      && format.mChannelsPerFrame > 0 && format.mSampleRate > 0
  }

  private func addListeners(to graph: TapGraph) {
    listen(graph, HAL.system, kAudioHardwarePropertyProcessObjectList) {
      $0.refreshProcesses()
    }
    listen(graph, HAL.system, kAudioHardwarePropertyDefaultOutputDevice) {
      $0.scheduleRebuild("default output device changed")
    }
    listen(graph, HAL.system, kAudioHardwarePropertyServiceRestarted) {
      // The restart invalidated every object ID: teardown failures are expected now.
      $0.graph?.isStale = true
      $0.scheduleRebuild("coreaudiod restarted")
    }
    listen(graph, graph.tap, kAudioTapPropertyFormat) { $0.tapFormatChanged() }
  }

  private func listen(
    _ graph: TapGraph, _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
    _ handler: @escaping @Sendable (ProcessTapCapture) -> Void
  ) {
    var address = HAL.address(selector)
    let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
      guard let self, self.isActive else { return }
      handler(self)
    }
    let status = AudioObjectAddPropertyListenerBlock(object, &address, control, block)
    guard status == noErr else {
      let name = HAL.fourCharacterCode(OSStatus(bitPattern: selector))
      log.error("Could not listen for property\(name, privacy: .public): OSStatus \(status)")
      return
    }
    graph.listeners.append(
      TapGraph.Listener(object: object, selector: selector, queue: control, block: block))
  }
}

private let log = Logger(subsystem: "dev.akkad.Akkad", category: "audio-tap")

/// The Core Audio objects of one tap build. Owned and torn down on the capture's control queue.
private final class TapGraph {
  struct Listener {
    let object: AudioObjectID
    let selector: AudioObjectPropertySelector
    let queue: DispatchQueue
    let block: AudioObjectPropertyListenerBlock
  }

  var tap = AudioObjectID(kAudioObjectUnknown)
  var aggregate = AudioObjectID(kAudioObjectUnknown)
  var procID: AudioDeviceIOProcID?
  var listeners: [Listener] = []
  var sampleRate: Double = 0
  /// Set after a coreaudiod restart, when the IDs are already gone.
  var isStale = false

  /// Releases whatever was created. Listener removal failures are logged (as info when the
  /// graph is stale); the other calls cannot fail in a way the capture could act on.
  func teardown() {
    if aggregate != kAudioObjectUnknown, let procID {
      _ = AudioDeviceStop(aggregate, procID)
      _ = AudioDeviceDestroyIOProcID(aggregate, procID)
    }
    procID = nil
    for listener in listeners {
      var address = HAL.address(listener.selector)
      let status = AudioObjectRemovePropertyListenerBlock(
        listener.object, &address, listener.queue, listener.block)
      guard status != noErr else { continue }
      let name = HAL.fourCharacterCode(OSStatus(bitPattern: listener.selector))
      if isStale {
        log.info("Removing the listener for property\(name, privacy: .public): OSStatus \(status)")
      } else {
        log.error("Removing the listener for property\(name, privacy: .public): OSStatus \(status)")
      }
    }
    listeners = []
    if aggregate != kAudioObjectUnknown {
      _ = AudioHardwareDestroyAggregateDevice(aggregate)
      aggregate = AudioObjectID(kAudioObjectUnknown)
    }
    if tap != kAudioObjectUnknown {
      _ = AudioHardwareDestroyProcessTap(tap)
      tap = AudioObjectID(kAudioObjectUnknown)
    }
  }
}

/// The IO block's work: no allocation, one short lock inside `SampleRing.write`.
enum TapIO {
  static func copy(
    _ list: UnsafePointer<AudioBufferList>, time: UnsafePointer<AudioTimeStamp>,
    sampleRate: Double, into ring: SampleRing
  ) {
    let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
    // A mono mixdown tap delivers one buffer with one channel. For an interleaved buffer the
    // channels are averaged; for non-interleaved buffers only the first one is used.
    guard let first = buffers.first, let data = first.mData else { return }
    let channels = max(1, Int(first.mNumberChannels))
    let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * channels)
    let stamp = time.pointee
    let hostTime =
      stamp.mFlags.contains(.hostTimeValid) ? stamp.mHostTime : mach_absolute_time()
    ring.write(
      data.assumingMemoryBound(to: Float.self), frames: frames, channels: channels,
      sampleRate: sampleRate, hostTime: hostTime)
  }
}
