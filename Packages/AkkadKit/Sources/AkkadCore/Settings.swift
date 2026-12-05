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

/// Where the session UI lives: tucked into the notch, or as a free-floating island.
public enum DisplayMode: String, Codable, Sendable, CaseIterable {
  case notch
  case floating
}

/// User-facing settings. Contains no secrets; API keys live in the Keychain (`SecretStore`).
public struct AppSettings: Codable, Sendable, Equatable {
  public var languagePair: LanguagePair
  public var targetApp: TargetApp
  public var engine: Engine
  public var llmModel: String
  public var effort: Effort
  public var displayMode: DisplayMode
  public var micLaneEnabled: Bool
  public var debugLatencyLog: Bool

  public init(
    languagePair: LanguagePair,
    targetApp: TargetApp,
    engine: Engine,
    llmModel: String = "claude-opus-5-5",
    effort: Effort = .low,
    displayMode: DisplayMode = .notch,
    micLaneEnabled: Bool = true,
    debugLatencyLog: Bool = false
  ) {
    self.languagePair = languagePair
    self.targetApp = targetApp
    self.engine = engine
    self.llmModel = llmModel
    self.effort = effort
    self.displayMode = displayMode
    self.micLaneEnabled = micLaneEnabled
    self.debugLatencyLog = debugLatencyLog
  }

  private enum CodingKeys: String, CodingKey {
    case languagePair, targetApp, engine, llmModel, effort, displayMode, micLaneEnabled
    case debugLatencyLog
  }

  /// Settings saved by an older build have no `effort` or `displayMode` (or carry an unknown
  /// value): they load with the default instead of being thrown away.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    languagePair = try container.decode(LanguagePair.self, forKey: .languagePair)
    targetApp = try container.decode(TargetApp.self, forKey: .targetApp)
    engine = try container.decode(Engine.self, forKey: .engine)
    llmModel = try container.decodeIfPresent(String.self, forKey: .llmModel) ?? "claude-opus-5-5"
    effort = (try? container.decodeIfPresent(Effort.self, forKey: .effort)) ?? .low
    displayMode =
      (try? container.decodeIfPresent(DisplayMode.self, forKey: .displayMode)) ?? .notch
    micLaneEnabled = try container.decodeIfPresent(Bool.self, forKey: .micLaneEnabled) ?? true
    debugLatencyLog = try container.decodeIfPresent(Bool.self, forKey: .debugLatencyLog) ?? false
  }
}
