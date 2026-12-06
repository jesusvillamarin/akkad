/// Whether someone is speaking, from a level that wavers: speech starts as soon as the level
/// reaches `onLevel`, and ends after `holdSeconds` below `offLevel`, so the pauses inside a
/// sentence don't end it. Shared by the orb's wave and the island's card.
///
/// A pure value over any steady clock, in seconds. Levels are only published when they change,
/// so a caller that hears nothing more asks `endsAt` when to `tick`.
public struct SpeechGate: Sendable, Equatable {
  public static let onLevel: Float = 0.18
  public static let offLevel: Float = 0.12
  public static let holdSeconds = 1.5

  public private(set) var isSpeaking = false
  /// When the level last fell below `offLevel` during speech, and has stayed there.
  private var quietSince: Double?

  public init() {}

  /// When the speech ends if nothing louder arrives; nil while it can't end by itself.
  public var endsAt: Double? { quietSince.map { $0 + Self.holdSeconds } }

  /// The speaker's level from `time` on.
  public mutating func hear(_ level: Float, at time: Double) {
    tick(at: time)
    if level >= Self.onLevel {
      isSpeaking = true
      quietSince = nil
    } else if isSpeaking {
      quietSince = level >= Self.offLevel ? nil : quietSince ?? time
    }
  }

  /// Ends the speech if it has been quiet for `holdSeconds` by `time`.
  public mutating func tick(at time: Double) {
    // A hair of slack for clocks that add up frame times.
    guard let endsAt, time >= endsAt - 1e-9 else { return }
    reset()
  }

  /// Ends the speech at once.
  public mutating func reset() {
    isSpeaking = false
    quietSince = nil
  }
}
