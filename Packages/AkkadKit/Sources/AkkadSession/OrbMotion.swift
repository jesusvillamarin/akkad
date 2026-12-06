import Foundation

/// One frame of the orb, as numbers for its shader. The orb has two pictures: a few glowing
/// drops (at rest, thinking, needing attention) and a glowing wave (while someone speaks).
/// Between them it morphs through two shared poses: one gathered drop, and a thin bright
/// line. Lengths are in units of the orb's radius.
public struct OrbMorph: Sendable, Equatable {
  /// Half the length of the line the gathered drop stretches into.
  public static let lineHalfLength = 1.05
  /// The radius of the gathered drop.
  public static let dropRadius = 0.36

  /// Seconds of the drops' slow orbit (a clock: only differences matter).
  public var drift = 0.0
  /// The wave's phase clock, running faster with a louder voice.
  public var wave = 0.0
  /// 0: the drops apart; 1: gathered into one drop at `anchor`.
  public var gather = 0.0
  /// Where the gathered drop (or the line's centre) sits on the horizontal axis.
  public var anchor = 0.0
  /// 0: the gathered drop is round; 1: stretched into the thin line.
  public var stretch = 0.0
  /// 0: the line is flat; 1: open into the live wave.
  public var open = 0.0
  /// A highlight's place along the line: 0 at the far (left) end, 1 at the near (right) end.
  public var sweep = 0.0
  /// The highlight's strength.
  public var glint = 0.0
  /// The speaker's voice, eased: its level and bands, 0…1.
  public var level = 0.0
  public var low = 0.0
  public var mid = 0.0
  public var high = 0.0
  /// The wave's colours: 0 is the other person's (a cool rainbow), 1 the user's (warm).
  public var tint = 0.0
  /// How much the drops are amber (something needs the user).
  public var attention = 0.0
  /// How much the drops are thinking (bright, gathering and bursting).
  public var working = 0.0
  /// How much the orb is dimmed (the session is paused).
  public var dim = 0.0
  /// Attention's slow breath, 0…1.
  public var pulse = 0.0

  /// The shader's `params`, in the order of `OrbParam` in `Orb.metal`. `extent` is the
  /// canvas's half-size in orb radii (room for the glow) and `halo` the dark halo's strength.
  public func shaderParameters(extent: Double, halo: Double) -> [Float] {
    [
      extent, drift, wave, gather, anchor, stretch, open, sweep, glint, level, low, mid, high,
      tint, attention, working, dim, pulse, halo, Self.lineHalfLength,
      Self.dropRadius,
    ].map { Float($0) }
  }
}

/// Drives `OrbMorph` from the session: which picture to show, the morphs between them, and
/// the clocks. A pure value advanced once per frame by the elapsed time, so it is tested
/// without a display.
///
/// **Speaking.** `OrbPhase` alone can't say whether someone is speaking (it reads "listening"
/// through silence), so the speaker's lane level decides, with hysteresis: speech starts when
/// the level reaches `speechOnLevel`, and ends after `holdSeconds` below `speechOffLevel` (the
/// level meter's own release adds a fraction of a second before that). A shorter pause only
/// flattens the wave, because the wave follows the level. Leaving the listening phases
/// (working, attention, paused) ends speech at once. The speaker is latched: the wave keeps
/// the colour of whoever spoke last through the hold.
///
/// **Morphs.** Two tracks, each reversible, meeting only at shared poses. `entry` (0.5 s):
/// the drops gather into one, it stretches into the line, the line opens into the wave.
/// `exit` (1 s), only from the full wave: it flattens into the line, a highlight runs to the
/// line's right end and the light drains into a spot there, and the drops bloom from the
/// spot back to the centre. Speech during the exit runs it backwards to the wave; the end of
/// speech during an unfinished entry runs the entry backwards to the drops.
///
/// **Clocks** accumulate rates (no clock is ever derived from absolute time), so a change of
/// speed never jumps the picture, and each step is clamped to `maximumStep`, so a timeline
/// that resumes after a pause moves on smoothly.
public struct OrbMotion: Sendable {
  public enum Speaker: Sendable, Equatable { case them, me }

  public static let speechOnLevel = SpeechGate.onLevel
  public static let speechOffLevel = SpeechGate.offLevel
  public static let holdSeconds = SpeechGate.holdSeconds
  public static let entrySeconds = 0.5
  public static let exitSeconds = 1.0
  /// How long the drops take to merge into the bubble, or to bloom out of it.
  public static let bubbleSeconds = 0.25
  /// How long a phase's colour and weight take to fade in or out.
  public static let fadeSeconds = 0.4
  /// How long the wave's colours take to cross from one speaker to the other.
  public static let tintSeconds = 0.3
  /// One loop of thinking: the drops gather into one bright drop and burst out again.
  public static let thinkingSeconds = 2.7
  /// Attention's breath.
  public static let breathSeconds = 1.8
  /// The longest step one frame may take.
  public static let maximumStep = 0.1
  /// The voice's easing time constant: smooths the meter's ~20 updates a second.
  static let voiceSeconds = 0.08

  public var isSpeaking: Bool { gate.isSpeaking }
  /// Set while the island opens or closes its card from the orb: the drops merge into one
  /// bubble (the card grows out of it, or shrinks into it) and bloom again when released.
  public var holdsGathered = false
  public private(set) var speaker = Speaker.them
  private(set) var entry = 0.0
  private(set) var exit = 0.0
  private var gate = SpeechGate()
  /// The gate's clock: the frames' steps added up.
  /// The drops' clock over real time: slower than this and a resting orb reads as still.
  static let driftRate = 1.8

  private var speechClock = 0.0
  private var tint = 0.0
  private var working = 0.0
  private var attention = 0.0
  private var paused = 0.0
  private var bubble = 0.0
  private var drift = 0.0
  private var wave = 0.0
  private var thinking = 0.0
  private var breath = 0.0
  private var voice = (level: 0.0, low: 0.0, mid: 0.0, high: 0.0)
  private var isFading = false

  /// Starts settled in `phase`: its colours at full weight, the drops at rest.
  public init(phase: OrbPhase = .paused) {
    working = phase == .working ? 1 : 0
    attention = phase == .attention ? 1 : 0
    paused = phase == .paused ? 1 : 0
    speaker = phase == .listeningMe ? .me : .them
    tint = speaker == .me ? 1 : 0
  }

  /// A still frame for Reduce Motion: the phase's picture with nothing moving (no voice, no
  /// wave; thinking shows its one gathered drop).
  public static func still(_ phase: OrbPhase) -> OrbMotion {
    var motion = OrbMotion(phase: phase)
    // A fixed moment of the drops' slow turn.
    motion.drift = 7.3
    motion.thinking = thinkingSeconds * 0.52
    motion.breath = breathSeconds / 4
    return motion
  }

  /// A morph, a fade or a wave is on screen: draw at the display's rate (else ~30 fps).
  public var needsFullFrameRate: Bool {
    entry > 0 || exit > 0 || isSpeaking || isFading || working > 0
      || bubble != (holdsGathered ? 1 : 0)
  }

  /// Moves on by `seconds` (clamped to `maximumStep`) with the session's latest values.
  public mutating func advance(
    by seconds: Double, phase: OrbPhase, remote: LaneLevels, mic: LaneLevels
  ) {
    let step = min(max(seconds, 0), Self.maximumStep)
    updateSpeech(step: step, phase: phase, remote: remote, mic: mic)
    updateTracks(step: step)

    let fade = step / Self.fadeSeconds
    let targets = (
      working: phase == .working ? 1.0 : 0, attention: phase == .attention ? 1.0 : 0,
      paused: phase == .paused ? 1.0 : 0
    )
    working = Self.approach(working, targets.working, by: fade)
    attention = Self.approach(attention, targets.attention, by: fade)
    paused = Self.approach(paused, targets.paused, by: fade)
    tint = Self.approach(tint, speaker == .me ? 1 : 0, by: step / Self.tintSeconds)
    bubble = Self.approach(bubble, holdsGathered ? 1 : 0, by: step / Self.bubbleSeconds)
    isFading =
      working != targets.working || attention != targets.attention
      || paused != targets.paused || tint != (speaker == .me ? 1 : 0)

    // The speaker's voice, eased; nothing outside the listening phases.
    let lane = speaker == .me ? mic : remote
    let isListening = phase == .listeningThem || phase == .listeningMe
    let target = isListening ? lane : .zero
    let ease = 1 - exp(-step / Self.voiceSeconds)
    voice.level += (Double(target.level) - voice.level) * ease
    voice.low += (Double(target.bands.low) - voice.low) * ease
    voice.mid += (Double(target.bands.mid) - voice.mid) * ease
    voice.high += (Double(target.bands.high) - voice.high) * ease

    // Rates: the drops drift, paused or not, a little slower when calling for attention; the
    // wave runs faster with the voice. Thinking restarts its loop each time it begins.
    drift += step * Self.driftRate * (1 - 0.3 * attention)
    wave += step * (1 + 2 * voice.level)
    thinking = working > 0 ? thinking + step : 0
    breath += step
  }

  public var morph: OrbMorph {
    var morph = OrbMorph()
    morph.drift = drift
    morph.wave = wave
    var gather: Double
    if exit > 0 {
      morph.open = 1 - Self.smooth(0, 0.3, exit)
      morph.glint = Self.smooth(0.12, 0.3, exit) * (1 - Self.smooth(0.55, 0.75, exit))
      morph.sweep = Self.smooth(0.18, 0.5, exit)
      morph.stretch = 1 - Self.smooth(0.38, 0.62, exit)
      gather = 1 - Self.smooth(0.62, 1, exit)
      // The line drains toward its right end (which stays put), then the drops drift from
      // that spot back to the centre as they bloom.
      let halfLength = Self.mix(OrbMorph.dropRadius, OrbMorph.lineHalfLength, morph.stretch)
      morph.anchor = (OrbMorph.lineHalfLength - halfLength) * gather
    } else {
      gather = Self.smooth(0, 0.36, entry)
      morph.stretch = Self.smooth(0.28, 0.66, entry)
      morph.open = Self.smooth(0.62, 1, entry)
    }
    morph.gather = max(gather, Self.thinkingGather(thinking) * working, Self.smooth(0, 1, bubble))
    morph.level = voice.level
    morph.low = voice.low
    morph.mid = voice.mid
    morph.high = voice.high
    morph.tint = tint
    morph.attention = attention
    morph.working = working
    morph.dim = paused
    morph.pulse = 0.5 - 0.5 * cos(2 * Double.pi * breath / Self.breathSeconds)
    return morph
  }

  // MARK: Steps

  private mutating func updateSpeech(
    step: Double, phase: OrbPhase, remote: LaneLevels, mic: LaneLevels
  ) {
    guard phase == .listeningThem || phase == .listeningMe else {
      gate.reset()
      return
    }
    let level = phase == .listeningMe ? mic.level : remote.level
    if level >= Self.speechOnLevel { speaker = phase == .listeningMe ? .me : .them }
    // This frame's level holds for the whole step.
    gate.hear(level, at: speechClock)
    speechClock += step
    gate.tick(at: speechClock)
  }

  private mutating func updateTracks(step: Double) {
    if isSpeaking {
      if exit > 0 {
        exit = Self.approach(exit, 0, by: step / Self.entrySeconds)
      } else {
        entry = Self.approach(entry, 1, by: step / Self.entrySeconds)
      }
    } else if entry < 1 {
      entry = Self.approach(entry, 0, by: step / Self.entrySeconds)
    } else {
      exit = Self.approach(exit, 1, by: step / Self.exitSeconds)
      if exit == 1 {
        entry = 0
        exit = 0
      }
    }
  }

  // MARK: Curves

  /// Thinking's loop, 0…1: gather (0–42 %), hold the bright drop, burst (62–78 %), rest.
  private static func thinkingGather(_ seconds: Double) -> Double {
    let loop = seconds / thinkingSeconds
    let phase = loop - loop.rounded(.down)
    return smooth(0, 0.42, phase) * (1 - smooth(0.62, 0.78, phase))
  }

  /// Moves `value` toward `target` by at most `amount`, landing on it exactly (within a
  /// rounding error), so a finished morph reads exactly 0 or 1.
  private static func approach(_ value: Double, _ target: Double, by amount: Double) -> Double {
    let next = value < target ? min(value + amount, target) : max(value - amount, target)
    return abs(next - target) < 1e-6 ? target : next
  }

  private static func smooth(_ edge0: Double, _ edge1: Double, _ value: Double) -> Double {
    let x = min(max((value - edge0) / (edge1 - edge0), 0), 1)
    return x * x * (3 - 2 * x)
  }

  private static func mix(_ a: Double, _ b: Double, _ amount: Double) -> Double {
    a + (b - a) * amount
  }
}
