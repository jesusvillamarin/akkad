import AkkadCore
import Foundation
import Synchronization
import Testing

@testable import AkkadAssist

/// Serves canned responses and records requests. Shared static state, so every suite that
/// uses it must be `.serialized` and live in this file.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
  struct Reply: Sendable {
    var status = 200
    var chunks: [String] = []
    /// Keep the response open after the chunks, until the client cancels.
    var staysOpen = false
  }

  struct Captured: Sendable {
    var url: URL?
    var method: String?
    var headers: [String: String]
    var body: Data
  }

  private static let state = Mutex<(reply: Reply, requests: [Captured], stopped: Int)>(
    (Reply(), [], 0))

  static func reset(_ reply: Reply) {
    state.withLock { $0 = (reply, [], 0) }
  }

  static var requests: [Captured] { state.withLock { $0.requests } }
  /// How many loads were stopped (cancelled) by the client.
  static var stopped: Int { state.withLock { $0.stopped } }

  static func session() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: configuration)
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    var body = request.httpBody ?? Data()
    if body.isEmpty, let stream = request.httpBodyStream {
      stream.open()
      var buffer = [UInt8](repeating: 0, count: 4_096)
      while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        body.append(buffer, count: count)
      }
      stream.close()
    }
    let captured = Captured(
      url: request.url, method: request.httpMethod,
      headers: request.allHTTPHeaderFields ?? [:], body: body)
    let reply = Self.state.withLock { state in
      state.requests.append(captured)
      return state.reply
    }
    let response = HTTPURLResponse(
      url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
      headerFields: ["content-type": reply.status == 200 ? "text/event-stream" : "application/json"]
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    for chunk in reply.chunks {
      client?.urlProtocol(self, didLoad: Data(chunk.utf8))
    }
    if !reply.staysOpen { client?.urlProtocolDidFinishLoading(self) }
  }

  override func stopLoading() {
    Self.state.withLock { $0.stopped += 1 }
  }
}

private let key = "sk-ant-test-SECRET-123"

private func event(_ name: String, _ data: String) -> String {
  "event: \(name)\ndata: \(data)\n\n"
}

private func textDelta(_ text: String) -> String {
  event(
    "content_block_delta",
    #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"\#(text)"}}"#)
}

private let start = event(
  "message_start", #"{"type":"message_start","message":{"id":"msg_1","model":"claude-opus-5-5"}}"#)
private let thinking =
  event(
    "content_block_start",
    #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#)
  + event(
    "content_block_delta",
    #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":""}}"#)
private let ping = event("ping", #"{"type":"ping"}"#)
private func stop(_ reason: String) -> String {
  event("message_delta", #"{"type":"message_delta","delta":{"stop_reason":"\#(reason)"}}"#)
    + event("message_stop", #"{"type":"message_stop"}"#)
}

private func collect(_ stream: AsyncThrowingStream<String, Error>) async throws -> [String] {
  var chunks: [String] = []
  for try await chunk in stream { chunks.append(chunk) }
  return chunks
}

private func client(_ apiKey: String = key) -> ClaudeClient {
  ClaudeClient(apiKey: apiKey, model: "claude-opus-5-5", session: StubURLProtocol.session())
}

private let noContext = ConversationContext()
private let system = [SystemBlock(text: "sys", cached: true)]
private let messages = [ChatMessage.user("hello")]

@Suite(.serialized) struct ClaudeClientTests {
  @Test func sendsHeadersAndTheBuiltBody() async throws {
    StubURLProtocol.reset(.init(chunks: [start, textDelta("hi"), stop("end_turn")]))
    _ = try await collect(client().streamText(system: system, messages: messages, schema: nil))

    let request = try #require(StubURLProtocol.requests.first)
    #expect(request.url == URL(string: "https://api.anthropic.com/v1/messages"))
    #expect(request.method == "POST")
    let headers = Dictionary(
      uniqueKeysWithValues: request.headers.map { ($0.key.lowercased(), $0.value) })
    #expect(headers["x-api-key"] == key)
    #expect(headers["anthropic-version"] == "2026-10-21")
    #expect(headers["anthropic-beta"] == "server-side-fallback-2026-07-01")
    #expect(headers["content-type"] == "application/json")
    #expect(request.url?.absoluteString.contains(key) == false)
    #expect(
      request.body
        == ClaudeClient.body(
          model: "claude-opus-5-5", system: system, messages: messages, schema: nil))
  }

  @Test func sendsTheClientsEffort() async throws {
    StubURLProtocol.reset(.init(chunks: [start, stop("end_turn")]))
    let high = client().with(effort: .high)
    #expect(high.effort == .high)
    _ = try await collect(high.streamText(system: system, messages: messages, schema: nil))
    let request = try #require(StubURLProtocol.requests.first)
    let body = try #require(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
    #expect((body["output_config"] as? [String: Any])?["effort"] as? String == "high")
  }

  @Test func summarizerUsesItsOwnModelWithoutEffortAndTheClientsKey() async throws {
    let text = event(
      "content_block_delta",
      #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Notes"}}"#)
    StubURLProtocol.reset(.init(chunks: [start, text, stop("end_turn")]))
    let pair = LanguagePair(
      theirs: Locale.Language(identifier: "es"), mine: Locale.Language(identifier: "en"))
    let summarizer = ConversationSummarizer(client: client().with(effort: .high), pair: pair)
    await summarizer.absorb([Segment(speaker: .remote, text: "Hola", startedAt: .now)])
    #expect(await summarizer.summary == "Notes")
    let request = try #require(StubURLProtocol.requests.first)
    let body = try #require(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
    #expect(body["model"] as? String == ConversationSummarizer.model)
    #expect(body["output_config"] == nil)
    #expect(body["fallbacks"] == nil)
    let headers = Dictionary(
      uniqueKeysWithValues: request.headers.map { ($0.key.lowercased(), $0.value) })
    #expect(headers["x-api-key"] == key)
  }

  @Test func haikuGetsNoFallbackBetaHeader() async throws {
    StubURLProtocol.reset(.init(chunks: [start, stop("end_turn")]))
    let haiku = ClaudeClient(
      apiKey: key, model: "claude-haiku-5-5", session: StubURLProtocol.session())
    _ = try await collect(haiku.streamText(system: system, messages: messages, schema: nil))
    let request = try #require(StubURLProtocol.requests.first)
    let headers = Dictionary(
      uniqueKeysWithValues: request.headers.map { ($0.key.lowercased(), $0.value) })
    #expect(headers["anthropic-beta"] == nil)
    #expect(headers["anthropic-version"] == "2026-10-21")
    let body = try #require(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
    #expect(body["fallbacks"] == nil)
  }

  @Test func warmUpOpensTheConnectionWithoutKeyOrTranscript() async throws {
    // Whatever the API answers (here a 401) is ignored: warming never fails.
    StubURLProtocol.reset(.init(status: 401, chunks: ["{}"]))
    await client().warmUp()
    let request = try #require(StubURLProtocol.requests.first)
    #expect(StubURLProtocol.requests.count == 1)
    #expect(request.method == "HEAD")
    #expect(request.url?.host() == "api.anthropic.com")
    #expect(request.body.isEmpty)
    let headers = request.headers.map { $0.key.lowercased() }
    #expect(!headers.contains("x-api-key"))
    #expect(request.url?.absoluteString.contains(key) == false)
  }

  @Test func assistantWarmUpWarmsItsClient() async throws {
    StubURLProtocol.reset(.init(status: 405))
    let pair = LanguagePair(
      theirs: Locale.Language(identifier: "es"), mine: Locale.Language(identifier: "en"))
    await Assistant(client: client(), pair: pair).warmUp()
    #expect(StubURLProtocol.requests.map(\.method) == ["HEAD"])
  }

  @Test func clientsShareOneEphemeralSessionByDefault() {
    let first = ClaudeClient(apiKey: "a", model: "claude-opus-5-5")
    let second = ClaudeClient(apiKey: "b", model: "claude-haiku-5-5")
    // One session, so the connection warmed by one request is reused by the next.
    #expect(first.session === second.session)
    #expect(first.session !== URLSession.shared)
    let configuration = first.session.configuration
    #expect(configuration.urlCache == nil || configuration.urlCache?.diskCapacity == 0)
    // No cookies are kept or sent: nothing ties one request to the next beyond the key.
    #expect(!configuration.httpShouldSetCookies)
    #expect(configuration.httpCookieStorage == nil)
    #expect(configuration.httpCookieAcceptPolicy == .never)
  }

  @Test func assistantRequestSendsTheBuilderBody() async throws {
    StubURLProtocol.reset(.init(chunks: [start, stop("end_turn")]))
    let pair = LanguagePair(
      theirs: Locale.Language(identifier: "es"), mine: Locale.Language(identifier: "en"))
    let assistant = Assistant(client: client(), pair: pair)
    for await _ in await assistant.suggest(context: noContext, latestRemoteTurn: "Hola") {}
    let request = try #require(StubURLProtocol.requests.first)
    #expect(
      request.body
        == AssistRequestBuilder.body(
          model: "claude-opus-5-5", pair: pair, context: noContext, latestRemoteTurn: "Hola"))
  }

  @Test func streamsOnlyTextDeltasInOrder() async throws {
    StubURLProtocol.reset(
      .init(chunks: [
        start + thinking + ping,
        textDelta("Hola"),
        // An event split across two network chunks.
        String(textDelta(", ¿qué").prefix(30)), String(textDelta(", ¿qué").dropFirst(30)),
        textDelta(" tal?") + stop("end_turn"),
      ]))
    let chunks = try await collect(
      client().streamText(system: system, messages: messages, schema: nil))
    #expect(chunks == ["Hola", ", ¿qué", " tal?"])
  }

  @Test func refusalThrowsRefused() async throws {
    StubURLProtocol.reset(.init(chunks: [start, textDelta("Buenos"), stop("refusal")]))
    var received: [String] = []
    await #expect(throws: ClaudeError.refused) {
      for try await chunk in client().streamText(system: system, messages: messages, schema: nil) {
        received.append(chunk)
      }
    }
    #expect(received == ["Buenos"])
  }

  @Test func maxTokensThrows() async throws {
    StubURLProtocol.reset(.init(chunks: [start, textDelta("Hol"), stop("max_tokens")]))
    await #expect(throws: ClaudeError.maxTokens) {
      _ = try await collect(client().streamText(system: system, messages: messages, schema: nil))
    }
  }

  @Test func httpErrorIsTypedAndNeverContainsTheKey() async throws {
    let body =
      #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key \#(key)"}}"#
    StubURLProtocol.reset(.init(status: 401, chunks: [body]))
    do {
      _ = try await collect(client().streamText(system: system, messages: messages, schema: nil))
      Issue.record("expected an error")
    } catch let error as ClaudeError {
      guard case .http(let status, let type, let message) = error else {
        Issue.record("unexpected \(error)")
        return
      }
      #expect(status == 401)
      #expect(type == "authentication_error")
      #expect(message?.contains("invalid x-api-key") == true)
      #expect(!String(describing: error).contains(key))
      #expect(!String(reflecting: error).contains(key))
      #expect(!error.localizedDescription.contains(key))
    }
  }

  @Test func assistantRecordsA401AsLastFailure() async throws {
    let body =
      #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#
    StubURLProtocol.reset(.init(status: 401, chunks: [body]))
    let pair = LanguagePair(
      theirs: Locale.Language(identifier: "es"), mine: Locale.Language(identifier: "en"))
    let assistant = Assistant(client: client(), pair: pair)
    var results: [AssistResult] = []
    for await result in await assistant.suggest(context: noContext, latestRemoteTurn: "Hola") {
      results.append(result)
    }
    #expect(results.isEmpty)
    #expect(
      await assistant.lastFailure
        == .http(status: 401, type: "authentication_error", message: "invalid x-api-key"))
  }

  @Test func streamErrorEventThrows() async throws {
    StubURLProtocol.reset(
      .init(chunks: [
        start,
        event(
          "error",
          #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#),
      ]))
    await #expect(throws: ClaudeError.stream(type: "overloaded_error", message: "Overloaded")) {
      _ = try await collect(client().streamText(system: system, messages: messages, schema: nil))
    }
  }

  @Test func streamWithoutMessageStopThrows() async throws {
    StubURLProtocol.reset(.init(chunks: [start, textDelta("Hol")]))
    await #expect(throws: ClaudeError.incompleteStream) {
      _ = try await collect(client().streamText(system: system, messages: messages, schema: nil))
    }
  }

  @Test func missingKeyThrowsWithoutARequest() async throws {
    StubURLProtocol.reset(.init(chunks: [start, stop("end_turn")]))
    await #expect(throws: ClaudeError.missingAPIKey) {
      _ = try await collect(client("").streamText(system: system, messages: messages, schema: nil))
    }
    #expect(StubURLProtocol.requests.isEmpty)
  }

  @Test func cancellingTheStreamCancelsTheHTTPRequest() async throws {
    StubURLProtocol.reset(.init(chunks: [start, textDelta("Hola")], staysOpen: true))
    let stream = client().streamText(system: system, messages: messages, schema: nil)
    let reader = Task {
      var chunks: [String] = []
      for try await chunk in stream { chunks.append(chunk) }
      return chunks
    }
    // Wait for the first delta, then cancel the consumer.
    let deadline = ContinuousClock.now + .seconds(5)
    while StubURLProtocol.requests.isEmpty, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    try await Task.sleep(for: .milliseconds(50))
    reader.cancel()
    _ = try? await reader.value
    while StubURLProtocol.stopped == 0, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(StubURLProtocol.stopped == 1)
  }

  @Test func clientDescriptionRedactsTheKey() {
    let client = client()
    #expect(!String(describing: client).contains(key))
    #expect(!String(reflecting: client).contains(key))
    var dumped = ""
    dump(client, to: &dumped)
    #expect(!dumped.contains(key))
  }
}

private let modelsPage = #"""
  {"data": [
    {"type": "model", "id": "claude-opus-5-5", "display_name": "Claude Opus 5.5",
     "capabilities": {"structured_outputs": {"supported": true},
       "effort": {"supported": true, "low": {"supported": true}, "medium": {"supported": true},
         "high": {"supported": true}, "xhigh": {"supported": true}, "max": {"supported": true}}}},
    {"type": "model", "id": "claude-opus-4-5", "display_name": "Claude Opus 4.5",
     "capabilities": {"structured_outputs": {"supported": true},
       "effort": {"supported": true, "low": {"supported": true}, "medium": {"supported": true},
         "high": {"supported": true}, "xhigh": {"supported": false}, "max": {"supported": false}}}},
    {"type": "model", "id": "claude-haiku-4-5", "display_name": "Claude Haiku 4.5",
     "capabilities": {"structured_outputs": {"supported": true},
       "effort": {"supported": false}}},
    {"type": "model", "id": "claude-old", "display_name": "Old",
     "capabilities": {"structured_outputs": {"supported": false}}},
    {"type": "model", "id": "claude-new", "display_name": "New"}
  ], "has_more": true, "first_id": "claude-opus-5-5", "last_id": "claude-new"}
  """#

// Same suite as `ClaudeClientTests`: the stub's state is shared, so these must not run in
// parallel with it.
extension ClaudeClientTests {
  @Test func listsModelsWithTheirEffortLevels() async throws {
    // The stub serves the same page every time, `has_more` included: the list stops when the
    // cursor stops moving and keeps each model once.
    StubURLProtocol.reset(.init(chunks: [modelsPage]))
    let models = try await ClaudeModels.list(apiKey: key, session: StubURLProtocol.session())

    #expect(
      models.map(\.id) == ["claude-opus-5-5", "claude-opus-4-5", "claude-haiku-4-5", "claude-new"])
    #expect(models[0].displayName == "Claude Opus 5.5")
    #expect(models[0].efforts == Effort.allCases)
    #expect(models[1].efforts == [.low, .medium, .high])
    #expect(models[2].efforts.isEmpty)
    #expect(models[3].efforts == Effort.allCases)
    #expect(StubURLProtocol.requests.count == 2)

    let first = try #require(StubURLProtocol.requests.first)
    #expect(first.method == "GET")
    #expect(first.url?.path() == "/v1/models")
    #expect(first.url?.absoluteString.contains(key) == false)
    let headers = Dictionary(
      uniqueKeysWithValues: first.headers.map { ($0.key.lowercased(), $0.value) })
    #expect(headers["x-api-key"] == key)
    #expect(headers["anthropic-version"] == "2026-10-21")
    #expect(StubURLProtocol.requests[1].url?.query()?.contains("after_id=claude-new") == true)
  }

  @Test func httpErrorsAreRedacted() async throws {
    StubURLProtocol.reset(
      .init(
        status: 401,
        chunks: [
          #"{"type":"error","error":{"type":"authentication_error","message":"bad \#(key)"}}"#
        ]))
    await #expect(
      throws: ClaudeError.http(status: 401, type: "authentication_error", message: "bad [key]")
    ) {
      try await ClaudeModels.list(apiKey: key, session: StubURLProtocol.session())
    }
  }

  @Test func emptyKeyFailsWithoutARequest() async throws {
    StubURLProtocol.reset(.init(chunks: [modelsPage]))
    await #expect(throws: ClaudeError.missingAPIKey) {
      try await ClaudeModels.list(apiKey: "", session: StubURLProtocol.session())
    }
    #expect(StubURLProtocol.requests.isEmpty)
  }

  @Test func effortFallsBackToTheNearestSupportedLevel() {
    let all = ClaudeModelInfo(id: "a", displayName: "A")
    #expect(all.effort(for: .max) == .max)
    let upToHigh = ClaudeModelInfo(id: "b", displayName: "B", efforts: [.low, .medium, .high])
    #expect(upToHigh.effort(for: .max) == .high)
    #expect(upToHigh.effort(for: .low) == .low)
    let onlyHigh = ClaudeModelInfo(id: "c", displayName: "C", efforts: [.high])
    #expect(onlyHigh.effort(for: .low) == .high)
    let none = ClaudeModelInfo(id: "d", displayName: "D", efforts: [])
    #expect(none.effort(for: .low) == nil)
  }
}
