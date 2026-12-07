import Foundation

/// How hard Claude thinks before answering (`output_config.effort`). Lower is faster: reply
/// suggestions are live, so the default is `low`.
public enum Effort: String, Codable, CaseIterable, Sendable, Comparable {
  case low
  case medium
  case high
  case xhigh
  case max

  public static func < (lhs: Effort, rhs: Effort) -> Bool {
    allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
  }
}

/// How the island's card opens out of the orb and closes back into it (design "Island
/// open/close animations").
public enum IslandAnimation: String, Codable, CaseIterable, Sendable {
  /// The card grows evenly out of the orb; closing, the orb swallows it with a small swell.
  case drop
  /// The card widens into a capsule, then drops down into its full height.
  case capsule
  /// A drop drips from the orb, joined to it by a liquid neck, and spreads into the card.
  case bridge
  /// The drops boil and bud particles that fly out and build the card.
  case particles
}

/// How fast the island's open and close play, from the user's Settings.
public enum IslandAnimationSpeed: String, Codable, CaseIterable, Sendable {
  case slow
  case normal
  case fast

  /// What every choreography's length is multiplied by.
  public var durationScale: Double {
    switch self {
    case .slow: 1.35
    case .normal: 1
    case .fast: 0.7
    }
  }
}

/// User-facing settings. Contains no secrets; API keys live in the Keychain (`SecretStore`).
public struct AppSettings: Codable, Sendable, Equatable {
  public var languagePair: LanguagePair
  public var targetApp: TargetApp
  public var engine: Engine
  public var llmModel: String
  public var effort: Effort
  public var micLaneEnabled: Bool
  public var debugLatencyLog: Bool
  public var islandAnimation: IslandAnimation
  /// Off: the card crossfades in and out instead (as with Reduce Motion).
  public var islandAnimates: Bool
  public var islandAnimationSpeed: IslandAnimationSpeed

  public init(
    languagePair: LanguagePair,
    targetApp: TargetApp,
    engine: Engine,
    llmModel: String = "claude-opus-5-5",
    effort: Effort = .low,
    micLaneEnabled: Bool = true,
    debugLatencyLog: Bool = false,
    islandAnimation: IslandAnimation = .particles,
    islandAnimates: Bool = true,
    islandAnimationSpeed: IslandAnimationSpeed = .normal
  ) {
    self.languagePair = languagePair
    self.targetApp = targetApp
    self.engine = engine
    self.llmModel = llmModel
    self.effort = effort
    self.micLaneEnabled = micLaneEnabled
    self.debugLatencyLog = debugLatencyLog
    self.islandAnimation = islandAnimation
    self.islandAnimates = islandAnimates
    self.islandAnimationSpeed = islandAnimationSpeed
  }

  private enum CodingKeys: String, CodingKey {
    case languagePair, targetApp, engine, llmModel, effort, micLaneEnabled, debugLatencyLog
    case islandAnimation, islandAnimates, islandAnimationSpeed
  }

  /// Settings saved by an older build have no `effort` or island animation settings (or carry
  /// an unknown value): they load with the default instead of being thrown away. Keys no longer used, such as the old
  /// `displayMode`, are ignored.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    languagePair = try container.decode(LanguagePair.self, forKey: .languagePair)
    targetApp = try container.decode(TargetApp.self, forKey: .targetApp)
    engine = try container.decode(Engine.self, forKey: .engine)
    llmModel = try container.decodeIfPresent(String.self, forKey: .llmModel) ?? "claude-opus-5-5"
    effort = (try? container.decodeIfPresent(Effort.self, forKey: .effort)) ?? .low
    micLaneEnabled = try container.decodeIfPresent(Bool.self, forKey: .micLaneEnabled) ?? true
    debugLatencyLog = try container.decodeIfPresent(Bool.self, forKey: .debugLatencyLog) ?? false
    islandAnimation =
      (try? container.decodeIfPresent(IslandAnimation.self, forKey: .islandAnimation))
      ?? .particles
    islandAnimates = (try? container.decodeIfPresent(Bool.self, forKey: .islandAnimates)) ?? true
    islandAnimationSpeed =
      (try? container.decodeIfPresent(IslandAnimationSpeed.self, forKey: .islandAnimationSpeed))
      ?? .normal
  }
}
