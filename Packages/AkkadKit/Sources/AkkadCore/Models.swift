import Foundation

/// Who is talking: the remote participant (captured from the call) or the local user (mic).
public enum Speaker: Sendable, Equatable, Hashable {
  case remote
  case me
}

/// The two languages of a conversation.
public struct LanguagePair: Sendable, Hashable, Codable {
  /// The language the other participant speaks.
  public var theirs: Locale.Language
  /// The language the local user speaks.
  public var mine: Locale.Language

  public init(theirs: Locale.Language, mine: Locale.Language) {
    self.theirs = theirs
    self.mine = mine
  }
}

/// A piece of transcribed speech. Starts as a partial (`isFinal == false`) and is updated in
/// place until the recognizer commits it.
public struct Segment: Sendable, Identifiable, Equatable {
  public let id: UUID
  public let speaker: Speaker
  public var text: String
  public var isFinal: Bool
  public let startedAt: ContinuousClock.Instant
  public var endedAt: ContinuousClock.Instant?

  public init(
    id: UUID = UUID(),
    speaker: Speaker,
    text: String,
    isFinal: Bool = false,
    startedAt: ContinuousClock.Instant,
    endedAt: ContinuousClock.Instant? = nil
  ) {
    self.id = id
    self.speaker = speaker
    self.text = text
    self.isFinal = isFinal
    self.startedAt = startedAt
    self.endedAt = endedAt
  }
}

/// Apps whose audio Akkad can tap. Only Chrome is verified end to end in M1.
public enum TargetApp: String, CaseIterable, Codable, Sendable {
  case chrome, arc, brave, edge, safari, zoom, teams, slack, facetime

  /// Bundle ID prefixes of the app and the helper processes that actually emit its audio.
  /// A process belongs to the app when its bundle ID starts with one of these.
  public var bundleIDPrefixes: [String] {
    switch self {
    case .chrome: ["com.google.Chrome"]
    case .arc: ["company.thebrowser.Browser"]
    case .brave: ["com.brave.Browser"]
    case .edge: ["com.microsoft.edgemac"]
    case .safari: ["com.apple.Safari", "com.apple.WebKit.GPU"]
    case .zoom: ["us.zoom.xos"]
    case .teams: ["com.microsoft.teams2"]
    case .slack: ["com.tinyspeck.slackmacgap"]
    case .facetime: ["com.apple.FaceTime", "com.apple.avconferenced"]
    }
  }

  /// Whether capture from this app has been verified on real calls. Only Chrome in M1.
  public var isVerified: Bool { self == .chrome }
}

/// Which speech/translation stack to use.
public enum Engine: String, Codable, Sendable {
  case cloud
  case onDevice
}
