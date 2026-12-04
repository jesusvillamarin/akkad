/// Flags a capture that is probably blocked by the System Audio Recording permission.
///
/// When the permission is missing, macOS still runs the tap but delivers all-zero audio. So:
/// if every chunk has been exactly zero for `window` of audio while the target app reports that
/// it is playing, the permission is likely denied. A chunk with any non-zero sample, or a chunk
/// fed while the app is not playing, starts the count again.
///
/// Time is the sum of chunk durations (samples / sampleRate, in integer nanoseconds), never wall
/// clock, so the result is deterministic.
///
/// A granted tap also delivers exact zeros while nobody on the call speaks, so a true result is
/// only a hint; `ProcessTapCapture` stops asking once it has heard real audio.
public struct SilenceDiagnoser: Sendable {
  public let window: Duration
  private var silentNanos: Int64 = 0

  public init(window: Duration = .seconds(5)) {
    self.window = window
  }

  /// Returns true when the permission is likely denied.
  public mutating func feed(chunk: AudioChunk, appIsPlaying: Bool) -> Bool {
    guard appIsPlaying else {
      silentNanos = 0
      return false
    }
    guard !chunk.samples.isEmpty, chunk.sampleRate > 0 else { return isSuspicious }
    guard chunk.samples.allSatisfy({ $0 == 0 }) else {
      silentNanos = 0
      return false
    }
    silentNanos += Int64((Double(chunk.samples.count) * 1e9 / chunk.sampleRate).rounded())
    return isSuspicious
  }

  private var isSuspicious: Bool {
    let components = window.components
    let windowNanos = components.seconds * 1_000_000_000 + components.attoseconds / 1_000_000_000
    return silentNanos >= windowNanos
  }
}
