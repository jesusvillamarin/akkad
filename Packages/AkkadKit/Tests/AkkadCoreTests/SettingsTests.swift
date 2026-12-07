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

  /// Builds saved settings as an older build would have: with the keys changed.
  private func decode(_ settings: AppSettings, changing change: (inout [String: Any]) -> Void)
    throws -> AppSettings
  {
    var object = try #require(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
    change(&object)
    return try JSONDecoder().decode(
      AppSettings.self, from: JSONSerialization.data(withJSONObject: object))
  }

  /// The island has one mode now; settings saved with the old choice still load.
  @Test(arguments: ["notch", "floating", "something else"])
  func settingsSavedWithADisplayModeStillLoad(mode: String) throws {
    var settings = makeSettings()
    settings.llmModel = "claude-sonnet-5-5"
    settings.debugLatencyLog = true
    #expect(try decode(settings) { $0["displayMode"] = mode } == settings)
  }

  @Test func theDisplayModeIsNoLongerSaved() throws {
    _ = try decode(makeSettings()) { #expect($0["displayMode"] == nil) }
  }

  @Test func newSettingsOpenTheIslandWithParticles() {
    #expect(makeSettings().islandAnimation == .particles)
  }

  @Test(arguments: [nil, "wobble"])
  func settingsWithoutAKnownIslandAnimationLoadWithTheDefault(saved: String?) throws {
    var settings = makeSettings()
    settings.islandAnimation = .capsule
    let loaded = try decode(settings) { $0["islandAnimation"] = saved }
    #expect(loaded.islandAnimation == .particles)
    #expect(loaded.llmModel == settings.llmModel)
  }

  @Test func theIslandAnimationIsSaved() throws {
    var settings = makeSettings()
    settings.islandAnimation = .bridge
    #expect(try decode(settings) { _ in } == settings)
  }

  @Test func newSettingsAnimateTheIslandAtNormalSpeed() {
    #expect(makeSettings().islandAnimates)
    #expect(makeSettings().islandAnimationSpeed == .normal)
  }

  @Test(arguments: [nil, "warp"])
  func settingsWithoutAKnownIslandSpeedOrToggleLoadWithTheDefaults(saved: String?) throws {
    var settings = makeSettings()
    settings.islandAnimates = false
    settings.islandAnimationSpeed = .slow
    let loaded = try decode(settings) {
      $0["islandAnimates"] = saved
      $0["islandAnimationSpeed"] = saved
    }
    #expect(loaded.islandAnimates)
    #expect(loaded.islandAnimationSpeed == .normal)
    #expect(loaded.islandAnimation == settings.islandAnimation)
  }

  @Test func theIslandToggleAndSpeedAreSaved() throws {
    var settings = makeSettings()
    settings.islandAnimates = false
    settings.islandAnimationSpeed = .fast
    #expect(try decode(settings) { _ in } == settings)
  }

  @Test func speedsScaleTheDurations() {
    #expect(IslandAnimationSpeed.slow.durationScale == 1.35)
    #expect(IslandAnimationSpeed.normal.durationScale == 1)
    #expect(IslandAnimationSpeed.fast.durationScale == 0.7)
  }

  @Test func oldSettingsWithoutEffortDecode() throws {
    var settings = makeSettings()
    settings.effort = .high
    #expect(try decode(settings) { $0["effort"] = nil }.effort == .low)
  }
}
