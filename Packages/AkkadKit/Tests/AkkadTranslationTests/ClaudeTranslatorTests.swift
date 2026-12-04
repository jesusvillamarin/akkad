import AkkadAssist
import AkkadCore
import Foundation
import Synchronization
import Testing

@testable import AkkadTranslation

private let pair = LanguagePair(
  theirs: Locale.Language(identifier: "es"), mine: Locale.Language(identifier: "en"))

private func stream(_ chunks: [String], error: Error? = nil) -> AsyncThrowingStream<String, Error> {
  let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
  for chunk in chunks { continuation.yield(chunk) }
  continuation.finish(throwing: error)
  return stream
}

@Suite struct ClaudeTranslatorTests {
  @Test func joinsDeltasAndAsksForTheRightDirection() async throws {
    let sent = Mutex<[ChatMessage]>([])
    let translator = ClaudeTranslator { system, messages, schema in
      #expect(system.count == 1 && system[0].cached)
      #expect(schema == nil)
      sent.withLock { $0 += messages }
      return stream([" Good ", "morning", ". \n"])
    }
    let result = try await translator.translate(
      "Buenos días.", pair: pair, direction: .theirsToMine)
    #expect(result == "Good morning.")
    let message = try #require(sent.withLock { $0.first })
    #expect(message.role == .user)
    #expect(message.text == "Translate from Spanish (es) to English (en):\n\nBuenos días.")
  }

  @Test func mineToTheirsSwapsLanguages() async throws {
    let sent = Mutex<String>("")
    let translator = ClaudeTranslator { _, messages, _ in
      sent.withLock { $0 = messages[0].text }
      return stream(["Hola"])
    }
    _ = try await translator.translate("Hi", pair: pair, direction: .mineToTheirs)
    #expect(sent.withLock { $0 }.hasPrefix("Translate from English (en) to Spanish (es):"))
  }

  @Test func refusalThrowsInsteadOfReturningPartialText() async throws {
    let translator = ClaudeTranslator { _, _, _ in
      stream(["Buenos"], error: ClaudeError.refused)
    }
    await #expect(throws: ClaudeError.refused) {
      _ = try await translator.translate("Good morning", pair: pair, direction: .mineToTheirs)
    }
  }

  @Test func blankTextIsNotSent() async throws {
    let calls = Atomic(0)
    let translator = ClaudeTranslator { _, _, _ in
      calls.add(1, ordering: .relaxed)
      return stream([])
    }
    #expect(try await translator.translate(" \n", pair: pair, direction: .theirsToMine) == "")
    #expect(calls.load(ordering: .relaxed) == 0)
  }
}
