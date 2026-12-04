import Foundation

/// User-facing settings. Contains no secrets; API keys live in the Keychain (`SecretStore`).
public struct AppSettings: Codable, Sendable, Equatable {
  public var languagePair: LanguagePair
  public var targetApp: TargetApp
  public var engine: Engine
  public var llmModel: String
  public var micLaneEnabled: Bool
  public var debugLatencyLog: Bool

  public init(
    languagePair: LanguagePair,
    targetApp: TargetApp,
    engine: Engine,
    llmModel: String = "claude-opus-5-5",
    micLaneEnabled: Bool = true,
    debugLatencyLog: Bool = false
  ) {
    self.languagePair = languagePair
    self.targetApp = targetApp
    self.engine = engine
    self.llmModel = llmModel
    self.micLaneEnabled = micLaneEnabled
    self.debugLatencyLog = debugLatencyLog
  }
}
