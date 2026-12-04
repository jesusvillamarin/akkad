import Testing

@testable import AkkadAssist

private let full = """
  {"suggestions":[{"text":"Sí, \\"claro\\" {ok}","translation":"Yes, \\"sure\\" {ok}"},\
  {"text":"No sé","translation":"I don't know"}],\
  "terms":[{"term":"vale","explanation":"okay"}]}
  """

@Suite struct PartialAssistParserTests {
  @Test func emitsWhenASuggestionTextClosesAndAgainWhenItsObjectCloses() {
    var parser = PartialAssistParser()
    var emitted: [AssistResult] = []
    for character in full {
      if let result = parser.append(String(character)) { emitted.append(result) }
    }
    // text 1, object 1, text 2, object 2, term 1.
    #expect(emitted.map(\.suggestions.count) == [1, 1, 2, 2, 2])
    #expect(emitted.map(\.terms.count) == [0, 0, 0, 0, 1])
    // The text shows before its translation has streamed (JSON-unescaped).
    #expect(
      emitted[0].suggestions == [ReplySuggestion(text: #"Sí, "claro" {ok}"#, translation: "")])
    #expect(emitted[1].suggestions[0].translation == #"Yes, "sure" {ok}"#)
    #expect(emitted[2].suggestions[1] == ReplySuggestion(text: "No sé", translation: ""))
    #expect(
      emitted[3].suggestions[1] == ReplySuggestion(text: "No sé", translation: "I don't know"))
    #expect(parser.finish() == nil)
  }

  @Test func aTextAfterItsTranslationIsShownWithIt() {
    var parser = PartialAssistParser()
    let first = parser.append(#"{"suggestions":[{"translation":"Hi","text":"Hola""#)
    #expect(first?.suggestions == [ReplySuggestion(text: "Hola", translation: "Hi")])
    // The object closing changes nothing.
    #expect(parser.append("}]") == nil)
  }

  @Test func anInvalidObjectDropsItsEarlyText() {
    var parser = PartialAssistParser()
    #expect(parser.append(#"{"suggestions":[{"text":"Hola""#)?.suggestions.count == 1)
    // `translation` must be a string: the whole object is invalid, so the early text goes.
    #expect(parser.append(#","translation":3}"#)?.suggestions.isEmpty == true)
    #expect(
      parser.append(#",{"text":"Adiós","translation":"Bye"}"#)?.suggestions
        == [ReplySuggestion(text: "Adiós", translation: "Bye")])
  }

  @Test func earlyTextsRespectTheCap() {
    var parser = PartialAssistParser()
    let three = (1...3).map { #"{"text":"s\#($0)","translation":"t"}"# }.joined(separator: ",")
    _ = parser.append(#"{"suggestions":[\#(three),{"text":"s4""#)
    #expect(parser.result.suggestions.map(\.text) == ["s1", "s2", "s3"])
  }

  @Test func ignoresKeyOrderAndWhitespace() {
    var parser = PartialAssistParser()
    let text = """
      { "terms" : [ { "explanation" : "okay", "term" : "vale" } ],
        "suggestions" : [ { "translation" : "Hi", "text" : "Hola" } ] }
      """
    _ = parser.append(text)
    #expect(parser.result.terms == [TermNote(term: "vale", explanation: "okay")])
    #expect(parser.result.suggestions == [ReplySuggestion(text: "Hola", translation: "Hi")])
  }

  @Test func capsCountsAndSkipsInvalidObjects() {
    var parser = PartialAssistParser()
    let five = (1...5).map { #"{"text":"s\#($0)","translation":"t"}"# }.joined(separator: ",")
    _ = parser.append(
      #"{"suggestions":[{"text":""},{"text":"","translation":""},\#(five)],"terms":[]}"#)
    #expect(parser.result.suggestions.map(\.text) == ["s1", "s2", "s3"])
  }

  @Test func nonJSONProducesNothing() {
    var parser = PartialAssistParser()
    #expect(parser.append("I can't help with that.") == nil)
    #expect(parser.finish() == nil)
  }
}
