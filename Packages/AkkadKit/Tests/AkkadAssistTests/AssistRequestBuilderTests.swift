import AkkadCore
import Foundation
import Testing

@testable import AkkadAssist

private let pair = LanguagePair(
  theirs: Locale.Language(identifier: "es"), mine: Locale.Language(identifier: "en"))

private func segments(_ count: Int) -> [Segment] {
  (0..<count).map { index in
    Segment(
      speaker: index.isMultiple(of: 2) ? .remote : .me, text: "line \(index)", isFinal: true,
      startedAt: .now)
  }
}

private func json(_ data: Data) throws -> [String: Any] {
  try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Suite struct AssistRequestBuilderTests {
  @Test func bodyHasModelStreamEffortFallbacksAndCachedSystem() throws {
    let body = try json(
      AssistRequestBuilder.body(
        model: "claude-opus-5-5", pair: pair, transcript: segments(3),
        latestRemoteTurn: "¿Qué tal?"))
    #expect(body["model"] as? String == "claude-opus-5-5")
    #expect(body["stream"] as? Bool == true)
    #expect(body["fallbacks"] as? String == "default")
    #expect((body["max_tokens"] as? Int ?? 0) > 0)
    #expect(body["thinking"] == nil)
    #expect(body["temperature"] == nil)

    let outputConfig = try #require(body["output_config"] as? [String: Any])
    #expect(outputConfig["effort"] as? String == "low")

    let system = try #require(body["system"] as? [[String: Any]])
    #expect(system.count == 1)
    #expect(system[0]["type"] as? String == "text")
    #expect(system[0]["text"] as? String == AssistRequestBuilder.systemPrompt)
    let cache = try #require(system[0]["cache_control"] as? [String: Any])
    #expect(cache["type"] as? String == "ephemeral")
  }

  @Test func fallbacksAreSentOnlyForModelsWithServerSideFallback() throws {
    for model in [
      "claude-opus-5-5", "claude-opus-5", "claude-fable-5-2", "claude-fable-5-1",
      "claude-sonnet-5-5",
    ] {
      #expect(ClaudeClient.supportsServerSideFallback(model))
      let body = try json(ClaudeClient.body(model: model, system: [], messages: [], schema: nil))
      #expect(body["fallbacks"] as? String == "default")
    }
    for model in [
      "claude-haiku-5-5", "claude-haiku-4-5", "claude-sonnet-4-6", "claude-opus-4-8", "",
      "my-proxy-model", "claude-opus-5-5-proxy",
    ] {
      #expect(!ClaudeClient.supportsServerSideFallback(model))
      let body = try json(ClaudeClient.body(model: model, system: [], messages: [], schema: nil))
      #expect(body["fallbacks"] == nil)
    }
  }

  @Test func effortIsSentAsChosen() throws {
    for effort in Effort.allCases {
      let body = try json(
        ClaudeClient.body(
          model: "claude-opus-5-5", effort: effort, system: [], messages: [], schema: nil))
      let outputConfig = try #require(body["output_config"] as? [String: Any])
      #expect(outputConfig["effort"] as? String == effort.rawValue)
    }
  }

  @Test func noEffortLeavesTheFieldOut() throws {
    let bare = try json(
      ClaudeClient.body(
        model: "claude-haiku-4-5", effort: nil, system: [], messages: [], schema: nil))
    #expect(bare["output_config"] == nil)

    let withSchema = try json(
      AssistRequestBuilder.body(
        model: "claude-haiku-4-5", effort: nil, pair: pair, transcript: [],
        latestRemoteTurn: "Hola"))
    let outputConfig = try #require(withSchema["output_config"] as? [String: Any])
    #expect(outputConfig["effort"] == nil)
    #expect(outputConfig["format"] != nil)
  }

  @Test func formatIsAJSONSchemaWithSuggestionsAndTerms() throws {
    let body = try json(
      AssistRequestBuilder.body(
        model: "m", pair: pair, transcript: [], latestRemoteTurn: "Hola"))
    let format = try #require(
      (body["output_config"] as? [String: Any])?["format"] as? [String: Any])
    #expect(format["type"] as? String == "json_schema")
    let schema = try #require(format["schema"] as? [String: Any])
    #expect(schema["additionalProperties"] as? Bool == false)
    #expect(schema["required"] as? [String] == ["suggestions", "terms"])
    let properties = try #require(schema["properties"] as? [String: Any])

    let suggestions = try #require(properties["suggestions"] as? [String: Any])
    #expect(suggestions["type"] as? String == "array")
    #expect((suggestions["description"] as? String)?.contains("2 or 3") == true)
    let suggestion = try #require(suggestions["items"] as? [String: Any])
    #expect(suggestion["required"] as? [String] == ["text", "translation"])
    #expect(suggestion["additionalProperties"] as? Bool == false)

    let terms = try #require(properties["terms"] as? [String: Any])
    #expect(terms["type"] as? String == "array")
    #expect((terms["description"] as? String)?.contains("At most 3") == true)
    let term = try #require(terms["items"] as? [String: Any])
    #expect(term["required"] as? [String] == ["term", "explanation"])
    #expect(term["additionalProperties"] as? Bool == false)

    // Structured outputs accept only minItems 0 or 1 and no maxItems: the counts are in the
    // prompt and enforced client-side.
    #expect(suggestions["minItems"] as? Int == 1)
    #expect(!AssistRequestBuilder.schema.schema.serialized.contains("maxItems"))
    #expect(AssistRequestBuilder.maxTerms == 3)
    #expect(AssistRequestBuilder.maxSuggestions == 3)
    #expect(AssistRequestBuilder.systemPrompt.contains("2 or 3 replies"))
    #expect(AssistRequestBuilder.systemPrompt.contains("at most 3 words or phrases"))
  }

  @Test func suggestionsComeBeforeTermsInTheSchema() {
    let text = AssistRequestBuilder.schema.schema.serialized
    let suggestions = text.range(of: "\"suggestions\"")!.lowerBound
    let terms = text.range(of: "\"terms\"")!.lowerBound
    #expect(suggestions < terms)
  }

  @Test func transcriptIsLimitedToLast20SegmentsAndLabelled() throws {
    let body = try json(
      AssistRequestBuilder.body(
        model: "m", pair: pair, transcript: segments(25), latestRemoteTurn: " ¿Vienes mañana? "))
    let messages = try #require(body["messages"] as? [[String: Any]])
    #expect(messages.count == 1)
    #expect(messages[0]["role"] as? String == "user")
    let content = try #require(messages[0]["content"] as? String)

    #expect(!content.contains("Them: line 4\n"))
    #expect(content.contains("Me: line 5\n"))
    #expect(content.contains("Them: line 24\n"))
    let historyLines = content.split(separator: "\n").filter {
      $0.hasPrefix("Them: line") || $0.hasPrefix("Me: line")
    }
    #expect(historyLines.count == 20)
    #expect(content.hasSuffix("Them: ¿Vienes mañana?"))
    #expect(content.contains("The user speaks English (en)."))
    #expect(content.contains("The other person speaks Spanish (es)."))
  }

  @Test func emptySegmentsAreSkippedAndEmptyHistoryIsMarked() throws {
    let blank = Segment(speaker: .remote, text: "  ", startedAt: .now)
    let messages = AssistRequestBuilder.messages(
      pair: pair, transcript: [blank], latestRemoteTurn: "Hola")
    #expect(messages[0].text.contains("(nothing yet)"))
  }

  @Test func bodyIsDeterministic() {
    let a = AssistRequestBuilder.body(
      model: "m", pair: pair, transcript: segments(4), latestRemoteTurn: "x")
    let b = AssistRequestBuilder.body(
      model: "m", pair: pair, transcript: segments(4), latestRemoteTurn: "x")
    #expect(a == b)
  }

  @Test func jsonValueEscapesStrings() throws {
    let value: JSONValue = ["k": "quote \" slash \\ newline \n tab \t bell \u{07} ñ"]
    let decoded = try #require(
      JSONSerialization.jsonObject(with: value.data) as? [String: String])
    #expect(decoded["k"] == "quote \" slash \\ newline \n tab \t bell \u{07} ñ")
  }
}
