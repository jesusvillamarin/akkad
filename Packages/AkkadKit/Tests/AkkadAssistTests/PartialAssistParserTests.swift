import Testing

@testable import AkkadAssist

private let full = """
  {"suggestions":[{"text":"Sí, \\"claro\\" {ok}","translation":"Yes, \\"sure\\" {ok}"},\
  {"text":"No sé","translation":"I don't know"}],\
  "terms":[{"term":"vale","explanation":"okay"}]}
  """

@Suite struct PartialAssistParserTests {
  @Test func emitsOnlyWhenAnObjectCloses() {
    var parser = PartialAssistParser()
    var emitted: [AssistResult] = []
    for character in full {
      if let result = parser.append(String(character)) { emitted.append(result) }
    }
    #expect(emitted.map(\.suggestions.count) == [1, 2, 2])
    #expect(emitted.map(\.terms.count) == [0, 0, 1])
    #expect(emitted[0].suggestions[0].text == #"Sí, "claro" {ok}"#)
    #expect(emitted[0].suggestions[0].translation == #"Yes, "sure" {ok}"#)
    #expect(parser.finish() == nil)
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
