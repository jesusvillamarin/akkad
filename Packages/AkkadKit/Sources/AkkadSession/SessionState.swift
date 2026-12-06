import AkkadAssist
import AkkadAudio
import AkkadCore
import Foundation
import Observation

/// What the session is doing, for the panel's status line.
public enum SessionStatus: Sendable, Equatable {
  case idle
  case starting
  case listening
  /// The call app is not playing audio yet (not open, or not in a call).
  case waitingForCallApp
  /// A speech-to-text connection dropped and is coming back.
  case reconnecting
  /// The capture hears only zeros: System Audio Recording is probably off for Akkad.
  case permissionNeeded
  case error(String)
}

/// One line of the conversation. Remote lines carry their translation once it arrives;
/// the user's own lines show the original only.
public struct TranscriptLine: Identifiable, Sendable, Equatable {
  public let id: UUID
  public let speaker: Speaker
  public var original: String
  /// `nil` while translating, for the user's own lines, and when translation failed.
  public var translation: String?
  /// When the line reached the transcript (the session clock): what splits the recent
  /// conversation from the older one for suggestion requests.
  public let spokenAt: ContinuousClock.Instant

  public init(
    id: UUID = UUID(), speaker: Speaker, original: String, translation: String? = nil,
    spokenAt: ContinuousClock.Instant = .now
  ) {
    self.id = id
    self.speaker = speaker
    self.original = original
    self.translation = translation
    self.spokenAt = spokenAt
  }
}

/// The big "say it for me" card: what the user said (or typed) in their language and the
/// sentence to read aloud in the other person's language.
public struct SayItCard: Sendable, Equatable {
  public var source: String
  /// `nil` while listening or translating, and when translation failed.
  public var translation: String?
  /// True while dictating or translating.
  public var isWorking: Bool
  /// Why there is nothing to read aloud, when dictation itself failed (for example the
  /// speech service could not start: "Couldn't hear that. Try again.").
  public var notice: String?

  public init(
    source: String, translation: String? = nil, isWorking: Bool, notice: String? = nil
  ) {
    self.source = source
    self.translation = translation
    self.isWorking = isWorking
    self.notice = notice
  }
}

/// Everything the panel shows. Written only on the main actor by `Session`.
@MainActor @Observable
public final class SessionState {
  /// The most recent lines kept in memory; older ones are dropped.
  public static let maxLines = 200

  public var status: SessionStatus = .idle
  /// Remote lines (original + translation per sentence) and the user's lines (original).
  public var lines: [TranscriptLine] = []
  /// What the other person is saying right now and is not a sentence yet (the grey line).
  public var pendingRemoteText = ""
  public var terms: [TermNote] = []
  public var suggestions: [ReplySuggestion] = []
  public var sayIt: SayItCard?
  /// True from the moment suggestions are requested until their stream ends (or is cancelled).
  public var isSuggesting = false
  /// Why suggestions are missing, when the assistant failed ("Check your Anthropic key").
  public var assistantNotice: String?
  /// False when there is no microphone lane (none configured, or it could not start).
  public var isMicAvailable = false
  /// How loud the other person is right now, 0…1 (smoothed; 0 when the session is stopped).
  public var remoteLevel: Float = 0
  /// How loud the user is right now, 0…1 (smoothed; 0 without a mic lane or when stopped).
  public var micLevel: Float = 0
  /// The other person's voice by band (smoothed; zero when the session is stopped).
  public var remoteBands = AudioBands.zero
  /// The user's voice by band (smoothed; zero without a mic lane or when stopped).
  public var micBands = AudioBands.zero

  public init() {}

  /// Clears `assistantNotice`: for the UI, once the notice has had its time or is stale.
  public func clearNotice() {
    if assistantNotice != nil { assistantNotice = nil }
  }
}

/// The inputs that decide `SessionStatus`, and the rule that turns them into one value.
/// Most important first: failure, then permission, then reconnecting, then waiting for the
/// call app.
struct StatusModel: Equatable {
  enum Phase: Equatable {
    case idle, starting, running
  }

  var phase: Phase = .idle
  var failure: String?
  /// Latest capture status of the remote lane, `.rebuilding` excluded (no flicker).
  var capture: CaptureStatus?
  var isRemoteReconnecting = false
  /// The mic STT run that lost its connection, if any.
  var reconnectingMicRun: Int?

  var status: SessionStatus {
    // The capture's own failure explains more than the transcription ending because of it.
    if case .failed(let message) = capture { return .error(message) }
    if let failure { return .error(failure) }
    switch phase {
    case .idle: return .idle
    case .starting: return .starting
    case .running: break
    }
    if capture == .permissionLikelyDenied { return .permissionNeeded }
    if isRemoteReconnecting || reconnectingMicRun != nil { return .reconnecting }
    if capture == .waitingForApp { return .waitingForCallApp }
    return .listening
  }
}
