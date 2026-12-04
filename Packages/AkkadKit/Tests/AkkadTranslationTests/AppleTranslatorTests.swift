import AkkadCore
import Foundation
import Testing
import Translation

@testable import AkkadTranslation

private let englishSpanish = LanguagePair(
  theirs: Locale.Language(identifier: "es"), mine: Locale.Language(identifier: "en"))

/// Asks the Translation service for the en -> es status, giving up after 10 s (the service
/// can be unreachable, for example in a sandboxed shell) so a missing service skips instead of
/// hanging the run.
private func englishToSpanishStatus() async -> LanguageAvailability.Status? {
  // Unstructured tasks: a hung status call must not keep this function waiting.
  let (answers, answer) = AsyncStream<LanguageAvailability.Status?>.makeStream()
  Task {
    answer.yield(
      await LanguageAvailability().status(
        from: Locale.Language(identifier: "en"), to: Locale.Language(identifier: "es")))
  }
  Task {
    try? await Task.sleep(for: .seconds(10))
    answer.yield(nil)
  }
  for await status in answers { return status }
  return nil
}

@Suite struct AppleTranslatorTests {
  @Test(
    .enabled("needs the on-device English to Spanish translation model installed") {
      await englishToSpanishStatus() == .installed
    },
    .timeLimit(.minutes(1))
  )
  func translatesGoodMorningToSpanish() async throws {
    let translation = try await AppleTranslator().translate(
      "Good morning", pair: englishSpanish, direction: .mineToTheirs)
    #expect(!translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    #expect(translation != "Good morning")
  }

  @Test func emptyTextTranslatesToEmptyWithoutAModel() async throws {
    let unsupported = LanguagePair(
      theirs: Locale.Language(identifier: "tlh"), mine: Locale.Language(identifier: "en"))
    #expect(
      try await AppleTranslator().translate("  ", pair: unsupported, direction: .theirsToMine)
        == "")
  }

  @Test(
    .enabled("needs a reachable Translation service") { await englishToSpanishStatus() != nil },
    .timeLimit(.minutes(1))
  )
  func missingModelThrowsInsteadOfDownloading() async throws {
    let unsupported = LanguagePair(
      theirs: Locale.Language(identifier: "tlh"), mine: Locale.Language(identifier: "en"))
    await #expect(throws: AppleTranslatorError.notInstalled(source: "tlh", target: "en")) {
      _ = try await AppleTranslator().translate(
        "nuqneH", pair: unsupported, direction: .theirsToMine)
    }
    #expect(await AppleTranslator.status(unsupported) == .unsupported)
  }

  @Test(
    .enabled("needs the on-device English and Spanish translation models installed") {
      guard await englishToSpanishStatus() == .installed else { return false }
      return await AppleTranslator.status(englishSpanish) == .installed
    },
    .timeLimit(.minutes(1))
  )
  func warmUpLoadsBothDirections() async throws {
    let translator = AppleTranslator()
    await translator.warmUp(pair: englishSpanish)
    #expect(await translator.loadedDirections == ["en>es", "es>en"])
  }

  @Test(
    .enabled("needs a reachable Translation service") { await englishToSpanishStatus() != nil },
    .timeLimit(.minutes(1))
  )
  func warmUpWithAMissingModelReturnsQuietly() async {
    let unsupported = LanguagePair(
      theirs: Locale.Language(identifier: "tlh"), mine: Locale.Language(identifier: "en"))
    let translator = AppleTranslator()
    await translator.warmUp(pair: unsupported)
    #expect(await translator.loadedDirections.isEmpty)
  }

  @Test func directionPicksSourceAndTarget() {
    #expect(Direction.theirsToMine.source(in: englishSpanish).minimalIdentifier == "es")
    #expect(Direction.theirsToMine.target(in: englishSpanish).minimalIdentifier == "en")
    #expect(Direction.mineToTheirs.source(in: englishSpanish).minimalIdentifier == "en")
    #expect(Direction.mineToTheirs.target(in: englishSpanish).minimalIdentifier == "es")
  }
}
