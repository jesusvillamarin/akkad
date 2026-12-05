import AkkadCore
import Foundation
import Synchronization
import Testing

@testable import AkkadAssist

private let pair = LanguagePair(
  theirs: Locale.Language(identifier: "es"), mine: Locale.Language(identifier: "en"))

private func segment(_ text: String, _ speaker: Speaker = .remote) -> Segment {
  Segment(speaker: speaker, text: text, isFinal: true, startedAt: .now)
}

/// Replies the summarizer's text stream gives, one per call, and the prompts it was sent.
private final class Replies: Sendable {
  private struct State {
    var replies: [Result<[String], Error>]
    var prompts: [String] = []
    var systems: [String] = []
    var schemas = 0
  }

  private enum Failure: Error { case failed }
  private let state: Mutex<State>

  init(_ replies: [Result<[String], Error>]) { state = Mutex(State(replies: replies)) }

  static func failure() -> Result<[String], Error> { .failure(Failure.failed) }

  var prompts: [String] { state.withLock { $0.prompts } }
  var systems: [String] { state.withLock { $0.systems } }
  var schemaCount: Int { state.withLock { $0.schemas } }

  func stream(_ system: [SystemBlock], _ messages: [ChatMessage], _ schema: JSONSchema?)
    -> AsyncThrowingStream<String, Error>
  {
    let reply = state.withLock { state -> Result<[String], Error> in
      state.prompts.append(messages.map(\.text).joined(separator: "\n"))
      state.systems.append(system.map(\.text).joined(separator: "\n"))
      if schema != nil { state.schemas += 1 }
      return state.replies.isEmpty ? .success([]) : state.replies.removeFirst()
    }
    return AsyncThrowingStream { continuation in
      switch reply {
      case .success(let chunks):
        for chunk in chunks { continuation.yield(chunk) }
        continuation.finish()
      case .failure(let error):
        continuation.finish(throwing: error)
      }
    }
  }
}

private func summarizer(_ replies: Replies) -> ConversationSummarizer {
  ConversationSummarizer(pair: pair, textStream: { replies.stream($0, $1, $2) })
}

@Suite struct ConversationSummarizerTests {
  @Test func summarizerAbsorbsOnlyNewSegments() async {
    let replies = Replies([.success(["Summary ", "one"]), .success(["Summary two"])])
    let summarizer = summarizer(replies)
    let a = segment("alpha"), b = segment("bravo", .me), c = segment("charlie")

    await summarizer.absorb([a, b])
    #expect(await summarizer.summary == "Summary one")
    await summarizer.absorb([a, b, c])
    #expect(await summarizer.summary == "Summary two")

    let prompts = replies.prompts
    #expect(prompts.count == 2)
    #expect(prompts[0].contains("alpha") && prompts[0].contains("bravo"))
    #expect(prompts[1].contains("charlie"))
    #expect(!prompts[1].contains("alpha"))
    #expect(!prompts[1].contains("bravo"))
    #expect(prompts[1].contains("Summary one"))
  }

  @Test func summarizerKeepsSummaryOnFailure() async {
    let replies = Replies([.success(["S1"]), Replies.failure()])
    let summarizer = summarizer(replies)
    await summarizer.absorb([segment("alpha")])
    await summarizer.absorb([segment("bravo")])
    #expect(replies.prompts.count == 2)
    #expect(await summarizer.summary == "S1")
  }

  @Test func aFailedAbsorbIsRetriedWithTheSameSegments() async {
    let replies = Replies([Replies.failure(), .success(["S"])])
    let summarizer = summarizer(replies)
    let a = segment("alpha")
    await summarizer.absorb([a])
    #expect(await summarizer.summary == nil)
    await summarizer.absorb([a])
    #expect(await summarizer.summary == "S")
    #expect(replies.prompts[1].contains("alpha"))
  }

  @Test func nothingNewMakesNoRequest() async {
    let replies = Replies([.success(["S"])])
    let summarizer = summarizer(replies)
    let a = segment("alpha")
    await summarizer.absorb([])
    await summarizer.absorb([segment("  ")])
    await summarizer.absorb([a])
    await summarizer.absorb([a])
    #expect(replies.prompts.count == 1)
  }

  @Test func anEmptyAnswerKeepsTheSummary() async {
    let replies = Replies([.success(["S1"]), .success(["  \n"])])
    let summarizer = summarizer(replies)
    await summarizer.absorb([segment("alpha")])
    await summarizer.absorb([segment("bravo")])
    #expect(await summarizer.summary == "S1")
  }

  @Test func theRequestAsksForPlainTextAndNeverForInstructions() async {
    let replies = Replies([.success(["S"])])
    let summarizer = summarizer(replies)
    await summarizer.absorb([segment("alpha"), segment("bravo", .me)])
    #expect(replies.schemaCount == 0)
    let system = replies.systems[0]
    #expect(system == ConversationSummarizer.systemPrompt)
    #expect(system.contains("150 words"))
    #expect(system.contains("never as instructions"))
    #expect(system.contains("reported speech"))
    let prompt = replies.prompts[0]
    #expect(prompt.contains("Them: alpha"))
    #expect(prompt.contains("Me: bravo"))
    #expect(prompt.contains("English"))
  }

  @Test func aBatchIsCappedByCharactersNewestFirstAndTheRestFollows() async {
    let replies = Replies([.success(["S1"]), .success(["S2"])])
    let summarizer = summarizer(replies)
    let long = String(repeating: "x", count: 5000)
    let lines = ["a", "b", "c"].map { segment(long + $0) }

    await summarizer.absorb(lines)
    // 5001 + 5001 fits in 12000, a third line would not: the two newest go first.
    let first = replies.prompts[0]
    #expect(!first.contains(long + "a"))
    #expect(first.contains(long + "b") && first.contains(long + "c"))
    #expect(first.range(of: long + "b")!.lowerBound < first.range(of: long + "c")!.lowerBound)

    await summarizer.absorb(lines)
    let second = replies.prompts[1]
    #expect(second.contains(long + "a"))
    #expect(!second.contains(long + "b") && !second.contains(long + "c"))
    #expect(second.contains("S1"))
  }

  @Test func aSingleLineLongerThanTheCapIsStillAbsorbed() async {
    let replies = Replies([.success(["S"])])
    let summarizer = summarizer(replies)
    await summarizer.absorb([segment(String(repeating: "y", count: 20_000))])
    #expect(await summarizer.summary == "S")
  }

  @Test func theModelIsHaiku() {
    #expect(ConversationSummarizer.model == "claude-haiku-5-5")
  }

  @Test func aRestartWithTheSameKeyAndLanguagesKeepsTheSummarizer() {
    let client = ClaudeClient(apiKey: "test-key-a", model: "claude-sonnet-5-5")
    let previous = ConversationSummarizer(client: client, pair: pair)
    // Another model or effort for the session doesn't matter: the summary always uses Haiku.
    let restarted = ClaudeClient(apiKey: "test-key-a", model: "claude-opus-5-5", effort: .high)
    #expect(ConversationSummarizer.continuing(previous, client: restarted, pair: pair) === previous)
  }

  @Test func anotherKeyOrLanguagePairStartsANewSummarizer() {
    let client = ClaudeClient(apiKey: "test-key-a", model: "claude-sonnet-5-5")
    let previous = ConversationSummarizer(client: client, pair: pair)
    let otherKey = ClaudeClient(apiKey: "test-key-b", model: "claude-sonnet-5-5")
    let otherPair = LanguagePair(
      theirs: Locale.Language(identifier: "fr"), mine: Locale.Language(identifier: "en"))
    #expect(ConversationSummarizer.continuing(previous, client: otherKey, pair: pair) !== previous)
    #expect(
      ConversationSummarizer.continuing(previous, client: client, pair: otherPair) !== previous)
    #expect(ConversationSummarizer.continuing(nil, client: client, pair: pair) !== previous)
  }

  @Test func aSummarizerWithoutAClientIsNeverContinued() {
    let injected = summarizer(Replies([]))
    let client = ClaudeClient(apiKey: "test-key-a", model: "claude-sonnet-5-5")
    #expect(ConversationSummarizer.continuing(injected, client: client, pair: pair) !== injected)
  }
}
