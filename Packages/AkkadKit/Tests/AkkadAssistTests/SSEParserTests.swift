import Foundation
import Testing

@testable import AkkadAssist

@Suite struct SSEParserTests {
  private func feed(_ parser: inout SSEParser, _ text: String) -> [SSEEvent] {
    parser.feed(Data(text.utf8))
  }

  @Test func parsesMultipleEventsInOneChunk() {
    var parser = SSEParser()
    let events = feed(
      &parser,
      "event: message_start\ndata: {\"a\":1}\n\nevent: content_block_delta\ndata: {\"b\":2}\n\n")
    #expect(
      events == [
        SSEEvent(event: "message_start", data: "{\"a\":1}"),
        SSEEvent(event: "content_block_delta", data: "{\"b\":2}"),
      ])
  }

  @Test func handlesAnEventSplitAcrossChunks() {
    var parser = SSEParser()
    #expect(feed(&parser, "event: content_bl").isEmpty)
    #expect(feed(&parser, "ock_delta\nda").isEmpty)
    #expect(feed(&parser, "ta: {\"text\":\"hi\"}\n").isEmpty)
    #expect(
      feed(&parser, "\n") == [SSEEvent(event: "content_block_delta", data: "{\"text\":\"hi\"}")])
  }

  @Test func handlesByteAtATimeFeedingWithMultibyteUTF8() {
    var parser = SSEParser()
    var events: [SSEEvent] = []
    for byte in Data("event: x\ndata: ¿Qué tal? 🙂\n\n".utf8) {
      events += parser.feed(Data([byte]))
    }
    #expect(events == [SSEEvent(event: "x", data: "¿Qué tal? 🙂")])
  }

  @Test func ignoresPingAndComments() {
    var parser = SSEParser()
    let events = feed(
      &parser,
      ": keep-alive\n\nevent: ping\ndata: {\"type\": \"ping\"}\n\nevent: message_stop\ndata: {}\n\n"
    )
    #expect(events == [SSEEvent(event: "message_stop", data: "{}")])
  }

  @Test func acceptsCRLFAndJoinsDataLines() {
    var parser = SSEParser()
    let events = feed(&parser, "event: e\r\ndata: one\r\ndata:two\r\n\r\ndata: plain\n\n")
    #expect(
      events == [
        SSEEvent(event: "e", data: "one\ntwo"),
        SSEEvent(event: "message", data: "plain"),
      ])
  }

  @Test func blankLineWithoutDataDispatchesNothing() {
    var parser = SSEParser()
    #expect(feed(&parser, "event: lonely\n\n").isEmpty)
    #expect(feed(&parser, "data: x\n\n") == [SSEEvent(event: "message", data: "x")])
  }
}
