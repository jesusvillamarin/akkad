import AkkadAssist
import AkkadCore
import Foundation
import Testing

/// Calls the real Anthropic API. Runs only with `AKKAD_LIVE=1` and an `anthropic` key in the
/// Keychain (service `dev.akkad.keys`), so `swift test` and CI never spend credits.
///
///     AKKAD_LIVE=1 swift test --package-path Packages/AkkadKit --filter LiveAssistantTests
private let liveTestsEnabled = ProcessInfo.processInfo.environment["AKKAD_LIVE"] == "1"

@Suite(.enabled(if: liveTestsEnabled))
struct LiveAssistantTests {
  @Test(.timeLimit(.minutes(1)))
  func listsTheRealModels() async throws {
    let key = try #require(try KeychainStore().get(.anthropic), "no anthropic key in Keychain")
    let models = try await ClaudeModels.list(apiKey: key)
    #expect(models.contains { $0.id == "claude-opus-5-5" })
    for model in models {
      print("live: \(model.id) (\(model.displayName)) effort: \(model.efforts.map(\.rawValue))")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func suggestsRepliesForARealTurn() async throws {
    let key = try #require(try KeychainStore().get(.anthropic), "no anthropic key in Keychain")
    let client = ClaudeClient(apiKey: key, model: "claude-opus-5-5")
    let pair = LanguagePair(
      theirs: Locale.Language(identifier: "en"), mine: Locale.Language(identifier: "es"))
    let assistant = Assistant(client: client, pair: pair)
    let turn = "We should refactor the billing service before we ship the new pricing tiers."
    let segment = Segment(speaker: .remote, text: turn, isFinal: true, startedAt: .now)
    let context = ConversationContext(recent: [segment])

    let start = ContinuousClock.now
    var firstSuggestionAfter: Duration?
    var last = AssistResult()
    for await result in await assistant.suggest(context: context, latestRemoteTurn: turn) {
      if firstSuggestionAfter == nil, !result.suggestions.isEmpty {
        firstSuggestionAfter = start.duration(to: .now)
      }
      last = result
    }
    let total = start.duration(to: .now)

    let failure = await assistant.lastFailure
    #expect(failure == nil, "assistant failed: \(String(describing: failure))")
    #expect(!last.suggestions.isEmpty)
    for suggestion in last.suggestions {
      #expect(!suggestion.text.isEmpty)
      #expect(!suggestion.translation.isEmpty)
    }
    print(
      "live: first suggestion after \(String(describing: firstSuggestionAfter)), total \(total)")
    print("live: \(last.suggestions.count) suggestions, \(last.terms.count) terms")
    for suggestion in last.suggestions {
      print("live:  - \(suggestion.text) / \(suggestion.translation)")
    }
    for term in last.terms { print("live:  * \(term.term): \(term.explanation)") }
  }

  @Test(.timeLimit(.minutes(1)))
  func summarizesRealLinesWithTheHaikuModel() async throws {
    let key = try #require(try KeychainStore().get(.anthropic), "no anthropic key in Keychain")
    let models = try await ClaudeModels.list(apiKey: key)
    #expect(
      models.contains { $0.id == ConversationSummarizer.model },
      "\(ConversationSummarizer.model) is not in the model list")
    let pair = LanguagePair(
      theirs: Locale.Language(identifier: "en"), mine: Locale.Language(identifier: "es"))
    let client = ClaudeClient(apiKey: key, model: ConversationSummarizer.model)
    let summarizer = ConversationSummarizer(client: client, pair: pair)
    let lines = [
      ("Hi Ana, we move the launch to March 14th.", Speaker.remote),
      ("Vale, yo preparo la demo.", Speaker.me),
      ("Great. Budget is capped at 20k dollars.", Speaker.remote),
    ].map { Segment(speaker: $0.1, text: $0.0, isFinal: true, startedAt: .now) }
    await summarizer.absorb(lines)
    let summary = try #require(await summarizer.summary, "the summary request failed")
    print("live: summary: \(summary)")
    #expect(summary.split(whereSeparator: \.isWhitespace).count <= 200)
  }
}
