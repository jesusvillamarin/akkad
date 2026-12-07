import AkkadCore
import AkkadSession
import AppKit
import SwiftUI

// The island's card opening out of the orb and closing back into it (design "Island open/close
// animations"). One timeline, in `IslandMotionLayer`, computes one `IslandTransitionFrame` per
// frame and feeds it, in that same frame, to the card's outline (the mask its glass and text
// are seen through) and to the orb's light, drawn over the island by `akkadOrbInMotion`. No
// SwiftUI animation moves the card or the orb meanwhile, so nothing runs on a second clock.
//
// The layer wraps the island's views without rebuilding them: each frame only its own leaves
// (the light, the card's mask, the content's fade) are drawn again, never the transcript.

/// The orb's motion, shared by the orb's own canvas (which advances it with the voice) and the
/// light of a transition (which draws it, with the particles, while the orb's canvas is hidden).
@MainActor
final class OrbAnimatorBox {
  var animator: OrbAnimator?
}

extension EnvironmentValues {
  /// The card's outline this frame while it opens or closes; nil while it rests.
  @Entry var islandOutline: IslandOutlineShape?
  /// How much of the card's content shows, 0…1.
  @Entry var islandReveal: CGFloat = 1
}

/// The card's outline as the outline shader reads it.
struct IslandOutlineShape: Equatable {
  var params: [Float]
  var cells: [Float]
}

extension IslandTransitionGeometry {
  /// The geometry of a card of `cardSize` hanging as `pose` says.
  init(cardSize: CGSize, pose: IslandPose) {
    self.init(
      cardSize: cardSize, orbInset: IslandPlacement.orbInset, shift: pose.shift,
      nearRadius: pose.isDocked ? IslandMetrics.dockedTopRadius : IslandMetrics.cornerRadius,
      farRadius: IslandMetrics.cornerRadius, growsUpward: pose.growsUpward,
      isDocked: pose.isDocked, unit: IslandMetrics.orbDiameter / 2)
  }
}

/// How often a transition ticks: every vsync up to about 80 Hz, every other one above (never
/// 120). A fixed 1/60 s would land on every second vsync of a 75 Hz monitor, 37.5 fps. The
/// slowest screen sets it, so the island's own screen is never ticked slower than it refreshes.
enum IslandFrameRate {
  static var transitionInterval: Double {
    let rates = NSScreen.screens.map { screen -> Double in
      let fps = Double(max(screen.maximumFramesPerSecond, 30))
      return fps / (fps / 80).rounded(.up)
    }
    // A little under the period, so a tick that lands a hair early is not put off a vsync.
    return 0.9 / (rates.min() ?? 60)
  }
}

/// The clock: while `transition` runs, one frame per tick for the card's outline, the content's
/// fade and the orb's light. Applied to the island's root, hung from `edge`.
struct IslandMotionLayer: ViewModifier {
  let transition: IslandTransition?
  let geometry: IslandTransitionGeometry
  let orb: OrbAnimatorBox
  /// The island's edge the orb hangs from: its top, or its bottom when it grew upward.
  let edge: VerticalAlignment

  @State private var renderer = IslandMotionRenderer()

  func body(content: Content) -> some View {
    // Paused at rest: no tick, no frame, nothing drawn.
    TimelineView(
      .animation(minimumInterval: IslandFrameRate.transitionInterval, paused: transition == nil)
    ) { context in
      let frame = transition.map {
        renderer.frame($0, at: context.date, geometry: geometry, orb: orb)
      }
      content
        .environment(\.islandOutline, frame.map { _ in renderer.outline })
        .environment(\.islandReveal, frame.map { CGFloat($0.content) } ?? 1)
        .overlay(alignment: Alignment(horizontal: .center, vertical: edge)) {
          if let frame, let transition, transition.style != .fade {
            light(frame, transition)
          }
        }
    }
  }

  /// The orb's light on a canvas over the island, placed from the resting orb's centre.
  private func light(_ frame: IslandTransitionFrame, _ transition: IslandTransition) -> some View {
    let rect = renderer.canvas
    let inset = IslandPlacement.orbInset
    return Rectangle()
      .fill(.white)
      .colorEffect(
        ShaderLibrary.akkadOrbInMotion(
          .floatArray(renderer.lightParameters), .floatArray(renderer.lights))
      )
      .frame(width: rect.width, height: rect.height)
      .offset(x: rect.midX, y: edge == .top ? inset + rect.minY : rect.maxY - inset)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
}

/// Holds what one transition needs between frames: the particle field for its card, the drops'
/// clock when it began, and the shader buffers, reused frame after frame.
@MainActor
final class IslandMotionRenderer {
  private var field: IslandParticleField?
  /// What the canvas was sized for: the transition and its card.
  private var canvasFor: (began: Double, geometry: IslandTransitionGeometry)?
  /// The last frame drawn, and the transition it belongs to: a turn blends out of it.
  private var shown: (began: Double, frame: IslandTransitionFrame)?
  /// The frame shown when the transition being drawn turned from the one before.
  private var turnedFrom: IslandTransitionFrame?
  private var usesField = false
  /// The light's canvas, in the island's coordinates.
  private(set) var canvas = CGRect.zero
  private(set) var lightParameters: [Float] = []
  private(set) var outline = IslandOutlineShape(params: [], cells: [])
  /// The particles' lights of the last frame.
  var lights: [Float] { usesField ? field?.lights ?? [] : [] }

  /// The resting orb's canvas half-size and the circle it is clipped to, in orb radii.
  private static let restExtent = Float(OrbView.canvasScale)
  private static let restClipClosed = Float(OrbView.canvasScale * (1 - 2 * OrbView.restingClip))
  /// How far the light may reach past the orb: the burst's sparks for Particles, the swell and
  /// glow for the others.
  private static func lightRoom(_ style: IslandTransition.Style) -> CGFloat {
    style == .particles ? 120 : 100
  }

  func frame(
    _ transition: IslandTransition, at date: Date, geometry: IslandTransitionGeometry,
    orb: OrbAnimatorBox
  ) -> IslandTransitionFrame {
    let time = date.timeIntervalSinceReferenceDate
    let animator = orb.animator
    let morph = (animator?.motion ?? OrbMotion()).morph
    usesField = transition.style == .particles
    let isNew = shown?.began != transition.began
    if isNew {
      // A turn carries on from what is on screen; a fresh start has nothing to carry.
      turnedFrom = transition.turned ? shown?.frame : nil
    }
    if usesField {
      if field?.geometry != geometry { field = IslandParticleField(geometry: geometry) }
      field?.prepare(
        began: transition.began, drift: morph.drift, turned: transition.turned && turnedFrom != nil,
        opening: transition.opens)
    }
    if canvasFor?.began != transition.began || canvasFor?.geometry != geometry {
      canvasFor = (transition.began, geometry)
      canvas = Self.canvas(transition.style, geometry)
    }
    let frame = IslandTransitionFrame.make(
      transition, at: time, geometry: geometry, drift: morph.drift,
      field: usesField ? field : nil, from: turnedFrom)
    shown = (transition.began, frame)
    animator?.motion.driftBoost = frame.driftBoost
    let position = transition.position(at: time)
    let showsOpenEnd = transition.opens == (position > transition.duration / 2)
    lightParameters = Self.lightParameters(
      morph: morph, frame: frame, geometry: geometry, canvas: canvas,
      restClip: showsOpenEnd ? Self.restExtent : Self.restClipClosed)
    outline = Self.outline(frame, geometry: geometry, field: usesField ? field : nil)
    return frame
  }

  private static func canvas(_ style: IslandTransition.Style, _ geometry: IslandTransitionGeometry)
    -> CGRect
  {
    let room = lightRoom(style)
    let resting = CGRect(x: -room, y: -room, width: 2 * room, height: 2 * room)
    var canvas = resting.union(resting.offsetBy(dx: geometry.shift, dy: 0))
    if style == .particles { canvas = canvas.union(geometry.card.insetBy(dx: -12, dy: -12)) }
    return canvas.integral
  }

  private static func lightParameters(
    morph: OrbMorph, frame: IslandTransitionFrame, geometry: IslandTransitionGeometry,
    canvas: CGRect, restClip: Float
  ) -> [Float] {
    var morph = morph
    // The transition owns the drops' shape: the orb's own wave, line or gather gives way while
    // it runs (its colours and brightness stay), and comes back as it ends.
    let own = 1 - frame.ownsDrops
    morph.gather = max(morph.gather * own, frame.gather)
    morph.stretch *= own
    morph.open *= own
    morph.glint *= own
    var parameters = morph.shaderParameters(
      extent: Double(OrbView.canvasScale), halo: OrbCanvas.halo)
    parameters += [
      Float(frame.orbOffset - canvas.minX), Float(-canvas.minY), Float(geometry.unit),
      Float(frame.reach), Float(frame.boil), Float(frame.boilClock), Float(frame.shrink),
      Float(frame.swell), Float(frame.tremble), Float(frame.burst), Float(frame.gain),
      Float(frame.sparkRadius), Float(frame.sparkAlpha), Float(geometry.edge), restExtent,
      restClip, Float(frame.particleGain),
    ]
    return parameters
  }

  /// The outline in the card's own coordinates, as `islandOutline` reads it.
  private static func outline(
    _ frame: IslandTransitionFrame, geometry: IslandTransitionGeometry,
    field: IslandParticleField?
  ) -> IslandOutlineShape {
    let origin = geometry.card.origin
    var params = [Float](repeating: 0, count: 20)
    params[1] = Float(frame.glass)
    params[2] = geometry.growsUpward ? 0 : 1
    func box(_ rect: CGRect, near: CGFloat, far: CGFloat) {
      params[3] = Float(rect.minX - origin.x)
      params[4] = Float(rect.minY - origin.y)
      params[5] = Float(rect.maxX - origin.x)
      params[6] = Float(rect.maxY - origin.y)
      params[7] = Float(near)
      params[8] = Float(far)
    }
    switch frame.outline {
    case .box(let rect, let near, let far):
      params[0] = 0
      box(rect, near: near, far: far)
    case .bridge(let orb, let radius, let rect, let near, let far, let drop, let neck):
      params[0] = 1
      box(rect, near: near, far: far)
      params[9] = Float(orb.x - origin.x)
      params[10] = Float(orb.y - origin.y)
      params[11] = Float(radius)
      params[12] = Float(neck)
      params[18] = Float(drop.x - origin.x)
      params[19] = Float(drop.y - origin.y)
    case .cells(let gooey):
      guard let field else { break }
      params[0] = 2
      params[13] = Float(field.columns)
      params[14] = Float(field.rows)
      params[15] = Float(field.cellSize.width)
      params[16] = Float(field.cellSize.height)
      params[17] = Float(gooey)
      return IslandOutlineShape(params: params, cells: field.cells)
    }
    return IslandOutlineShape(params: params, cells: [])
  }
}

/// The card seen through its outline while it opens or closes. At rest the mask is a plain
/// rectangle (the card is cut to its own shape already).
struct IslandCardOutline: ViewModifier {
  @Environment(\.islandOutline) private var outline

  func body(content: Content) -> some View {
    content.mask {
      if let outline {
        Rectangle()
          .fill(.white)
          .colorEffect(
            ShaderLibrary.islandOutline(.floatArray(outline.params), .floatArray(outline.cells)))
      } else {
        Rectangle()
      }
    }
  }
}

/// What is written on the card shows once its shape is nearly whole, with a little blur, and
/// goes before the shape shrinks.
struct IslandRevealFade: ViewModifier {
  @Environment(\.islandReveal) private var reveal

  func body(content: Content) -> some View {
    let shown = reveal * reveal * (3 - 2 * reveal)
    content
      .opacity(shown)
      .blur(radius: shown < 1 ? 6 * (1 - shown) : 0)
  }
}
