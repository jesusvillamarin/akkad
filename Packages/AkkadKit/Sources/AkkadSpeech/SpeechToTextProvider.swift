import AkkadAudio
import Foundation

/// What a speech-to-text provider reports while it listens to one lane.
public enum SpeechEvent: Sendable, Equatable {
  /// The full current uncommitted text (not a delta). Each partial replaces the previous one.
  case partial(String)
  /// Finalized text for the stretch of audio the previous partials covered.
  case committed(String)
  /// The provider decided the speaker finished their turn.
  case turnEnded
  /// A remote provider lost its connection and is trying to reconnect.
  case connectionLost
  /// A remote provider reconnected after `connectionLost`.
  case reconnected
  /// The provider stopped for good; the stream ends right after. `reason` is short text for
  /// the status line (a server error type, for example). It never contains a key.
  case failed(String)
}

/// Turns a stream of mono PCM chunks into speech events.
public protocol SpeechToTextProvider: Sendable {
  /// Starts transcribing `audio` in `language`. The returned stream finishes after the audio
  /// stream finishes and the provider has delivered its last committed text. Cancelling the
  /// consumer (dropping the returned stream) stops the provider.
  func start(language: Locale.Language, audio: AsyncStream<AudioChunk>) async throws
    -> AsyncStream<SpeechEvent>
  /// Gets ready to `start` in `language` soon: downloads or loads what the first `start`
  /// would otherwise wait for (an on-device model). Sessions call it at start, without waiting,
  /// for the languages they will need later (say-it).
  func prepare(language: Locale.Language) async throws
}

extension SpeechToTextProvider {
  /// Nothing to prepare (the default, for providers that only open a connection).
  public func prepare(language: Locale.Language) async throws {}
}
