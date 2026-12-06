/// What the island's animated orb is showing. One value, derived from the session state, so
/// the view only has to draw it.
public enum OrbPhase: Equatable, Sendable {
  /// The session is not running (stopped or still starting).
  case paused
  /// Running, and the other person (or nobody yet) is the one to listen to.
  case listeningThem
  /// The user is speaking: dictating a phrase, or the mic is clearly the louder side.
  case listeningMe
  /// The assistant is busy: translating a "say it for me" phrase or fetching suggestions.
  case working
  /// Something needs the user: an error, a missing permission, or a dropped connection.
  case attention

  /// The mic must be above this to count as the user speaking (room noise stays below).
  static let speechFloor: Float = 0.15

  /// Picks the phase. Most important first: attention, then paused, then the user
  /// speaking, then working, then listening to the other person (which includes waiting
  /// for the call app).
  public static func resolve(
    status: SessionStatus, isDictating: Bool, isSayItWorking: Bool, isSuggesting: Bool,
    remoteLevel: Float, micLevel: Float
  ) -> OrbPhase {
    switch status {
    case .error, .permissionNeeded, .reconnecting: return .attention
    case .idle, .starting: return .paused
    case .listening, .waitingForCallApp: break
    }
    if isDictating || (micLevel > speechFloor && micLevel > remoteLevel) { return .listeningMe }
    if isSayItWorking || isSuggesting { return .working }
    return .listeningThem
  }

  /// The level of whoever is speaking, or nil while Akkad isn't listening (nobody can be
  /// heard). What decides whether someone is talking, for the island's card: the same lane the
  /// orb follows, but not interrupted by Akkad working on a suggestion or a phrase.
  public static func voiceLevel(
    status: SessionStatus, isDictating: Bool, remoteLevel: Float, micLevel: Float
  ) -> Float? {
    switch resolve(
      status: status, isDictating: isDictating, isSayItWorking: false, isSuggesting: false,
      remoteLevel: remoteLevel, micLevel: micLevel)
    {
    case .listeningMe: micLevel
    case .listeningThem: remoteLevel
    case .paused, .working, .attention: nil
    }
  }
}
