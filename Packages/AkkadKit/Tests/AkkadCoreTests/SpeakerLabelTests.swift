import Foundation
import Testing

@testable import AkkadCore

@Suite struct SpeakerLabelTests {
  private func label(_ speaker: Speaker, _ language: String) -> String {
    SpeakerLabel.text(for: speaker, in: Locale.Language(identifier: language))
  }

  @Test func namesBothSpeakersInTheUsersLanguage() {
    #expect(label(.remote, "es") == "Ellos")
    #expect(label(.me, "es") == "Tú")
    #expect(label(.remote, "pt") == "Eles")
    #expect(label(.me, "pt") == "Você")
    #expect(label(.remote, "en") == "Them")
    #expect(label(.me, "en") == "You")
  }

  @Test func regionsShareTheirLanguagesLabels() {
    #expect(label(.remote, "es-MX") == "Ellos")
    #expect(label(.me, "pt-BR") == "Você")
  }

  @Test func otherLanguagesFallBackToEnglish() {
    #expect(label(.remote, "fr") == "Them")
    #expect(label(.me, "ja") == "You")
  }
}
