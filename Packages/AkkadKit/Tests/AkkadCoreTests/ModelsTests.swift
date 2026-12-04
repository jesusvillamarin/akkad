import Foundation
import Testing

@testable import AkkadCore

@Suite struct ModelsTests {
  @Test func languagePairRoundTripsThroughJSON() throws {
    let pair = LanguagePair(
      theirs: Locale.Language(identifier: "es"), mine: Locale.Language(identifier: "en"))
    let data = try JSONEncoder().encode(pair)
    let decoded = try JSONDecoder().decode(LanguagePair.self, from: data)
    #expect(decoded == pair)
    #expect(decoded.theirs == Locale.Language(identifier: "es"))
    #expect(decoded.mine == Locale.Language(identifier: "en"))
  }

  @Test func languageDisplayNameInEnglish() {
    #expect(Locale.Language(identifier: "es").displayNameInEnglish == "Spanish (es)")
    #expect(Locale.Language(identifier: "en").displayNameInEnglish == "English (en)")
    #expect(
      Locale.Language(identifier: "pt-PT").displayNameInEnglish == "Portuguese (Portugal) (pt-PT)")
    // No English name: the bare code.
    #expect(Locale.Language(identifier: "xx").displayNameInEnglish == "xx")
  }

  @Test func chromeBundlePrefixes() {
    #expect(TargetApp.chrome.bundleIDPrefixes == ["com.google.Chrome"])
  }

  @Test func safariIncludesWebKitGPUProcess() {
    #expect(TargetApp.safari.bundleIDPrefixes.contains("com.apple.WebKit.GPU"))
    #expect(TargetApp.safari.bundleIDPrefixes.contains("com.apple.Safari"))
  }

  @Test func everyTargetAppHasPrefixes() {
    for app in TargetApp.allCases {
      #expect(!app.bundleIDPrefixes.isEmpty, "\(app) has no bundle ID prefixes")
    }
  }

  @Test func onlyChromeIsVerifiedInM1() {
    let verified = TargetApp.allCases.filter(\.isVerified)
    #expect(verified == [.chrome])
  }

  @Test func targetAppRawValuesAreStable() {
    #expect(TargetApp(rawValue: "chrome") == .chrome)
    #expect(TargetApp(rawValue: "facetime") == .facetime)
    #expect(Engine(rawValue: "onDevice") == .onDevice)
    #expect(Engine(rawValue: "cloud") == .cloud)
  }

  @Test func segmentIsEquatableAndMutable() {
    let start = ContinuousClock.now
    var segment = Segment(speaker: .remote, text: "Hola", startedAt: start)
    #expect(segment.isFinal == false)
    #expect(segment.endedAt == nil)
    let copy = segment
    segment.text = "Hola, ¿qué tal?"
    segment.isFinal = true
    segment.endedAt = start + .seconds(1)
    #expect(segment != copy)
    #expect(segment.id == copy.id)
  }

  @Test func appSettingsDefaults() {
    let settings = AppSettings(
      languagePair: LanguagePair(
        theirs: Locale.Language(identifier: "es"), mine: Locale.Language(identifier: "en")),
      targetApp: .chrome,
      engine: .cloud
    )
    #expect(settings.llmModel == "claude-opus-5-5")
    #expect(settings.effort == .low)
    #expect(settings.micLaneEnabled == true)
    #expect(settings.debugLatencyLog == false)
  }

  @Test func appSettingsRoundTripsThroughJSON() throws {
    var settings = AppSettings(
      languagePair: LanguagePair(
        theirs: Locale.Language(identifier: "fr"), mine: Locale.Language(identifier: "en")),
      targetApp: .zoom,
      engine: .onDevice
    )
    settings.debugLatencyLog = true
    settings.micLaneEnabled = false
    settings.effort = .high
    settings.llmModel = "claude-sonnet-5-5"
    let data = try JSONEncoder().encode(settings)
    let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
    #expect(decoded == settings)
  }

  @Test func settingsSavedBeforeEffortExistedStillLoad() throws {
    var settings = AppSettings(
      languagePair: LanguagePair(
        theirs: Locale.Language(identifier: "en"), mine: Locale.Language(identifier: "es")),
      targetApp: .chrome,
      engine: .cloud
    )
    settings.llmModel = "claude-sonnet-5-5"
    settings.debugLatencyLog = true
    var object = try #require(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
    object["effort"] = nil
    let old = try JSONDecoder().decode(
      AppSettings.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(old == settings)

    object["effort"] = "turbo"
    let unknown = try JSONDecoder().decode(
      AppSettings.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(unknown.effort == .low)
  }
}
