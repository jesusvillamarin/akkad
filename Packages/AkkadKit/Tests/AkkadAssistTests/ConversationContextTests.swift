import AkkadCore
import Foundation
import Testing

@testable import AkkadAssist

private func line(_ text: String, ago: Duration, now: ContinuousClock.Instant) -> Segment {
  Segment(speaker: .remote, text: text, isFinal: true, startedAt: now - ago)
}

@Suite struct ConversationContextTests {
  @Test func splitKeepsLastFiveMinutes() {
    let now = ContinuousClock.now
    let lines = [
      line("old", ago: .seconds(400), now: now),
      line("mid", ago: .seconds(200), now: now),
      line("new", ago: .seconds(10), now: now),
    ]
    let (recent, older) = ConversationContext.split(lines, now: now)
    #expect(recent.map(\.text) == ["mid", "new"])
    #expect(older.map(\.text) == ["old"])
  }

  @Test func splitCapsRecentByCharacters() {
    let now = ContinuousClock.now
    let long = String(repeating: "x", count: 4000)
    let lines = [
      Segment(speaker: .remote, text: long + "1", isFinal: true, startedAt: now - .seconds(30)),
      Segment(speaker: .me, text: long + "2", isFinal: true, startedAt: now - .seconds(20)),
      Segment(speaker: .remote, text: long + "3", isFinal: true, startedAt: now - .seconds(10)),
    ]
    let (recent, older) = ConversationContext.split(lines, now: now)
    #expect(recent.map(\.id) == [lines[2].id])
    #expect(older.map(\.id) == [lines[0].id, lines[1].id])
  }

  @Test func splitOfNothingIsEmpty() {
    let (recent, older) = ConversationContext.split([], now: .now)
    #expect(recent.isEmpty && older.isEmpty)
  }

  @Test func theWindowAndTheCharacterCapAreParameters() {
    let now = ContinuousClock.now
    let lines = [
      line("aaaa", ago: .seconds(50), now: now),
      line("bbbb", ago: .seconds(20), now: now),
      line("cccc", ago: .seconds(5), now: now),
    ]
    let byWindow = ConversationContext.split(lines, now: now, window: .seconds(30))
    #expect(byWindow.recent.map(\.text) == ["bbbb", "cccc"])
    let byCharacters = ConversationContext.split(lines, now: now, maxRecentCharacters: 8)
    #expect(byCharacters.recent.map(\.text) == ["bbbb", "cccc"])
    #expect(byCharacters.older.map(\.text) == ["aaaa"])
  }

  @Test func newestKeepsTheEndOfALongTextFromAWordBoundary() {
    #expect(ConversationContext.newest("short text") == "short text")
    #expect(ConversationContext.newest("one two three", maxCharacters: 13) == "one two three")
    // Cut inside "two": the half word goes.
    #expect(ConversationContext.newest("one two three", maxCharacters: 8) == "three")
    // Cut exactly at a boundary: nothing else is dropped.
    #expect(ConversationContext.newest("one two three", maxCharacters: 9) == "two three")
    let long = String(repeating: "word ", count: 3000)
    let capped = ConversationContext.newest(long)
    #expect(capped.count <= ConversationContext.maxRecentCharacters)
    #expect(capped.hasSuffix("word"))
    #expect(capped.hasPrefix("word"))
  }

  @Test func aLineExactlyAtTheWindowEdgeStaysRecent() {
    let now = ContinuousClock.now
    let edge = line("edge", ago: .seconds(300), now: now)
    #expect(ConversationContext.split([edge], now: now).recent.count == 1)
  }
}
