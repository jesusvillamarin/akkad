import Foundation
import Testing

@testable import AkkadSpeech

@Suite struct ElevenLabsMessagesTests {
  private func json(_ text: String) throws -> [String: Any] {
    let object = try JSONSerialization.jsonObject(with: Data(text.utf8))
    return try #require(object as? [String: Any])
  }

  @Test func audioChunkEncodesBase64LittleEndianPCM16() throws {
    // Values chosen so byte order is visible.
    var samples: [Int16] = [1, -2, 0x1234]
    samples += Array(repeating: 0, count: 157)
    #expect(samples.count == 160)

    let message = try json(ElevenLabsMessages.audioMessage(samples))
    #expect(message["message_type"] as? String == "input_audio_chunk")
    #expect(message["commit"] as? Bool == false)
    #expect(message["sample_rate"] as? Int == 16_000)
    #expect(message.count == 4)

    let base64 = try #require(message["audio_base_64"] as? String)
    let bytes = [UInt8](try #require(Data(base64Encoded: base64)))
    #expect(bytes.count == 320)
    #expect(Array(bytes.prefix(6)) == [0x01, 0x00, 0xFE, 0xFF, 0x34, 0x12])
    #expect(bytes.dropFirst(6).allSatisfy { $0 == 0 })
  }

  @Test func audioChunkCanCommit() throws {
    let message = try json(ElevenLabsMessages.audioMessage([], commit: true))
    #expect(message["commit"] as? Bool == true)
    #expect(message["audio_base_64"] as? String == "")
  }

  @Test func audioChunkDoesNotEscapeSlashes() {
    // 0xFF 0xFF 0xFF base64-encodes to "////".
    let message = ElevenLabsMessages.audioMessage([-1, -1])
    #expect(message.contains("/"))
    #expect(!message.contains("\\/"))
  }

  @Test func partialTranscriptDecodesToPartial() {
    let message = ElevenLabsMessages.decode(
      #"{"message_type":"partial_transcript","text":" hello how are "}"#)
    #expect(message == .partialTranscript("hello how are"))
    #expect(message.speechEvents == [.partial("hello how are")])
  }

  @Test func committedTranscriptIsCommitThenTurnEnd() {
    let message = ElevenLabsMessages.decode(
      #"{"message_type":"committed_transcript","text":"Hello, how are you?"}"#)
    #expect(message == .committedTranscript("Hello, how are you?"))
    #expect(message.speechEvents == [.committed("Hello, how are you?"), .turnEnded])
  }

  @Test func emptyCommitNeverYieldsEmptyCommitted() {
    let message = ElevenLabsMessages.decode(#"{"message_type":"committed_transcript","text":""}"#)
    #expect(message.speechEvents == [.turnEnded])
    let missing = ElevenLabsMessages.decode(#"{"message_type":"committed_transcript"}"#)
    #expect(missing == .committedTranscript(""))
  }

  @Test func timestampedCommitIsIgnoredSoCommitsAreNotDoubled() {
    let message = ElevenLabsMessages.decode(
      #"{"message_type":"committed_transcript_with_timestamps","text":"Hello there","words":[]}"#)
    #expect(message == .ignored)
    #expect(message.speechEvents.isEmpty)
  }

  @Test func sessionStartedIsHealthy() {
    let message = ElevenLabsMessages.decode(
      #"{"message_type":"session_started","session_id":"abc","config":{"sample_rate":16000}}"#)
    #expect(message == .sessionStarted)
    #expect(message.isHealthy)
    #expect(message.speechEvents.isEmpty)
  }

  @Test func errorsAreClassified() {
    for type in ["auth_error", "quota_exceeded", "unaccepted_terms", "invalid_request"] {
      let message = ElevenLabsMessages.decode(#"{"message_type":"\#(type)","error":"x"}"#)
      #expect(message == .fatalError(type))
    }
    for type in ["error", "rate_limited", "session_time_limit_exceeded", "transcriber_error"] {
      let message = ElevenLabsMessages.decode(#"{"message_type":"\#(type)","error":"x"}"#)
      #expect(message == .recoverableError(type))
    }
    let throttled = #"{"message_type":"commit_throttled","error":"x"}"#
    #expect(ElevenLabsMessages.decode(throttled) == .ignored)
    let idle = ElevenLabsMessages.decode(
      #"{"message_type":"insufficient_audio_activity","error":"x"}"#)
    #expect(idle == .idleClose)
    #expect(!idle.isHealthy)
    #expect(idle.speechEvents.isEmpty)
  }

  @Test func unknownAndMalformedAreIgnored() {
    #expect(ElevenLabsMessages.decode(#"{"message_type":"warning","warning":"w"}"#) == .ignored)
    #expect(ElevenLabsMessages.decode("not json") == .ignored)
    #expect(ElevenLabsMessages.decode(#"{"text":"no type"}"#) == .ignored)
  }

  @Test func requestHasDocumentedQueryAndKeyOnlyInHeader() throws {
    let request = ElevenLabsRealtimeConfig.request(
      apiKey: "secret-key", language: Locale.Language(identifier: "es-MX"))
    let url = try #require(request.url)
    let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
    #expect(components.scheme == "wss")
    #expect(components.host == "api.elevenlabs.io")
    #expect(components.path == "/v1/speech-to-text/realtime")
    let items = Dictionary(
      uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    #expect(
      items == [
        "model_id": "scribe_v3_live",
        "audio_format": "pcm_16000",
        "commit_strategy": "turn_prediction",
        "language_code": "es",
      ])
    #expect(request.value(forHTTPHeaderField: "xi-api-key") == "secret-key")
    #expect(!url.absoluteString.contains("secret-key"))
  }
}
