import Foundation
import Testing

@testable import AkkadCore

@Suite struct LatencyLogTests {
  @Test func latestIsTheSampleMarkedLastInTime() async {
    let log = LatencyLog()
    let base = ContinuousClock.now
    let late = UUID()
    let early = UUID()
    let orphan = UUID()

    // The later turn is marked first: order of calls doesn't decide, the instants do.
    await log.mark(.speechEnded, turn: late, at: base + .seconds(10))
    await log.mark(.committed, turn: late, at: base + .milliseconds(10_300))
    await log.mark(.speechEnded, turn: early, at: base)
    await log.mark(.committed, turn: early, at: base + .seconds(2))
    await log.mark(.translated, turn: early, at: base + .milliseconds(2_400))
    // No speech end: not a sample.
    await log.mark(.translated, turn: orphan, at: base + .seconds(20))

    let latest = await log.latest()
    #expect(latest[.committed] == .milliseconds(300))
    #expect(latest[.translated] == .milliseconds(2_400))
    #expect(latest[.speechEnded] == nil)
    #expect(latest[.firstSuggestionToken] == nil)
  }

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
    #expect(summary[.translated]?.p50 == .milliseconds(1500))
    #expect(summary[.translated]?.count == 2)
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
    #expect(summary[.committed]?.p50 == .seconds(2))
  }

  @Test func p90IsTheNearestRankValue() async {
    let log = LatencyLog()
    let base = ContinuousClock.now
    // 10 samples, 100 ms ... 1000 ms, marked out of order.
    for milliseconds in [700, 100, 1000, 300, 900, 200, 500, 800, 400, 600] {
      let turn = UUID()
      await log.mark(.speechEnded, turn: turn, at: base)
      await log.mark(.firstSuggestionToken, turn: turn, at: base + .milliseconds(milliseconds))
    }
    let stat = await log.summary()[.firstSuggestionToken]
    // Nearest rank: ceil(0.9 * 10) = 9th smallest.
    #expect(stat == LatencyStat(p50: .milliseconds(550), p90: .milliseconds(900), count: 10))
  }

  @Test func oneSampleIsItsOwnP50AndP90() async {
    let log = LatencyLog()
    let base = ContinuousClock.now
    let turn = UUID()
    await log.mark(.speechEnded, turn: turn, at: base)
    await log.mark(.committed, turn: turn, at: base + .milliseconds(420))
    let stat = await log.summary()[.committed]
    #expect(stat == LatencyStat(p50: .milliseconds(420), p90: .milliseconds(420), count: 1))
  }

  @Test func countsAreKeptPerEvent() async {
    let log = LatencyLog()
    let base = ContinuousClock.now
    let turn = UUID()
    await log.mark(.speechEnded, turn: turn, at: base)
    await log.mark(.committed, turn: turn, at: base + .milliseconds(200))
    for milliseconds in [300, 500] {
      let sentence = UUID()
      await log.mark(.speechEnded, turn: sentence, at: base)
      await log.mark(.translated, turn: sentence, at: base + .milliseconds(milliseconds))
    }
    let summary = await log.summary()
    #expect(summary[.committed]?.count == 1)
    #expect(summary[.translated]?.count == 2)
    #expect(summary[.firstSuggestionToken] == nil)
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
    #expect(summary[.committed]?.p50 == .milliseconds(200))
    #expect(summary[.translated]?.p50 == .milliseconds(600))
    #expect(summary[.firstSuggestionToken]?.p50 == .milliseconds(900))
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
