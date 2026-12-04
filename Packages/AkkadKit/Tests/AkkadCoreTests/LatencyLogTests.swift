import Foundation
import Testing

@testable import AkkadCore

@Suite struct LatencyLogTests {
  @Test func p50OfTwoTurnsIsTheirMean() async {
    let log = LatencyLog()
    let base = ContinuousClock.now
    let turnA = UUID()
    let turnB = UUID()

    await log.mark(.speechEnded, turn: turnA, at: base)
    await log.mark(.translated, turn: turnA, at: base + .seconds(1))
    await log.mark(.speechEnded, turn: turnB, at: base + .seconds(10))
    await log.mark(.translated, turn: turnB, at: base + .seconds(12))

    let summary = await log.summary()
    #expect(summary[.translated] == .milliseconds(1500))
    #expect(summary[.speechEnded] == nil)
  }

  @Test func p50OfThreeTurnsIsTheMiddleValue() async {
    let log = LatencyLog()
    let base = ContinuousClock.now
    for seconds in [3, 1, 2] {
      let turn = UUID()
      await log.mark(.speechEnded, turn: turn, at: base)
      await log.mark(.committed, turn: turn, at: base + .seconds(seconds))
    }
    let summary = await log.summary()
    #expect(summary[.committed] == .seconds(2))
  }

  @Test func reportsEachStepSeparately() async {
    let log = LatencyLog()
    let base = ContinuousClock.now
    let turn = UUID()
    await log.mark(.speechEnded, turn: turn, at: base)
    await log.mark(.committed, turn: turn, at: base + .milliseconds(200))
    await log.mark(.translated, turn: turn, at: base + .milliseconds(600))
    await log.mark(.firstSuggestionToken, turn: turn, at: base + .milliseconds(900))

    let summary = await log.summary()
    #expect(summary[.committed] == .milliseconds(200))
    #expect(summary[.translated] == .milliseconds(600))
    #expect(summary[.firstSuggestionToken] == .milliseconds(900))
  }

  @Test func turnsWithoutSpeechEndedAreIgnored() async {
    let log = LatencyLog()
    let base = ContinuousClock.now
    await log.mark(.translated, turn: UUID(), at: base + .seconds(5))
    let summary = await log.summary()
    #expect(summary.isEmpty)
  }

  @Test func emptyLogHasEmptySummary() async {
    let summary = await LatencyLog().summary()
    #expect(summary.isEmpty)
  }
}
