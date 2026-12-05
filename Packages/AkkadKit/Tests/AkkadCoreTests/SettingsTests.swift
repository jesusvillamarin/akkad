import Foundation
import Testing

@testable import AkkadCore

@Suite struct SettingsTests {
  private func makeSettings() -> AppSettings {
    AppSettings(
      languagePair: LanguagePair(
        theirs: Locale.Language(identifier: "es"), mine: Locale.Language(identifier: "en")),
      targetApp: .zoom,
      engine: .cloud
    )
  }

  @Test func displayModeDefaultsToNotch() {
    #expect(makeSettings().displayMode == .notch)
  }

  @Test func oldSettingsWithoutDisplayModeDecode() throws {
    var settings = makeSettings()
    settings.llmModel = "claude-sonnet-5-5"
    settings.effort = .high
    settings.debugLatencyLog = true
    var object = try #require(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
    #expect(object["displayMode"] != nil)
    object["displayMode"] = nil
    let old = try JSONDecoder().decode(
      AppSettings.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(old.displayMode == .notch)
    #expect(old == settings)
  }

  @Test func displayModeRoundTrips() throws {
    var settings = makeSettings()
    settings.displayMode = .floating
    let data = try JSONEncoder().encode(settings)
    let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
    #expect(decoded.displayMode == .floating)
    #expect(decoded == settings)
  }
}
