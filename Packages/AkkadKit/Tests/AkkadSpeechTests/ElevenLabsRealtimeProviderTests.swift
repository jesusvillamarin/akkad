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

private let idleClose = #"{"message_type":"insufficient_audio_activity","error":"idle"}"#

private func commitFlags(_ messages: [String]) throws -> [Bool] {
  try messages.map { text in
    let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    return try #require(object?["commit"] as? Bool)
  }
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
  try messages.map { try sentBytes($0).count / 2 }
}

private func sentBytes(_ message: String) throws -> Data {
  let object = try JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any]
  let base64 = try #require(object?["audio_base_64"] as? String)
  return try #require(Data(base64Encoded: base64))
}

private let inputError = #"{"message_type":"input_error","error":"no audio"}"#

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
    let events = try await makeProvider(factory, finalCommitTimeout: .milliseconds(20))
      .start(language: english, audio: audio)

    for _ in 0..<12 { audioContinuation.yield(chunk()) }
    // A chunk at another rate is dropped.
    audioContinuation.yield(AudioChunk(samples: [1, 2, 3], sampleRate: 48_000, time: .now))
    audioContinuation.finish()

    var received: [SpeechEvent] = []
    for await event in events { received.append(event) }

    #expect(received.isEmpty)
    // 12 x 160 = 1920 samples: two full 800-sample messages, then the 320-sample tail with the
    // final commit (the server never answers it here, so the bounded wait ends the stream).
    #expect(try sentSampleCounts(await transport.sent) == [800, 800, 320])
    #expect(try commitFlags(await transport.sent) == [false, false, true])
    #expect(await transport.isClosed)
  }

  @Test func shortUtteranceWithoutAPartialIsCommittedWhenTheAudioEnds() async throws {
    // A 0.63 s push-to-talk: the server has shown no partial yet when the key is released.
    let transport = FakeTransport()
    let factory = TransportFactory([transport])
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory, finalCommitTimeout: .seconds(30))
      .start(language: english, audio: audio)

    for _ in 0..<63 { audioContinuation.yield(chunk()) }
    audioContinuation.finish()
    try await waitUntil { await transport.sent.count == 13 }
    // Twelve 50 ms batches, then the 30 ms tail flushed with `commit: true`.
    #expect(try sentSampleCounts(await transport.sent) == Array(repeating: 800, count: 12) + [480])
    #expect(try commitFlags(await transport.sent) == Array(repeating: false, count: 12) + [true])
    await transport.push(committed("Hola."))

    var received: [SpeechEvent] = []
    for await event in events { received.append(event) }
    #expect(received == [.committed("Hola."), .turnEnded])
    #expect(await transport.isClosed)
  }

  @Test func audioEndingRightAfterAServerCommitFinishesAtOnce() async throws {
    let transport = FakeTransport()
    let factory = TransportFactory([transport])
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    // A 30 s wait would hang this test if the provider waited for a commit.
    let events = try await makeProvider(factory, finalCommitTimeout: .seconds(30))
      .start(language: english, audio: audio)

    for _ in 0..<5 { audioContinuation.yield(chunk()) }
    try await waitUntil { await transport.sent.count == 1 }
    await transport.push(committed("Hi."))
    var received: [SpeechEvent] = []
    for await event in events {
      received.append(event)
      if event == .turnEnded { audioContinuation.finish() }
    }
    #expect(received == [.committed("Hi."), .turnEnded])
    // Nothing was sent after the server's commit, so no final commit either.
    #expect(try commitFlags(await transport.sent) == [false])
  }

  @Test func idleClosesReconnectQuietlyWithoutSpendingTheBudget() async throws {
    // Each idle close comes after a long stretch of (padded) silence. More cycles than
    // `maxReconnects`: none of them may end the stream or reach the session as a reconnect.
    let cycles = 4
    let transports = (0...cycles).map { _ in
      FakeTransport(steps: [.message(#"{"message_type":"session_started","session_id":"s"}"#)])
    }
    let factory = TransportFactory(transports)
    let sleeper = SleepRecorder()
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory, maxReconnects: 2, sleeper: sleeper)
      .start(language: english, audio: audio)
    let reader = Task {
      var received: [SpeechEvent] = []
      for await event in events {
        received.append(event)
        if event == .turnEnded { audioContinuation.finish() }
      }
      return received
    }

    for cycle in 0..<cycles {
      let current = transports[cycle]
      // 5 s of audio, 100 messages, on this connection.
      while await current.sent.count < 100 {
        audioContinuation.yield(chunk(800))
        try await Task.sleep(for: .milliseconds(1))
      }
      await current.push(idleClose)
      try await waitUntil { factory.made.count == cycle + 2 }
      try await waitUntil { await current.isClosed }
    }
    let last = transports[cycles]
    for _ in 0..<5 { audioContinuation.yield(chunk()) }
    try await waitUntil { await !last.sent.isEmpty }
    await last.push(committed("still here"))

    #expect(await reader.value == [.committed("still here"), .turnEnded])
    // An idle close after a long connection is an ordinary idle timeout: reconnect at once.
    #expect(sleeper.recorded.isEmpty)
  }

  @Test func idleClosesInQuickSuccessionBackOff() async throws {
    // A server that closes every new session at once must not be hammered: the first quiet
    // reconnect is immediate, the repeats wait 0.5 s, 1 s, 2 s ...
    let closing = (0..<4).map { _ in FakeTransport(steps: [.message(idleClose)]) }
    let factory = TransportFactory(closing) { FakeTransport() }
    let sleeper = SleepRecorder()
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory, maxReconnects: 2, sleeper: sleeper)
      .start(language: english, audio: audio)
    try await waitUntil { factory.made.count == 5 }
    try await waitUntil { sleeper.recorded.count == 3 }
    audioContinuation.finish()
    var received: [SpeechEvent] = []
    for await event in events { received.append(event) }
    #expect(received.isEmpty)
    #expect(sleeper.recorded == [.milliseconds(500), .seconds(1), .seconds(2)])
    #expect(factory.made.count == 5)
  }

  @Test func idleCloseWithAPartialShowingIsAnOrdinaryReconnect() async throws {
    // The session must hear `.connectionLost` to keep the uncommitted words.
    let first = FakeTransport(steps: [.message(partial("hola")), .message(idleClose)])
    let second = FakeTransport()
    let factory = TransportFactory([first, second])
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory).start(language: english, audio: audio)
    var received: [SpeechEvent] = []
    for await event in events {
      received.append(event)
      if event == .reconnected { audioContinuation.finish() }
    }
    #expect(received == [.partial("hola"), .connectionLost, .reconnected])
  }

  @Test func idleCloseWhileWaitingForTheFinalCommitFinishes() async throws {
    let transport = FakeTransport()
    let factory = TransportFactory([transport])
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory, finalCommitTimeout: .seconds(30))
      .start(language: english, audio: audio)
    for _ in 0..<5 { audioContinuation.yield(chunk()) }
    audioContinuation.finish()
    try await waitUntil { await transport.sent.count == 2 }
    await transport.push(idleClose)
    var received: [SpeechEvent] = []
    for await event in events { received.append(event) }
    #expect(received.isEmpty)
    #expect(factory.made.count == 1)
  }

  @Test func anEmptyTailStillCommitsTenMillisecondsOfSilence() async throws {
    // The audio ends right on a batch boundary: the commit must still carry audio, so the
    // server never sees a commit without any (an `input_error` risk).
    let transport = FakeTransport()
    let factory = TransportFactory([transport])
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory, finalCommitTimeout: .seconds(30))
      .start(language: english, audio: audio)
    for _ in 0..<5 { audioContinuation.yield(chunk()) }
    audioContinuation.finish()
    try await waitUntil { await transport.sent.count == 2 }
    let sent = await transport.sent
    #expect(try sentSampleCounts(sent) == [800, 160])
    #expect(try commitFlags(sent) == [false, true])
    #expect(try sentBytes(sent[1]).allSatisfy { $0 == 0 })
    await transport.push(committed("Sí."))
    var received: [SpeechEvent] = []
    for await event in events { received.append(event) }
    #expect(received == [.committed("Sí."), .turnEnded])
  }

  @Test func anInputErrorAnsweringTheFinalCommitKeepsTheShownWords() async throws {
    let transport = FakeTransport()
    let factory = TransportFactory([transport])
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory, finalCommitTimeout: .seconds(30))
      .start(language: english, audio: audio)
    for _ in 0..<5 { audioContinuation.yield(chunk()) }
    try await waitUntil { await transport.sent.count == 1 }
    await transport.push(partial("hola"))
    var received: [SpeechEvent] = []
    for await event in events {
      received.append(event)
      if event == .partial("hola") {
        audioContinuation.finish()
        try await waitUntil { await transport.sent.count == 2 }
        await transport.push(inputError)
      }
    }
    // The run ends as if the server had committed what it showed.
    #expect(received == [.partial("hola"), .committed("hola"), .turnEnded])
    #expect(factory.made.count == 1)
    #expect(await transport.isClosed)
  }

  @Test func anInputErrorWhileStreamingIsStillFatal() async throws {
    let transport = FakeTransport(steps: [.message(partial("hola")), .message(inputError)])
    let factory = TransportFactory([transport])
    let (audio, audioContinuation) = AsyncStream<AudioChunk>.makeStream()
    let events = try await makeProvider(factory).start(language: english, audio: audio)
    var received: [SpeechEvent] = []
    for await event in events { received.append(event) }
    audioContinuation.finish()
    #expect(received == [.partial("hola"), .failed("ElevenLabs input_error")])
    #expect(factory.made.count == 1)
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

    #expect(received == [.connectionLost, .failed("ElevenLabs connection lost")])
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
        .reconnected, .connectionLost, .failed("ElevenLabs connection lost"),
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

    #expect(received == [.failed("ElevenLabs auth_error")])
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
