import Testing

@testable import AkkadSession

@Suite struct SpeechGateTests {
  @Test func startsAtOnceAtTheOnLevel() {
    var gate = SpeechGate()
    gate.hear(0.17, at: 0)
    #expect(!gate.isSpeaking)
    gate.hear(SpeechGate.onLevel, at: 0.1)
    #expect(gate.isSpeaking)
    #expect(gate.endsAt == nil)
  }

  @Test func endsAfterTheHoldBelowTheOffLevel() {
    var gate = SpeechGate()
    gate.hear(0.6, at: 0)
    gate.hear(0.05, at: 2)
    #expect(gate.endsAt == 3.5)
    gate.tick(at: 3.4)
    #expect(gate.isSpeaking)
    gate.tick(at: 3.5)
    #expect(!gate.isSpeaking)
    #expect(gate.endsAt == nil)
  }

  /// The quiet spell is counted from its start, not from the latest quiet report.
  @Test func quieterReportsDoNotRestartTheHold() {
    var gate = SpeechGate()
    gate.hear(0.6, at: 0)
    gate.hear(0.1, at: 1)
    gate.hear(0.02, at: 2)
    gate.hear(0, at: 2.4)
    #expect(gate.endsAt == 2.5)
    // A report after the end finds the speech already over.
    gate.hear(0.02, at: 2.6)
    #expect(!gate.isSpeaking)
  }

  @Test func aLevelBetweenTheThresholdsKeepsItGoingButCannotStartIt() {
    var gate = SpeechGate()
    gate.hear(0.15, at: 0)
    #expect(!gate.isSpeaking)
    gate.hear(0.5, at: 1)
    gate.hear(0.05, at: 2)
    gate.hear(SpeechGate.offLevel, at: 3)
    #expect(gate.endsAt == nil)
    gate.tick(at: 60)
    #expect(gate.isSpeaking)
  }

  @Test func aSpellThatEndedStaysEndedBeforeTheNextOne() {
    var gate = SpeechGate()
    gate.hear(0.5, at: 0)
    gate.hear(0, at: 1)
    // Between the thresholds, long after the hold: too late to carry the old speech on.
    gate.hear(0.15, at: 10)
    #expect(!gate.isSpeaking)
  }

  @Test func resetEndsItAtOnce() {
    var gate = SpeechGate()
    gate.hear(0.5, at: 0)
    gate.reset()
    #expect(!gate.isSpeaking)
    #expect(gate.endsAt == nil)
  }
}
