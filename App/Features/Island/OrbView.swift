import AkkadCore
import AkkadSession
import SwiftUI

/// The island's orb: light with no backing. A few soft glowing drops orbit slowly at rest,
/// gather into one bright drop and burst out again while Akkad works, and turn amber when
/// something needs the user. When someone speaks they gather, stretch into a thin line, and the
/// line opens into a glowing wave of a few coloured strands (a cool spectrum for the other
/// person, a warm one for the user) that follows the voice's level and bands. After a quiet
/// spell the wave flattens, its light runs into one end and the drops bloom back from there.
///
/// One shader (`Orb.metal`) draws every state; `OrbMotion` decides, frame by frame, what it
/// draws. The orb has no disc behind it: the light's own brightness is its alpha, over a faint
/// dark halo that keeps it legible on a white page.
///
/// Cheap by design: a single pass over a square of about 118 pt. The timeline runs at about
/// 30 fps at rest (20 with no session, where the orb still floats) and 60 only while morphing,
/// thinking or showing a wave (never at a ProMotion display's 120: the main actor also handles
/// the transcript). Under Reduce Motion it is a still frame of the phase.
struct OrbView: View {
  let phase: OrbPhase
  /// The other person's level and bands (already smoothed by the session).
  let remote: LaneLevels
  /// The user's level and bands.
  let mic: LaneLevels
  /// The orb's size in the layout. Its light is drawn on a larger square around it
  /// (`canvasScale`), so the glow has room.
  var diameter: CGFloat = IslandMetrics.orbDiameter
  /// Whether the orb's circle takes clicks by itself, having nothing behind it that does.
  var takesClicks = true
  /// Shares the orb's motion with the island's open/close light (`IslandMotionLayer`).
  var shared: OrbAnimatorBox?
  /// The card is opening or closing: the transition's light draws the orb meanwhile (from the
  /// same motion), so this canvas only keeps the motion going, unseen.
  var isInTransition = false

  /// The drawn square's side over `diameter`. The wave's tips reach just past the orb's circle
  /// and their glow further: less room than this dims them.
  static let canvasScale = IslandPlacement.orbLightScale
  /// How far inside the drawn square, over `diameter`, the resting orb is clipped: past the
  /// drops and their glow.
  static let restingClip: CGFloat = 0.07

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    Color.clear
      .frame(width: diameter, height: diameter)
      .overlay {
        let side = diameter * Self.canvasScale
        Group {
          if reduceMotion {
            OrbCanvas(morph: OrbMotion.still(phase).morph, side: side)
          } else {
            OrbAnimatedCanvas(
              phase: phase, remote: remote, mic: mic, isInTransition: isInTransition,
              shared: shared, side: side
            )
            .opacity(isInTransition ? 0 : 1)
          }
        }
        .frame(width: side, height: side)
        // Clicks are taken by a circle around the light, not by its square's corners; alone,
        // a little inside the square, so less of what is underneath is covered.
        .clipShape(Circle().inset(by: takesClicks ? diameter * Self.restingClip : 0))
        // A click only reaches the island where something drawn accepts hits: a view marked
        // otherwise lets it through to the window below, whatever its alpha. At rest this
        // square is all there is to click and drag.
        .allowsHitTesting(takesClicks)
      }
      .accessibilityElement()
      .accessibilityLabel(phase.accessibilityLabel)
  }
}

// MARK: Animation

/// Holds the orb's motion between frames. Deliberately not observed: the timeline reads it
/// every tick, and `onChange(of:)` advances it, so a frame never invalidates the view.
@MainActor
final class OrbAnimator {
  var motion: OrbMotion
  private var lastDate: Date?

  init(phase: OrbPhase) {
    motion = OrbMotion(phase: phase)
  }

  /// Moves on to `date` (the first frame after a pause takes one short step: `OrbMotion`
  /// clamps it).
  func advance(to date: Date, phase: OrbPhase, remote: LaneLevels, mic: LaneLevels) {
    let seconds = lastDate.map { date.timeIntervalSince($0) } ?? 0
    lastDate = date
    motion.advance(by: seconds, phase: phase, remote: remote, mic: mic)
  }
}

/// The orb driven by a timeline. Its pace is real state, so the view re-evaluates (and the
/// timeline changes pace or stops) as soon as the motion settles or wakes.
private struct OrbAnimatedCanvas: View {
  let phase: OrbPhase
  let remote: LaneLevels
  let mic: LaneLevels
  let isInTransition: Bool
  let side: CGFloat
  let shared: OrbAnimatorBox?

  @State private var own: OrbAnimator
  @State private var needsFullFrameRate = false

  init(
    phase: OrbPhase, remote: LaneLevels, mic: LaneLevels, isInTransition: Bool,
    shared: OrbAnimatorBox?, side: CGFloat
  ) {
    self.phase = phase
    self.remote = remote
    self.mic = mic
    self.isInTransition = isInTransition
    self.shared = shared
    self.side = side
    _own = State(initialValue: OrbAnimator(phase: phase))
    if let shared, shared.animator == nil { shared.animator = OrbAnimator(phase: phase) }
  }

  /// The shared motion, or this canvas's own.
  private var animator: OrbAnimator { shared?.animator ?? own }

  var body: some View {
    // The drops never stop: with no session the orb floats, at a slower frame rate.
    let restingInterval = phase == .paused ? 1.0 / 20 : 1.0 / 30
    // In a transition it keeps step with the island's clock (`IslandFrameRate`).
    let fullInterval = isInTransition ? IslandFrameRate.transitionInterval : 1.0 / 60
    TimelineView(.animation(minimumInterval: needsFullFrameRate ? fullInterval : restingInterval)) {
      context in
      OrbCanvas(morph: animator.motion.morph, side: side)
        .onChange(of: context.date) { _, date in
          let animator = animator
          animator.motion.isInTransition = isInTransition
          if !isInTransition { animator.motion.driftBoost = 0 }
          animator.advance(to: date, phase: phase, remote: remote, mic: mic)
          let motion = animator.motion
          if needsFullFrameRate != motion.needsFullFrameRate {
            needsFullFrameRate = motion.needsFullFrameRate
          }
        }
    }
    // A new phase fades in: draw it smoothly from its first frame.
    .onChange(of: phase) { needsFullFrameRate = true }
    .onChange(of: isInTransition) { needsFullFrameRate = true }
  }
}

// MARK: Drawing

/// One frame of the orb: the shader over a square of side `side`.
struct OrbCanvas: View {
  /// The dark halo's strength: an outline on a white page, invisible on a dark one.
  static let halo = 0.22
  let morph: OrbMorph
  let side: CGFloat

  var body: some View {
    let parameters = morph.shaderParameters(extent: Double(OrbView.canvasScale), halo: Self.halo)
    Rectangle()
      .fill(.white)
      .colorEffect(ShaderLibrary.akkadOrb(.float2(side, side), .floatArray(parameters)))
  }
}

// MARK: Phase details

extension OrbPhase {
  fileprivate var accessibilityLabel: String {
    switch self {
    case .paused: String(localized: "Paused")
    case .listeningThem: String(localized: "Listening")
    case .listeningMe: String(localized: "Hearing you")
    case .working: String(localized: "Working")
    case .attention: String(localized: "Needs attention")
    }
  }
}

// MARK: Previews

private struct OrbPreviewRow: View {
  let phase: OrbPhase
  let voice: LaneLevels

  var body: some View {
    HStack(spacing: 0) {
      ForEach([Color.black, .white], id: \.self) { background in
        VStack(spacing: 16) {
          OrbView(phase: phase, remote: voice, mic: voice, diameter: 96)
          OrbView(phase: phase, remote: voice, mic: voice)
        }
        .padding(32)
        .background(background)
      }
    }
  }
}

private let previewVoice = LaneLevels(
  level: 0.7, bands: AudioBands(low: 0.6, mid: 0.7, high: 0.4))

#Preview("Paused") { OrbPreviewRow(phase: .paused, voice: .zero) }
#Preview("Listening, silence") { OrbPreviewRow(phase: .listeningThem, voice: .zero) }
#Preview("Listening (them)") { OrbPreviewRow(phase: .listeningThem, voice: previewVoice) }
#Preview("Listening (me)") { OrbPreviewRow(phase: .listeningMe, voice: previewVoice) }
#Preview("Working") { OrbPreviewRow(phase: .working, voice: .zero) }
#Preview("Attention") { OrbPreviewRow(phase: .attention, voice: .zero) }
