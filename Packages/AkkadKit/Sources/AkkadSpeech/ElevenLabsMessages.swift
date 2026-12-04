import Foundation

// ElevenLabs Scribe realtime speech-to-text: wire format.
//
// Source: the live API reference, read 2026-12-03:
// https://elevenlabs.io/docs/api-reference/speech-to-text/v-1-speech-to-text-realtime
//
// Endpoint: `wss://api.elevenlabs.io/v1/speech-to-text/realtime`
//
// Query parameters Akkad sends:
// - `model_id=scribe_v3_live` (default is `scribe_v2_realtime`)
// - `audio_format=pcm_16000` (16-bit signed little-endian mono PCM at 16 kHz)
// - `commit_strategy=turn_prediction` (others: `manual` default, `vad`)
// - `language_code=<ISO 639-1 or 639-3>`, omitted when unknown (the server then detects it)
// Everything else keeps its default (`include_timestamps=false`, `diarize=false`, ...).
//
// Auth: header `xi-api-key: <key>`. The key never goes in the URL (the alternative `token`
// query parameter is for single-use client tokens, which Akkad doesn't use).
//
// Client -> server, audio:
//   {"message_type":"input_audio_chunk","audio_base_64":"<base64 PCM16 LE>",
//    "commit":false,"sample_rate":16000}
// `commit`, `sample_rate` are required. `previous_text` (optional, first chunk only) is unused.
//
// Server -> client (every message carries `message_type`):
// - `session_started` {session_id, config}: ignored beyond proving the session is healthy.
// - `partial_transcript` {text}: interim text for the current segment, may still change.
// - `committed_transcript` {text}: stable text for a finished segment.
// - `committed_transcript_with_timestamps`: only sent with `include_timestamps=true`; ignored so
//   a commit can never be reported twice.
// - `warning`, `keyterms_*`, `diarized_transcript`, entity/redaction/edit messages: ignored.
// - Errors {error}: `error`, `auth_error`, `quota_exceeded`, `commit_throttled`,
//   `unaccepted_terms`, `rate_limited`, `queue_overflow`, `resource_exhausted`,
//   `session_time_limit_exceeded`, `input_error`, `invalid_request`, `chunk_size_exceeded`,
//   `insufficient_audio_activity`, `transcriber_error`.
//
// Not stated by the reference (verify against live behaviour):
// - That every `committed_transcript` under `turn_prediction` marks an end of turn. Akkad
//   assumes so and emits `.committed(text)` then `.turnEnded`.
// - That a manual `commit: true` is accepted under `turn_prediction` (used once, when the audio
//   ends, to flush the last segment; a bounded wait covers the case where it isn't).
// - What makes the server answer `input_error`. Akkad never sends a commit without audio: the
//   final commit carries at least 10 ms (the tail, padded with zeros), in case an empty commit
//   is refused. An `input_error` in reply to the final commit ends the run without losing the
//   partial that was showing; at any other time it stays fatal.
// - Whether the server closes the socket after an error message. Akkad reconnects itself on
//   recoverable errors either way.
// - What `insufficient_audio_activity` measures: whether the all-zero silence padding Akkad
//   sends during quiet stretches counts as audio activity (then the error should never come)
//   or not (then the server ends sessions during long silences). Akkad treats it as an
//   expected idle close: it closes that session itself and reconnects quietly, with no
//   `.connectionLost`/`.reconnected` (so no "reconnecting" flicker) and without spending the
//   reconnect budget. See `ElevenLabsLane` for the pacing.
// - Why `session_started.config.commit_strategy` documents only `manual`/`vad` although the
//   query parameter accepts `turn_prediction`.

/// Fixed connection settings for the ElevenLabs realtime endpoint.
enum ElevenLabsRealtimeConfig {
  static let endpoint = "wss://api.elevenlabs.io/v1/speech-to-text/realtime"
  static let modelID = "scribe_v3_live"
  static let audioFormat = "pcm_16000"
  static let commitStrategy = "turn_prediction"
  static let sampleRate = 16_000
  static let apiKeyHeader = "xi-api-key"

  /// The WebSocket upgrade request. The key travels only in the header.
  static func request(apiKey: String, language: Locale.Language?) -> URLRequest {
    var components = URLComponents(string: endpoint)!
    var items = [
      URLQueryItem(name: "model_id", value: modelID),
      URLQueryItem(name: "audio_format", value: audioFormat),
      URLQueryItem(name: "commit_strategy", value: commitStrategy),
    ]
    if let code = language?.languageCode?.identifier, !code.isEmpty {
      items.append(URLQueryItem(name: "language_code", value: code))
    }
    components.queryItems = items
    var request = URLRequest(url: components.url!)
    request.setValue(apiKey, forHTTPHeaderField: apiKeyHeader)
    return request
  }
}

/// A server message, reduced to what the provider acts on.
enum ElevenLabsServerMessage: Equatable, Sendable {
  case sessionStarted
  case partialTranscript(String)
  case committedTranscript(String)
  /// An error the provider recovers from by reconnecting (new session).
  case recoverableError(String)
  /// An error that reconnecting can't fix (bad key, no quota, terms, bad request).
  case fatalError(String)
  /// `insufficient_audio_activity`: the server ends an idle session (long silence).
  case idleClose
  /// Anything else: warnings, timestamps, diarization, unknown or malformed messages.
  case ignored

  /// Speech events for this message. Text is trimmed. A commit is an end of turn under
  /// `turn_prediction`, so it yields `.committed(text)` then `.turnEnded`; an empty commit
  /// yields only `.turnEnded` (never `.committed("")`).
  var speechEvents: [SpeechEvent] {
    switch self {
    case .partialTranscript(let text):
      return [.partial(text)]
    case .committedTranscript(let text):
      return text.isEmpty ? [.turnEnded] : [.committed(text), .turnEnded]
    case .sessionStarted, .recoverableError, .fatalError, .idleClose, .ignored:
      return []
    }
  }

  /// True for messages that prove the session works (used to reset the reconnect budget).
  var isHealthy: Bool {
    switch self {
    case .sessionStarted, .partialTranscript, .committedTranscript: true
    case .recoverableError, .fatalError, .idleClose, .ignored: false
    }
  }
}

enum ElevenLabsMessages {
  static let fatalErrorTypes: Set<String> = [
    "auth_error", "quota_exceeded", "unaccepted_terms", "invalid_request", "input_error",
    "chunk_size_exceeded",
  ]
  static let recoverableErrorTypes: Set<String> = [
    "error", "rate_limited", "queue_overflow", "resource_exhausted",
    "session_time_limit_exceeded", "transcriber_error",
  ]
  static let idleCloseType = "insufficient_audio_activity"
  /// Fatal, except in reply to the final commit (see `ElevenLabsLane.handle`).
  static let inputErrorType = "input_error"
  // `commit_throttled` is ignored: a new session doesn't fix it, and if the server closes the
  // socket the receive failure triggers a reconnect.

  private struct InputAudioChunk: Encodable {
    let messageType = "input_audio_chunk"
    let audioBase64: String
    let commit: Bool
    let sampleRate: Int

    enum CodingKeys: String, CodingKey {
      case messageType = "message_type"
      case audioBase64 = "audio_base_64"
      case commit
      case sampleRate = "sample_rate"
    }
  }

  private struct Incoming: Decodable {
    let messageType: String
    let text: String?

    enum CodingKeys: String, CodingKey {
      case messageType = "message_type"
      case text
    }
  }

  private static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    return encoder
  }()

  /// The `input_audio_chunk` JSON for `samples` (16-bit PCM, encoded little-endian).
  static func audioMessage(
    _ samples: [Int16],
    sampleRate: Int = ElevenLabsRealtimeConfig
      .sampleRate, commit: Bool = false
  ) -> String {
    var bytes = [UInt8]()
    bytes.reserveCapacity(samples.count * 2)
    for sample in samples {
      let value = UInt16(bitPattern: sample)
      bytes.append(UInt8(truncatingIfNeeded: value))
      bytes.append(UInt8(truncatingIfNeeded: value >> 8))
    }
    let chunk = InputAudioChunk(
      audioBase64: Data(bytes).base64EncodedString(), commit: commit, sampleRate: sampleRate)
    // Encoding a struct of strings, bools and ints can't fail.
    let data = try! encoder.encode(chunk)
    return String(decoding: data, as: UTF8.self)
  }

  /// Parses one server text frame. Malformed or unknown messages are `.ignored`.
  static func decode(_ text: String) -> ElevenLabsServerMessage {
    guard let message = try? JSONDecoder().decode(Incoming.self, from: Data(text.utf8)) else {
      return .ignored
    }
    let body = (message.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    switch message.messageType {
    case "session_started": return .sessionStarted
    case "partial_transcript": return .partialTranscript(body)
    case "committed_transcript": return .committedTranscript(body)
    case idleCloseType: return .idleClose
    case let type where fatalErrorTypes.contains(type): return .fatalError(type)
    case let type where recoverableErrorTypes.contains(type): return .recoverableError(type)
    default: return .ignored
    }
  }
}
