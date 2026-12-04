import Testing

@testable import AkkadTranslation

private typealias Instant = ContinuousClock.Instant

private let t0 = ContinuousClock.now

private func at(_ ms: Int) -> Instant { t0.advanced(by: .milliseconds(ms)) }

private func texts(_ units: [SentenceUnit]) -> [String] { units.map(\.text) }

@Suite struct SentenceSegmenterTests {
  @Test func emitsStableSentenceAndKeepsTailPending() {
    var segmenter = SentenceSegmenter()
    #expect(segmenter.onPartial("We need to refactor. The onboarding", at: at(0)).isEmpty)
    #expect(segmenter.pendingText == "We need to refactor. The onboarding")
    #expect(segmenter.onTick(at: at(200)).isEmpty)
    #expect(texts(segmenter.onTick(at: at(300))) == ["We need to refactor."])
    #expect(segmenter.pendingText == "The onboarding")
  }

  @Test func stableSentencesCarryWhenTheyWereCompletedAndFlushesDoNot() {
    var segmenter = SentenceSegmenter()
    _ = segmenter.onPartial("Hello there.", at: at(0))
    _ = segmenter.onPartial("Hello there. How are", at: at(150))
    let stable = segmenter.onTick(at: at(300))
    #expect(stable.map(\.completedAt) == [at(0)])
    let flushed = segmenter.onPause()
    #expect(texts(flushed) == ["How are"])
    #expect(flushed.map(\.completedAt) == [nil])
  }

  @Test func neverEmitsTheSameSentenceTwice() {
    var segmenter = SentenceSegmenter()
    _ = segmenter.onPartial("We need to refactor. The onboarding", at: at(0))
    #expect(texts(segmenter.onTick(at: at(300))) == ["We need to refactor."])
    #expect(segmenter.onPartial("We need to refactor. The onboarding flow", at: at(400)).isEmpty)
    #expect(segmenter.onTick(at: at(1000)).isEmpty)
    #expect(
      segmenter.onPartial("We need to refactor. The onboarding flow is slow.", at: at(1100))
        .isEmpty)
    #expect(texts(segmenter.onTick(at: at(1400))) == ["The onboarding flow is slow."])
    #expect(segmenter.onTick(at: at(5000)).isEmpty)
  }

  @Test func sentenceThatChangesIsNotEmittedUntilStable() {
    var segmenter = SentenceSegmenter()
    #expect(segmenter.onPartial("Hello world.", at: at(0)).isEmpty)
    #expect(segmenter.onPartial("Hello world and more.", at: at(200)).isEmpty)
    // 300 ms after the FIRST version, but only 100 ms after the current one.
    #expect(segmenter.onTick(at: at(300)).isEmpty)
    #expect(segmenter.onTick(at: at(499)).isEmpty)
    #expect(texts(segmenter.onTick(at: at(500))) == ["Hello world and more."])
  }

  @Test func partialItselfEmitsOnceTheSentenceIsStable() {
    var segmenter = SentenceSegmenter()
    _ = segmenter.onPartial("Hello world.", at: at(0))
    #expect(texts(segmenter.onPartial("Hello world. Next", at: at(350))) == ["Hello world."])
  }

  @Test func pauseFlushesTailWithoutPunctuation() {
    var segmenter = SentenceSegmenter()
    _ = segmenter.onPartial("We need to refactor. The onboarding flow", at: at(0))
    #expect(texts(segmenter.onTick(at: at(300))) == ["We need to refactor."])
    #expect(texts(segmenter.onPause()) == ["The onboarding flow"])
    #expect(segmenter.pendingText == "")
    #expect(segmenter.onPause().isEmpty)
  }

  @Test func pausedTextIsNotReEmittedByLaterPartials() {
    var segmenter = SentenceSegmenter()
    _ = segmenter.onPartial("The onboarding flow", at: at(0))
    #expect(texts(segmenter.onPause()) == ["The onboarding flow"])
    #expect(segmenter.onPartial("The onboarding flow is great", at: at(900)).isEmpty)
    #expect(segmenter.pendingText == "is great")
    _ = segmenter.onPartial("The onboarding flow is great. Really", at: at(1000))
    #expect(texts(segmenter.onTick(at: at(1300))) == ["is great."])
    #expect(segmenter.pendingText == "Really")
  }

  @Test func committedEmitsOnlyTheNotYetEmittedRemainder() {
    var segmenter = SentenceSegmenter()
    _ = segmenter.onPartial("We need to refactor. The onboarding", at: at(0))
    #expect(texts(segmenter.onTick(at: at(300))) == ["We need to refactor."])
    let units = segmenter.onCommitted("We need to refactor. The onboarding flow is slow.")
    #expect(texts(units) == ["The onboarding flow is slow."])
    #expect(segmenter.pendingText == "")
  }

  @Test func committedWithoutPriorEmissionSplitsIntoSentences() {
    var segmenter = SentenceSegmenter()
    let units = segmenter.onCommitted("First one. Second one? And a tail")
    #expect(texts(units) == ["First one.", "Second one?", "And a tail"])
    #expect(segmenter.onCommitted("").isEmpty)
  }

  @Test func newUtteranceAfterCommitStartsFresh() {
    var segmenter = SentenceSegmenter()
    _ = segmenter.onCommitted("We need to refactor.")
    // Unrelated (and shorter/equal) text must not be swallowed by the previous utterance.
    _ = segmenter.onPartial("Yes. Okay", at: at(0))
    #expect(texts(segmenter.onTick(at: at(300))) == ["Yes."])
    #expect(segmenter.pendingText == "Okay")
  }

  @Test func revisedEmittedPartIsNeverReEmitted() {
    var segmenter = SentenceSegmenter()
    _ = segmenter.onPartial("We need to refactor. The onboarding", at: at(0))
    #expect(texts(segmenter.onTick(at: at(300))) == ["We need to refactor."])
    // STT corrects "need" to "needed": prefix differs, continue after the emitted offset.
    _ = segmenter.onPartial("We needed to refactor. The onboarding flow is great.", at: at(400))
    #expect(segmenter.pendingText == "The onboarding flow is great.")
    #expect(texts(segmenter.onTick(at: at(700))) == ["The onboarding flow is great."])
  }

  @Test func abbreviationsAndDecimalsDoNotSplitSentences() {
    var segmenter = SentenceSegmenter()
    #expect(segmenter.onPartial("Dr. Smith said 3.5 percent.", at: at(0)).isEmpty)
    #expect(texts(segmenter.onTick(at: at(300))) == ["Dr. Smith said 3.5 percent."])

    var other = SentenceSegmenter()
    _ = other.onPartial("Dr. Smith said 3.5 percent. Then he left", at: at(0))
    #expect(texts(other.onTick(at: at(300))) == ["Dr. Smith said 3.5 percent."])
    #expect(other.pendingText == "Then he left")
  }

  @Test func trailingAbbreviationIsNotTreatedAsASentence() {
    var segmenter = SentenceSegmenter()
    _ = segmenter.onPartial("Dr.", at: at(0))
    #expect(segmenter.onTick(at: at(1000)).isEmpty)
    #expect(segmenter.pendingText == "Dr.")
  }

  @Test func questionAndExclamationEndSentences() {
    var segmenter = SentenceSegmenter()
    _ = segmenter.onPartial("Are you sure? Yes! Maybe", at: at(0))
    #expect(texts(segmenter.onTick(at: at(300))) == ["Are you sure?", "Yes!"])
    #expect(segmenter.pendingText == "Maybe")
  }

  @Test func thirtySecondsOfGrowingPartialsEmitsAllTenSentencesInOrder() {
    let ordinals = [
      "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth",
      "tenth",
    ]
    // 10 sentences x 30 words, one new word every 100 ms = 30 s with no commit.
    let sentences = ordinals.map { ordinal -> [String] in
      var words = ["The", ordinal, "topic", "needs", "careful", "thought", "before", "we", "move"]
      while words.count < 29 { words.append("on") }
      words.append("today.")
      return words
    }
    let expected = sentences.map { $0.joined(separator: " ") }

    var segmenter = SentenceSegmenter()
    var emitted: [String] = []
    var firstEmissionMs: Int?
    var step = 0
    var transcript = ""
    for words in sentences {
      for word in words {
        transcript += (transcript.isEmpty ? "" : " ") + word
        let now = at(step * 100)
        let units = segmenter.onPartial(transcript, at: now) + segmenter.onTick(at: now)
        if firstEmissionMs == nil, !units.isEmpty { firstEmissionMs = step * 100 }
        emitted += texts(units)
        step += 1
      }
    }
    // Let the last sentence become stable.
    for extra in 0..<5 {
      emitted += texts(segmenter.onTick(at: at((step + extra) * 100)))
    }

    #expect(emitted == expected)
    #expect(segmenter.pendingText == "")
    // Latency check: the first sentence is out ~300 ms after it completes, not at the end.
    #expect(firstEmissionMs == 30 * 100 - 100 + 300)
  }

  @Test func sentenceEndingInUnitIsNotTreatedAsAbbreviation() {
    var segmenter = SentenceSegmenter()
    _ = segmenter.onPartial("The delay was 300 ms.", at: at(0))
    let units = segmenter.onTick(at: at(300))
    #expect(texts(units) == ["The delay was 300 ms."])
  }
}
