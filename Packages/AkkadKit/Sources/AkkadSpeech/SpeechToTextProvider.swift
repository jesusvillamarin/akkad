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
}

/// Turns a stream of mono PCM chunks into speech events.
public protocol SpeechToTextProvider: Sendable {
  /// Starts transcribing `audio` in `language`. The returned stream finishes after the audio
  /// stream finishes and the provider has delivered its last committed text. Cancelling the
  /// consumer (dropping the returned stream) stops the provider.
  func start(language: Locale.Language, audio: AsyncStream<AudioChunk>) async throws
    -> AsyncStream<SpeechEvent>
}
