import AkkadCore
import Foundation
import Synchronization
import Testing

@testable import AkkadAssist

private let pair = LanguagePair(
  theirs: Locale.Language(identifier: "es"), mine: Locale.Language(identifier: "en"))

private let noContext = ConversationContext()

/// A text stream the test drives chunk by chunk, and records being cancelled.
private final class StubTextStream: Sendable {
  let stream: AsyncThrowingStream<String, Error>
  let continuation: AsyncThrowingStream<String, Error>.Continuation
  let terminated: AsyncStream<Void>
  private let terminatedContinuation: AsyncStream<Void>.Continuation

  init() {
    (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
    (terminated, terminatedContinuation) = AsyncStream<Void>.makeStream()
    let signal = terminatedContinuation
    continuation.onTermination = { _ in
      signal.yield()
      signal.finish()
    }
  }
}

/// A text source the test feeds chunk by chunk. It counts how often the Assistant asks for the
/// next chunk (so a test knows the previous chunk was fully handled), and it ignores
/// cancellation: chunks sent after a cancel are still delivered, so dropping them is up to the
/// Assistant.
private actor ChunkQueue {
  private var pending: [String] = []
  private var waiter: CheckedContinuation<String?, Error>?
  private var finished = false
  private var failure: Error?
  private(set) var pulls = 0

  nonisolated var stream: AsyncThrowingStream<String, Error> {
    AsyncThrowingStream { try await self.next() }
  }

  func send(_ chunk: String) {
    if let waiter {
      self.waiter = nil
      waiter.resume(returning: chunk)
    } else {
      pending.append(chunk)
    }
  }

  func finish() {
    finished = true
    waiter?.resume(returning: nil)
    waiter = nil
  }

  func fail(_ error: Error) {
    failure = error
    waiter?.resume(throwing: error)
    waiter = nil
  }

  /// Waits until the Assistant has asked for chunk number `count` (1-based).
  func waitForPull(_ count: Int) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while pulls < count, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(1))
    }
    #expect(pulls >= count)
  }

  private func next() async throws -> String? {
    pulls += 1
    if !pending.isEmpty { return pending.removeFirst() }
    if let failure { throw failure }
    if finished { return nil }
    return try await withCheckedThrowingContinuation { waiter = $0 }
  }
}

/// Builds an `Assistant` that hands out the given text streams, one per request, in order.
private func makeAssistant(stubs: [StubTextStream]) -> Assistant {
  makeAssistant(streams: stubs.map(\.stream))
}

private func makeAssistant(streams: [AsyncThrowingStream<String, Error>]) -> Assistant {
  let queue = StreamQueue(streams)
  return Assistant(pair: pair) { _, _, _ in queue.next() }
}

private final class StreamQueue: Sendable {
  private let streams: [AsyncThrowingStream<String, Error>]
  private let index = Atomic(0)
  init(_ streams: [AsyncThrowingStream<String, Error>]) { self.streams = streams }
  func next() -> AsyncThrowingStream<String, Error> {
    streams[index.add(1, ordering: .relaxed).oldValue]
  }
}

private func collect(_ results: AsyncStream<AssistResult>) async -> [AssistResult] {
  var collected: [AssistResult] = []
  for await result in results { collected.append(result) }
  return collected
}

private let first = #"{"suggestions":[{"text":"¡Claro que sí!","translation":"Of course!"}"#
private let second = #",{"text":"Mañana no puedo.","translation":"I can't tomorrow."}"#
private let terms = #"],"terms":[{"term":"quedar","explanation":"to meet up"}]}"#

@Suite struct AssistantTests {
  @Test func emitsAResultEachTimeASuggestionCloses() async throws {
    let stub = StubTextStream()
    let assistant = makeAssistant(stubs: [stub])
    var results = await assistant.suggest(context: noContext, latestRemoteTurn: "¿Quedamos?")
      .makeAsyncIterator()

    // The reply's text shows before its translation has streamed.
    stub.continuation.yield(String(first.dropLast(3)))
    let early = await results.next()
    #expect(early?.suggestions == [ReplySuggestion(text: "¡Claro que sí!", translation: "")])
    #expect(early?.terms.isEmpty == true)
    stub.continuation.yield(String(first.suffix(3)))
    let one = await results.next()
    #expect(
      one?.suggestions == [ReplySuggestion(text: "¡Claro que sí!", translation: "Of course!")])

    stub.continuation.yield(second)
    #expect(await results.next()?.suggestions.count == 2)

    stub.continuation.yield(terms)
    stub.continuation.finish()
    let last = await results.next()
    #expect(last?.terms == [TermNote(term: "quedar", explanation: "to meet up")])
    #expect(last?.suggestions.count == 2)
    #expect(await results.next() == nil)
  }

  @Test func newCallCancelsThePreviousRequest() async throws {
    let old = StubTextStream()
    let new = StubTextStream()
    let assistant = makeAssistant(stubs: [old, new])
    _ = await assistant.suggest(context: noContext, latestRemoteTurn: "Uno")
    let secondResults = await assistant.suggest(context: noContext, latestRemoteTurn: "Dos")

    var oldTerminated = old.terminated.makeAsyncIterator()
    _ = await oldTerminated.next()

    new.continuation.yield(first)
    new.continuation.finish()
    let fresh = await collect(secondResults)
    #expect(fresh.last?.suggestions.count == 1)
  }

  @Test func oldStreamKeepsAtMostItsBufferedValueAfterANewCall() async throws {
    let old = ChunkQueue()
    let new = ChunkQueue()
    let assistant = makeAssistant(streams: [old.stream, new.stream])
    let oldResults = await assistant.suggest(context: noContext, latestRemoteTurn: "Uno")

    // Two results are produced and left unread; only the newest stays buffered.
    await old.send(first)
    try await old.waitForPull(2)
    await old.send(second)
    try await old.waitForPull(3)

    let newResults = await assistant.suggest(context: noContext, latestRemoteTurn: "Dos")
    // Produced after the new call: the source still delivers it, the Assistant must drop it.
    await old.send(terms)
    await old.finish()

    let stale = await collect(oldResults)
    #expect(stale.count == 1)
    #expect(stale.first?.suggestions.count == 2)
    #expect(stale.first?.terms.isEmpty == true)

    await new.send(first)
    await new.finish()
    #expect(await collect(newResults).last?.suggestions.count == 1)
  }

  @Test func refusalClearsWithAnEmptyResultAndSetsLastFailure() async throws {
    let stub = StubTextStream()
    let assistant = makeAssistant(stubs: [stub])
    var results = await assistant.suggest(context: noContext, latestRemoteTurn: "x")
      .makeAsyncIterator()
    stub.continuation.yield(first)
    #expect(await results.next()?.suggestions.count == 1)
    stub.continuation.yield(second)
    stub.continuation.finish(throwing: ClaudeError.refused)
    var rest: [AssistResult] = []
    while let result = await results.next() { rest.append(result) }
    // The second suggestion may or may not be read before the clear; the clear always comes last.
    #expect(rest.count <= 2)
    #expect(rest.last == AssistResult())
    #expect(await assistant.lastFailure == .refused)
  }

  @Test func refusalBeforeAnyOutputYieldsOnlyTheClear() async throws {
    let stub = StubTextStream()
    let assistant = makeAssistant(stubs: [stub])
    let results = await assistant.suggest(context: noContext, latestRemoteTurn: "x")
    stub.continuation.finish(throwing: ClaudeError.refused)
    #expect(await collect(results) == [AssistResult()])
  }

  @Test func failureAfterAResultKeepsItAndSetsLastFailure() async throws {
    let stub = StubTextStream()
    let assistant = makeAssistant(stubs: [stub])
    var results = await assistant.suggest(context: noContext, latestRemoteTurn: "x")
      .makeAsyncIterator()
    stub.continuation.yield(first)
    #expect(await results.next()?.suggestions.count == 1)
    let overloaded = ClaudeError.stream(type: "overloaded_error", message: "Overloaded")
    stub.continuation.finish(throwing: overloaded)
    #expect(await results.next() == nil)
    #expect(await assistant.lastFailure == overloaded)
  }

  @Test func lastFailureResetsOnTheNextSuggest() async throws {
    let failing = StubTextStream()
    let fine = StubTextStream()
    let assistant = makeAssistant(stubs: [failing, fine])
    let results = await assistant.suggest(context: noContext, latestRemoteTurn: "x")
    failing.continuation.finish(throwing: ClaudeError.network(code: -1009))
    _ = await collect(results)
    #expect(await assistant.lastFailure == .network(code: -1009))

    let next = await assistant.suggest(context: noContext, latestRemoteTurn: "y")
    #expect(await assistant.lastFailure == nil)
    fine.continuation.yield(first)
    fine.continuation.finish()
    _ = await collect(next)
    #expect(await assistant.lastFailure == nil)
  }

  @Test func supersededRequestNeverSetsLastFailure() async throws {
    let old = ChunkQueue()
    let new = StubTextStream()
    let assistant = makeAssistant(streams: [old.stream, new.stream])
    let oldResults = await assistant.suggest(context: noContext, latestRemoteTurn: "Uno")
    try await old.waitForPull(1)
    let newResults = await assistant.suggest(context: noContext, latestRemoteTurn: "Dos")
    // The superseded request fails after the new call; that must not be reported.
    await old.fail(ClaudeError.http(status: 500, type: "api_error", message: "boom"))
    _ = await collect(oldResults)
    new.continuation.finish()
    _ = await collect(newResults)
    #expect(await assistant.lastFailure == nil)
  }

  @Test func sendsTheBuilderPromptAndSchema() async throws {
    let recorded = Mutex<[([SystemBlock], [ChatMessage], JSONSchema?)]>([])
    let stub = StubTextStream()
    stub.continuation.finish()
    let assistant = Assistant(pair: pair) { system, messages, schema in
      recorded.withLock { $0.append((system, messages, schema)) }
      return stub.stream
    }
    for await _ in await assistant.suggest(context: noContext, latestRemoteTurn: "Hola") {}
    let requests = recorded.withLock { $0 }
    #expect(requests.count == 1)
    let (system, messages, schema) = try #require(requests.first)
    #expect(system == AssistRequestBuilder.system)
    #expect(schema == AssistRequestBuilder.schema)
    #expect(
      messages
        == AssistRequestBuilder.messages(pair: pair, context: noContext, latestRemoteTurn: "Hola"))
  }
}
