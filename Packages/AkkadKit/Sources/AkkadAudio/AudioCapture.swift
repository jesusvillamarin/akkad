/// A source of call audio, delivered as 16 kHz mono chunks.
public protocol AudioCapture: Sendable {
  /// Starts capturing. The stream finishes after `stop()`.
  func start() async throws -> AsyncStream<AudioChunk>
  func stop() async
  /// Capture health for the UI. One stream for the capture's lifetime; read it from one place.
  var status: AsyncStream<CaptureStatus> { get }
}

public enum CaptureStatus: Sendable, Equatable {
  /// Audio is flowing from the target app.
  case running
  /// The target app has no audio process yet (not open, or not in a call), or the tap could not
  /// be built until it has one.
  case waitingForApp
  /// The app is playing but the tap hears only zeros: System Audio Recording is probably off.
  case permissionLikelyDenied
  /// The tap is being rebuilt (output device, tap format or audio service changed).
  case rebuilding
  /// Capture stopped working and could not recover.
  case failed(String)
}

public enum AudioCaptureError: Error, Equatable {
  case alreadyRunning
  case unsupportedFormat(String)
}

/// The inputs that decide the capture status, and the rule that turns them into one value.
/// Most important first: failure, then rebuilding, then no app or no tap, then a suspected
/// permission. `.running` needs a built tap.
struct CaptureStatusModel: Equatable {
  var isActive = false
  var failure: String?
  var isRebuilding = false
  var isAppPresent = false
  var isTapReady = false
  var isPermissionSuspected = false

  /// Nil while capture is not active: nothing to report.
  var status: CaptureStatus? {
    guard isActive else { return nil }
    if let failure { return .failed(failure) }
    if isRebuilding { return .rebuilding }
    if !isAppPresent || !isTapReady { return .waitingForApp }
    if isPermissionSuspected { return .permissionLikelyDenied }
    return .running
  }
}
