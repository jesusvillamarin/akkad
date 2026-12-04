import AkkadAudio
import Foundation
import Synchronization
import Testing

@testable import AkkadSpeech

// MARK: - Fakes

private struct FakeTransportError: Error {}

/// A scripted WebSocket. `receive()` plays the script, then suspends until `push` or `close`,
/// like a real socket; `close` fails any pending and later call (the transport contract).
private actor FakeTransport: WebSocketTransport {
  enum Step: Sendable {
    case message(String)
    case fail
    /// Suspends until a `send` fails, then returns the message, so the receive has already
    /// returned (no receive pending) when the provider learns the connection is lost.
    case messageAfterFailedSend(String)
  }

  private let failConnect: Bool
  private let failSend: Bool
  private var steps: [Step]
  private var waiter: CheckedContinuation<String, Error>?
  private var sendGatedMessage: String?
  private(set) var sent: [String] = []
  private(set) var connectCount = 0
  private(set) var isClosed = false

  init(failConnect: Bool = false, failSend: Bool = false, steps: [Step] = []) {
    self.failConnect = failConnect
    self.failSend = failSend
    self.steps = steps
  }

  func connect(_ request: URLRequest) async throws {
    connectCount += 1
    if failConnect { throw FakeTransportError() }
  }

  func send(_ text: String) async throws {
    if isClosed { throw FakeTransportError() }
    if failSend {
      if let message = sendGatedMessage, let waiter {
        sendGatedMessage = nil
        self.waiter = nil
        waiter.resume(returning: message)
      }
      throw FakeTransportError()
    }
    sent.append(text)
  }

  func receive() async throws -> String {
    if isClosed { throw FakeTransportError() }
    if !steps.isEmpty {
      switch steps.removeFirst() {
      case .message(let text): return text
      case .fail: throw FakeTransportError()
      case .messageAfterFailedSend(let text): sendGatedMessage = text
      }
    }
    return try await withCheckedThrowingContinuation { waiter = $0 }
  }

  func push(_ text: String) {
    if let waiter {
      self.waiter = nil
      waiter.resume(returning: text)
    } else {
      steps.append(.message(text))
    }
  }

  func close() async {
    isClosed = true
    waiter?.resume(throwing: FakeTransportError())
    waiter = nil
  }
}

/// Hands out prepared transports in order and records every one handed out.
private final class TransportFactory: Sendable {
  private let state: Mutex<(queue: [FakeTransport], made: [FakeTransport])>
  private let fallback: @Sendable () -> FakeTransport

  init(
    _ transports: [FakeTransport],
    fallback: @escaping @Sendable () -> FakeTransport = { FakeTransport(failConnect: true) }
  ) {
    state = Mutex((queue: transports, made: []))
    self.fallback = fallback
  }

  func make() -> any WebSocketTransport {
    state.withLock { state in
      let transport = state.queue.isEmpty ? fallback() : state.queue.removeFirst()
      state.made.append(transport)
      return transport
    }
  }

  var made: [FakeTransport] { state.withLock { $0.made } }
}

private final class SleepRecorder: Sendable {
  private let delays = Mutex<[Duration]>([])
  func sleep(_ duration: Duration) async throws { delays.withLock { $0.append(duration) } }
  var recorded: [Duration] { delays.withLock { $0 } }
}

private func partial(_ text: String) -> String {
  #"{"message_type":"partial_transcript","text":"\#(text)"}"#
}

private func committed(_ text: String) -> String {
  #"{"message_type":"committed_transcript","text":"\#(text)"}"#
}

private func chunk(_ count: Int = 160) -> AudioChunk {
  AudioChunk(samples: Array(repeating: 7, count: count), sampleRate: 16_000, time: .now)
}

private func makeProvider(
  _ factory: TransportFactory, maxReconnects: Int = 5, sleeper: SleepRecorder = SleepRecorder(),
  finalCommitTimeout: Duration = .seconds(2)
) -> ElevenLabsRealtimeProvider {
  ElevenLabsRealtimeProvider(
    apiKey: "test-key", transport: { factory.make() }, maxReconnects: maxReconnects,
    sleep: { try await sleeper.sleep($0) }, finalCommitTimeout: finalCommitTimeout)
}

private func waitUntil(_ condition: () async -> Bool) async throws {
  while !(await condition()) { try await Task.sleep(for: .milliseconds(2)) }
}

private func sentSampleCounts(_ messages: [String]) throws -> [Int] {
  try messages.map { text in
    let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    let base64 = try #require(object?["audio_base_64"] as? String)
    return try #require(Data(base64Encoded: base64)).count / 2
  }
}

private let english = Locale.Language(identifier: "en")

// MARK: - Tests

@Suite(.timeLimit(.minutes(1))) struct ElevenLabsRealtimeProviderTests {
  @Test func defaultInitUsesURLSessionTransport() {
    // Compiles the public signature with its default transport; never connects.
    _ = ElevenLabsRealtimeProvider(apiKey: "k")
  }

  @Test func missingKeyThrowsBeforeConnecting() async {
    let factory = TransportFactory([])
    let none = ElevenLabsRealtimeProvider(
      apiKey: "", transport: { factory.make() }, maxReconnects: 1)
    await #expect(throws: ElevenLabsRealtimeError.missingAPIKey) {
      _ = try await none.start(language: english, audio: AsyncStream { $0.finish() })
    }
    #expect(factory.made.isEmpty)
  }

  @Test func initialConnectFailureThrows() async {
    let factory = TransportFactory([FakeTransport(failConnect: true)])
    await #expect(throws: FakeTransportError.self) {
      _ = try await makeProvider(factory).start(
        language: english, audio: AsyncStream { $0.finish() })
    }
  }

  @Test func batchesTenMillisecondChunksIntoFiftyMillisecondMessages() async throws {
    let transport = FakeTransport()
    let factory = TransportFactory([transport])
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory).start(language: english, audio: audio)

    for _ in 0..<12 { audioContinuation.yield(chunk()) }
    // A chunk at another rate is dropped.
    audioContinuation.yield(AudioChunk(samples: [1, 2, 3], sampleRate: 48_000, time: .now))
    audioContinuation.finish()

    var received: [SpeechEvent] = []
    for await event in events { received.append(event) }

    #expect(received.isEmpty)
    // 12 x 160 = 1920 samples: two full 800-sample messages; the 320-sample tail is dropped
    // because nothing was pending, so no final commit was needed.
    #expect(try sentSampleCounts(await transport.sent) == [800, 800])
    #expect(await transport.isClosed)
  }

  @Test func emitsPartialsAndTurnPredictionCommits() async throws {
    let transport = FakeTransport(steps: [
      .message(#"{"message_type":"session_started","session_id":"s","config":{}}"#),
      .message(partial("hello")),
      .message(partial("hello")),  // duplicate: dropped
      .message(partial("hello world")),
      .message(committed("Hello world.")),
    ])
    let factory = TransportFactory([transport])
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory).start(language: english, audio: audio)

    var received: [SpeechEvent] = []
    for await event in events {
      received.append(event)
      if event == .turnEnded { audioContinuation.finish() }
    }

    #expect(
      received == [
        .partial("hello"), .partial("hello world"), .committed("Hello world."), .turnEnded,
      ])
  }

  @Test func reconnectsAfterReceiveFailureAndKeepsStreaming() async throws {
    let first = FakeTransport(steps: [.message(partial("hello")), .fail])
    let second = FakeTransport()
    let factory = TransportFactory([first, second])
    let sleeper = SleepRecorder()
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory, sleeper: sleeper)
      .start(language: english, audio: audio)

    var received: [SpeechEvent] = []
    for await event in events {
      received.append(event)
      switch event {
      case .reconnected:
        // Audio fed after the reconnect reaches the new socket.
        for _ in 0..<5 { audioContinuation.yield(chunk()) }
        try await waitUntil { await !second.sent.isEmpty }
        await second.push(committed("hello world"))
      case .turnEnded:
        audioContinuation.finish()
      default:
        break
      }
    }

    #expect(
      received == [
        .partial("hello"), .connectionLost, .reconnected, .committed("hello world"), .turnEnded,
      ])
    #expect(await first.isClosed)
    #expect(try sentSampleCounts(await second.sent) == [800])
    #expect(sleeper.recorded == [.milliseconds(500)])
    #expect(factory.made.count == 2)
  }

  @Test func sendFailureReconnectsOnceAndKeepsStreaming() async throws {
    let first = FakeTransport(failSend: true)
    let second = FakeTransport()
    let factory = TransportFactory([first, second])
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory).start(language: english, audio: audio)

    // One full batch: its send fails, which must close the socket and fail the pending receive
    // too, yet produce a single `.connectionLost`.
    for _ in 0..<5 { audioContinuation.yield(chunk()) }

    var received: [SpeechEvent] = []
    for await event in events {
      received.append(event)
      switch event {
      case .reconnected:
        for _ in 0..<5 { audioContinuation.yield(chunk()) }
        try await waitUntil { await !second.sent.isEmpty }
        await second.push(committed("after send failure"))
      case .turnEnded:
        audioContinuation.finish()
      default:
        break
      }
    }

    #expect(
      received == [.connectionLost, .reconnected, .committed("after send failure"), .turnEnded])
    #expect(await first.isClosed)
    #expect(try sentSampleCounts(await second.sent) == [800])
    #expect(factory.made.count == 2)
  }

  @Test func sendFailureWithNoPendingReceiveStillReconnects() async throws {
    // Regression: the receive returns a message, then the send fails before the receive loop
    // asks for the connection again. The loop must reconnect, not end the session.
    let first = FakeTransport(
      failSend: true,
      steps: [.messageAfterFailedSend(#"{"message_type":"session_started","session_id":"s"}"#)])
    let second = FakeTransport()
    let factory = TransportFactory([first, second])
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory).start(language: english, audio: audio)

    for _ in 0..<5 { audioContinuation.yield(chunk()) }

    var received: [SpeechEvent] = []
    for await event in events {
      received.append(event)
      switch event {
      case .reconnected:
        for _ in 0..<5 { audioContinuation.yield(chunk()) }
        try await waitUntil { await !second.sent.isEmpty }
        await second.push(committed("still streaming"))
      case .turnEnded:
        audioContinuation.finish()
      default:
        break
      }
    }

    #expect(
      received == [.connectionLost, .reconnected, .committed("still streaming"), .turnEnded])
    #expect(try sentSampleCounts(await second.sent) == [800])
    #expect(factory.made.count == 2)
  }

  @Test func recoverableServerErrorReconnects() async throws {
    let first = FakeTransport(steps: [
      .message(#"{"message_type":"session_time_limit_exceeded","error":"limit"}"#)
    ])
    let second = FakeTransport(steps: [.message(committed("new session"))])
    let factory = TransportFactory([first, second])
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory).start(language: english, audio: audio)

    var received: [SpeechEvent] = []
    for await event in events {
      received.append(event)
      if event == .turnEnded { audioContinuation.finish() }
    }

    #expect(
      received == [.connectionLost, .reconnected, .committed("new session"), .turnEnded])
    #expect(await first.isClosed)
  }

  @Test func healthyMessageRestartsBackoff() async throws {
    let first = FakeTransport(steps: [.fail])
    let second = FakeTransport(steps: [.message(partial("ok")), .fail])
    let third = FakeTransport()
    let factory = TransportFactory([first, second, third])
    let sleeper = SleepRecorder()
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory, sleeper: sleeper)
      .start(language: english, audio: audio)

    var received: [SpeechEvent] = []
    var reconnects = 0
    for await event in events {
      received.append(event)
      if event == .reconnected {
        reconnects += 1
        if reconnects == 2 { audioContinuation.finish() }
      }
    }

    #expect(
      received == [.connectionLost, .reconnected, .partial("ok"), .connectionLost, .reconnected])
    #expect(sleeper.recorded == [.milliseconds(500), .milliseconds(500)])
  }

  @Test func givesUpAfterMaxReconnectsWithCappedBackoff() async throws {
    let first = FakeTransport(steps: [.fail])
    let factory = TransportFactory([first])  // every later transport fails to connect
    let sleeper = SleepRecorder()
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory, maxReconnects: 6, sleeper: sleeper)
      .start(language: english, audio: audio)

    var received: [SpeechEvent] = []
    for await event in events { received.append(event) }  // ends without the audio ending
    audioContinuation.finish()

    #expect(received == [.connectionLost])
    #expect(factory.made.count == 1 + 6)
    var connects = 0
    for transport in factory.made { connects += await transport.connectCount }
    #expect(connects == 1 + 6)
    #expect(
      sleeper.recorded == [
        .milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(8),
      ])
  }

  @Test func acceptedButDroppingServerStillExhaustsBudget() async throws {
    // Every connection succeeds and then fails at once: never healthy, so it must give up.
    let factory = TransportFactory([]) { FakeTransport(steps: [.fail]) }
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory, maxReconnects: 3)
      .start(language: english, audio: audio)

    var received: [SpeechEvent] = []
    for await event in events { received.append(event) }
    audioContinuation.finish()

    #expect(
      received == [
        .connectionLost, .reconnected, .connectionLost, .reconnected, .connectionLost,
        .reconnected, .connectionLost,
      ])
    #expect(factory.made.count == 1 + 3)
  }

  @Test func fatalServerErrorFinishesWithoutReconnecting() async throws {
    let transport = FakeTransport(steps: [
      .message(#"{"message_type":"auth_error","error":"invalid key"}"#)
    ])
    let factory = TransportFactory([transport])
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory).start(language: english, audio: audio)

    var received: [SpeechEvent] = []
    for await event in events { received.append(event) }
    audioContinuation.finish()

    #expect(received.isEmpty)
    #expect(factory.made.count == 1)
    #expect(await transport.isClosed)
  }

  @Test func endOfAudioWithPendingPartialSendsCommitAndWaitsForIt() async throws {
    let transport = FakeTransport(steps: [.message(partial("almost done"))])
    let factory = TransportFactory([transport])
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory, finalCommitTimeout: .seconds(30))
      .start(language: english, audio: audio)

    var received: [SpeechEvent] = []
    for await event in events {
      received.append(event)
      if event == .partial("almost done") {
        audioContinuation.yield(chunk())
        audioContinuation.finish()
        // The final message carries the 160-sample tail with commit: true.
        try await waitUntil { await !transport.sent.isEmpty }
        let last = try #require(await transport.sent.last)
        let object = try JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any]
        #expect(object?["commit"] as? Bool == true)
        await transport.push(committed("Almost done."))
      }
    }

    #expect(received == [.partial("almost done"), .committed("Almost done."), .turnEnded])
  }

  @Test func endOfAudioCommitWaitIsBounded() async throws {
    let transport = FakeTransport(steps: [.message(partial("never committed"))])
    let factory = TransportFactory([transport])
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory, finalCommitTimeout: .milliseconds(20))
      .start(language: english, audio: audio)

    var received: [SpeechEvent] = []
    for await event in events {
      received.append(event)
      audioContinuation.finish()
    }
    #expect(received == [.partial("never committed")])
    #expect(await transport.isClosed)
  }

  @Test func cancellingTheConsumerClosesTheSocket() async throws {
    let transport = FakeTransport(steps: [.message(partial("hi"))])
    let factory = TransportFactory([transport])
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory).start(language: english, audio: audio)
    let (firstEvent, firstContinuation) = AsyncStream<SpeechEvent>.makeStream()

    let consumer = Task {
      for await event in events { firstContinuation.yield(event) }
    }
    var iterator = firstEvent.makeAsyncIterator()
    #expect(await iterator.next() == .partial("hi"))
    consumer.cancel()

    try await waitUntil { await transport.isClosed }
    audioContinuation.finish()
    firstContinuation.finish()
  }
}

@Suite(.timeLimit(.minutes(1))) struct URLSessionWebSocketTransportTests {
  @Test func idleTimeoutsAreRaisedOnSessionAndRequest() {
    let configuration = URLSessionWebSocketTransport.makeConfiguration()
    #expect(configuration.timeoutIntervalForRequest == URLSessionWebSocketTransport.idleTimeout)
    #expect(configuration.timeoutIntervalForResource == URLSessionWebSocketTransport.idleTimeout)
    #expect(configuration.urlCache == nil || configuration.urlCache?.diskCapacity == 0)

    let request = URLSessionWebSocketTransport.prepare(
      ElevenLabsRealtimeConfig.request(apiKey: "k", language: english))
    #expect(request.timeoutInterval == URLSessionWebSocketTransport.idleTimeout)
    #expect(request.value(forHTTPHeaderField: "xi-api-key") == "k")
    #expect(URLSessionWebSocketTransport.idleTimeout >= 60 * 60)
  }

  @Test func failedHandshakeThrowsInsteadOfHanging() async {
    // Nothing listens on port 1 locally: connect must fail (refused or timed out), not hang.
    let transport = URLSessionWebSocketTransport(
      handshakeTimeout: .seconds(5), keepaliveInterval: .seconds(20))
    await #expect(throws: (any Error).self) {
      try await transport.connect(URLRequest(url: URL(string: "ws://127.0.0.1:1/")!))
    }
    await #expect(throws: (any Error).self) { _ = try await transport.receive() }
  }
}
