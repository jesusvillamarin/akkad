import AkkadSession
import SwiftUI

/// The island's orb (design "Orb states"): a small glass sphere with topographic contour lines
/// that ripple with the voice level. Each phase has its own hue and motion, and phases blend
/// into each other instead of cutting.
///
/// Cheap by design: one `Canvas` with a handful of paths, redrawn by a timeline that only
/// ticks while the orb is on screen and not paused (and never under Reduce Motion).
struct OrbView: View {
  let phase: OrbPhase
  /// The level of the lane the orb listens to, 0…1 (already smoothed by the session).
  let level: Float
  var diameter: CGFloat = 28

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  var body: some View {
    OrbAnimatedFace(mix: OrbMix(phase: phase, level: Double(level)), isStill: reduceMotion)
      // The phase animation is innermost so it wins when phase and level change together.
      .animation(.smooth(duration: 0.4), value: phase)
      // The level eases over about 120 ms (the painter ignores it under Reduce Motion).
      .animation(.easeOut(duration: 0.12), value: level)
      .frame(width: diameter, height: diameter)
      .modifier(OrbGlass(isOpaque: reduceTransparency))
      .accessibilityElement()
      .accessibilityLabel(phase.accessibilityLabel)
  }
}

// MARK: Animation

/// The orb's animatable inputs: one weight per phase (they sum to 1, and slide between
/// phases during a transition) plus the voice level.
struct OrbMix: VectorArithmetic, Sendable {
  /// paused, listeningThem, listeningMe, working, attention, level, unused, unused.
  var values: SIMD8<Double>

  init(values: SIMD8<Double>) { self.values = values }

  init(phase: OrbPhase, level: Double) {
    var values = SIMD8<Double>(repeating: 0)
    values[phase.mixIndex] = 1
    values[5] = min(max(level, 0), 1)
    self.values = values
  }

  var paused: Double { values[0] }
  var working: Double { values[3] }
  var attention: Double { values[4] }
  var level: Double { min(max(values[5], 0), 1) }

  /// The phase weights, clamped and normalised (a spring can stray a hair outside 0…1).
  var weights: [Double] {
    let raw = (0..<5).map { max(values[$0], 0) }
    let sum = raw.reduce(0, +)
    return sum > 0 ? raw.map { $0 / sum } : [1, 0, 0, 0, 0]
  }

  static var zero: OrbMix { OrbMix(values: .zero) }
  static func + (lhs: OrbMix, rhs: OrbMix) -> OrbMix { OrbMix(values: lhs.values + rhs.values) }
  static func - (lhs: OrbMix, rhs: OrbMix) -> OrbMix { OrbMix(values: lhs.values - rhs.values) }
  mutating func scale(by rhs: Double) { values *= rhs }
  var magnitudeSquared: Double { (values * values).sum() }
}

/// Carries the animated mix, so SwiftUI redraws the face at every in-between value of a
/// phase change or level change, even while the timeline itself is paused.
private struct OrbAnimatedFace: View, Animatable {
  var mix: OrbMix
  let isStill: Bool

  nonisolated var animatableData: OrbMix {
    get { mix }
    set { mix = newValue }
  }

  var body: some View {
    // Keep ticking until a fade into Paused has finished, so motion settles instead of
    // freezing mid-transition.
    let isPaused = isStill || mix.paused > 0.995
    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: isPaused)) { context in
      OrbFace(
        mix: mix,
        time: isStill ? OrbPainter.stillTime : context.date.timeIntervalSince(OrbPainter.epoch),
        isStill: isStill)
    }
  }
}

// MARK: Face

/// The sphere's drawing at one moment, without glass or timeline. Pure, so tests and
/// renders can pin the time.
struct OrbFace: View {
  let mix: OrbMix
  /// Seconds since `OrbPainter.epoch` (kept small, so the sines stay precise); only
  /// differences matter.
  let time: TimeInterval
  /// Reduce Motion: a still frame that ignores the level.
  var isStill = false

  var body: some View {
    let painter = OrbPainter(mix: mix, time: time, isStill: isStill)
    Canvas(opaque: false, rendersAsynchronously: false) { context, size in
      painter.draw(in: &context, size: size)
    }
  }
}

/// Draws the orb. A plain value type so the `Canvas` closure captures values only.
struct OrbPainter {
  /// The moment drawn under Reduce Motion: chosen for a pleasant, asymmetric shape.
  static let stillTime: TimeInterval = 7.3
  /// Where the orb's clock starts (first use), so `time` stays small instead of ~8e8 s.
  static let epoch = Date()
  private static let segments = 48

  let mix: OrbMix
  let time: TimeInterval
  let isStill: Bool

  func draw(in context: inout GraphicsContext, size: CGSize) {
    let radius = min(size.width, size.height) / 2
    guard radius > 0 else { return }
    let center = CGPoint(x: size.width / 2, y: size.height / 2)
    let sphere = Path(
      ellipseIn: CGRect(
        x: center.x - radius, y: center.y - radius,
        width: radius * 2, height: radius * 2))
    let weights = mix.weights
    let palette = OrbPalette.blend(weights)
    // Paused ignores the voice (the session is stopped, but never trust a stray level), and
    // so does Reduce Motion: a still frame must not pulse with speech.
    let level = isStill ? 0 : mix.level * (1 - mix.paused)
    // Attention breathes slowly; a still frame sits at the top of the breath.
    let pulse = isStill ? 1 : 0.5 + 0.5 * sin(time * 2 * .pi / 1.8)
    let breath = 1 - mix.attention * 0.35 * (1 - pulse)
    // Paused is dim; the voice brightens the lines a little.
    let brightness = (1 - 0.5 * mix.paused) * breath * (0.78 + 0.22 * level)

    context.clip(to: sphere)
    drawBase(in: &context, sphere: sphere, center: center, radius: radius, palette: palette)

    context.blendMode = .plusLighter
    let peak = peakOffset(radius: radius)
    drawCore(
      in: &context, center: center, peak: peak, radius: radius, palette: palette,
      intensity: brightness * (0.35 + 0.5 * level) * (1 - 0.6 * mix.paused))
    drawContours(
      in: &context, center: center, peak: peak, radius: radius, palette: palette,
      brightness: brightness, level: level)
    drawRimSweep(in: &context, center: center, radius: radius, palette: palette)

    context.blendMode = .normal
    drawHighlights(in: &context, sphere: sphere, center: center, radius: radius)
  }

  // MARK: Layers

  /// A deep, hue-tinted body so the neon reads on any wallpaper (glass shows at the rim).
  private func drawBase(
    in context: inout GraphicsContext, sphere: Path, center: CGPoint, radius: CGFloat,
    palette: OrbPalette
  ) {
    let gradient = Gradient(colors: [
      palette.deep.color(opacity: 0.92),
      OrbRGB(0.02, 0.02, 0.03).color(opacity: 0.9),
    ])
    context.fill(
      sphere,
      with: .radialGradient(
        gradient, center: CGPoint(x: center.x - radius * 0.2, y: center.y - radius * 0.25),
        startRadius: 0, endRadius: radius * 1.15))
  }

  /// A soft glow at the hill's peak, swelling with the voice.
  private func drawCore(
    in context: inout GraphicsContext, center: CGPoint, peak: CGVector, radius: CGFloat,
    palette: OrbPalette, intensity: Double
  ) {
    let at = CGPoint(x: center.x + peak.dx, y: center.y + peak.dy)
    let gradient = Gradient(colors: [
      palette.inner.color(opacity: 0.55 * intensity), palette.inner.color(opacity: 0),
    ])
    context.fill(
      Path(
        ellipseIn: CGRect(
          x: at.x - radius, y: at.y - radius, width: radius * 2,
          height: radius * 2)),
      with: .radialGradient(gradient, center: at, startRadius: 0, endRadius: radius * 0.85))
  }

  /// The topographic lines: nested, noise-displaced loops around an off-centre peak that
  /// drifts. The voice raises the relief and sends a ripple outward through the rings.
  private func drawContours(
    in context: inout GraphicsContext, center: CGPoint, peak: CGVector, radius: CGFloat,
    palette: OrbPalette, brightness: Double, level: Double
  ) {
    let lineWidth = max(0.7, radius * 0.028)
    let rings = contourPoints(center: center, peak: peak, radius: radius, level: level)
    for (index, points) in rings.enumerated() {
      let depth = Double(index) / Double(rings.count - 1)  // 0 = innermost
      let path = Self.smoothPath(through: points)
      let tint = palette.inner.mixed(with: palette.outer, by: depth)
      let alpha = brightness * (1 - 0.35 * depth)
      // A wide faint pass then a thin bright one: neon without a blur filter.
      context.stroke(
        path, with: .color(tint.color(opacity: 0.22 * alpha)),
        lineWidth: lineWidth * 3.5)
      context.stroke(path, with: .color(tint.color(opacity: 0.95 * alpha)), lineWidth: lineWidth)
    }
  }

  /// Working: a comet of light running around the rim, like a loader.
  private func drawRimSweep(
    in context: inout GraphicsContext, center: CGPoint, radius: CGFloat, palette: OrbPalette
  ) {
    let strength = mix.working
    guard strength > 0.01 else { return }
    let head = isStill ? -Double.pi / 4 : time * 2 * .pi / 1.2
    let ring = Path(
      ellipseIn: CGRect(
        x: center.x - radius * 0.9, y: center.y - radius * 0.9,
        width: radius * 1.8, height: radius * 1.8))
    let glow = OrbRGB(0.92, 0.9, 1)
    let gradient = Gradient(stops: [
      .init(color: glow.color(opacity: 0), location: 0),
      .init(color: palette.outer.color(opacity: 0.35 * strength), location: 0.55),
      .init(color: glow.color(opacity: strength), location: 0.97),
      .init(color: glow.color(opacity: 0), location: 1),
    ])
    let shading = GraphicsContext.Shading.conicGradient(
      gradient, center: center, angle: .radians(head))
    context.stroke(ring, with: shading, lineWidth: max(1.2, radius * 0.11))
  }

  /// The glass sphere's own light: a soft top-left specular and a thin rim, so it reads as a
  /// sphere even where the system glass is off (Reduce Transparency) or not rendered.
  private func drawHighlights(
    in context: inout GraphicsContext, sphere: Path, center: CGPoint, radius: CGFloat
  ) {
    let spot = CGPoint(x: center.x - radius * 0.38, y: center.y - radius * 0.48)
    context.fill(
      sphere,
      with: .radialGradient(
        Gradient(colors: [.white.opacity(0.32), .white.opacity(0)]), center: spot,
        startRadius: 0, endRadius: radius * 0.62))
    let rimWidth = max(0.6, radius * 0.04)
    let rim = Path(
      ellipseIn: CGRect(
        x: center.x - radius + rimWidth / 2,
        y: center.y - radius + rimWidth / 2, width: radius * 2 - rimWidth,
        height: radius * 2 - rimWidth))
    context.stroke(
      rim,
      with: .linearGradient(
        Gradient(colors: [.white.opacity(0.45), .white.opacity(0.04), .white.opacity(0.16)]),
        startPoint: CGPoint(x: center.x, y: center.y - radius),
        endPoint: CGPoint(x: center.x, y: center.y + radius)),
      lineWidth: rimWidth)
  }

  // MARK: Geometry

  /// Where the hill's peak sits relative to the centre: off-centre, wandering slowly.
  private func peakOffset(radius: CGFloat) -> CGVector {
    let still = CGVector(dx: -0.12, dy: 0.1)
    let moving = CGVector(dx: 0.17 * cos(time * 0.31), dy: 0.15 * sin(time * 0.23 + 1))
    let motion = isStill ? 0 : 1 - mix.paused
    return CGVector(
      dx: radius * (still.dx * (1 - motion) + moving.dx * motion),
      dy: radius * (still.dy * (1 - motion) + moving.dy * motion))
  }

  /// The contour lines' points, innermost first. Each is a circle pushed in and out by a few
  /// slow sine harmonics shared by every ring (so they nest like terrain), with a per-ring
  /// nudge. `motion` fades between a frozen field and the drifting one, so pausing and
  /// resuming never jump.
  ///
  /// The drift runs at a constant rate: the voice only scales the relief and the ripple.
  /// (Scaling time by the level would make a tiny level change jump the sines' phases.)
  func contourPoints(center: CGPoint, peak: CGVector, radius: CGFloat, level: Double)
    -> [[CGPoint]]
  {
    let isSmall = radius < 24
    // Fewer lines at menu-bar size, where seven would blur together.
    let count = isSmall ? 5 : 7
    let motion = isStill ? 0 : 1 - mix.paused
    // Relief, in units of the radius: a slow drift at rest, rising with the voice. Small orbs
    // get more gain, so the voice reads as shape and not only as brightness.
    let relief = 0.045 + level * (isSmall ? 0.13 : 0.08)
    let rippleGain = isSmall ? 0.06 : 0.045
    let segments = Self.segments
    return (0..<count).map { index in
      let depth = Double(index) / Double(count - 1)  // 0 = innermost
      let ringRadius = radius * (0.15 + 0.8 * pow(depth, 0.9))
      // Inner rings sit closer to the peak, so the hill leans.
      let ringCenter = CGPoint(
        x: center.x + peak.dx * (1 - depth), y: center.y + peak.dy * (1 - depth))
      // A ripple travelling outward, ring by ring.
      let ripple = sin(depth * 4.2 - time * 5.5) * level * rippleGain * motion
      let amplitude = relief * (0.55 + 0.45 * depth)
      let seed = Double(index)
      return (0..<segments).map { step in
        let theta = Double(step) / Double(segments) * 2 * .pi
        let frozen = motion < 1 ? field(theta, shift: 0, seed: seed) : 0
        let moving = motion > 0 ? field(theta, shift: time, seed: seed) : 0
        let offset = (frozen * (1 - motion) + moving * motion) * amplitude + ripple
        let r = ringRadius + radius * offset
        return CGPoint(x: ringCenter.x + r * cos(theta), y: ringCenter.y + r * sin(theta))
      }
    }
  }

  /// A smooth closed curve: quadratic segments through the midpoints.
  private static func smoothPath(through points: [CGPoint]) -> Path {
    let segments = points.count
    var path = Path()
    let mid = { (a: CGPoint, b: CGPoint) in CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
    path.move(to: mid(points[segments - 1], points[0]))
    for step in 0..<segments {
      path.addQuadCurve(
        to: mid(points[step], points[(step + 1) % segments]), control: points[step])
    }
    path.closeSubpath()
    return path
  }

  /// Sum of sines around the ring, roughly in -1…1.
  private func field(_ theta: Double, shift: Double, seed: Double) -> Double {
    0.5 * sin(2 * theta + 0.6 * shift + 1.3)
      + 0.28 * sin(3 * theta - 0.8 * shift + 0.4 + seed * 0.5)
      + 0.14 * sin(4 * theta + 1.1 * shift + seed * 1.1)
      + 0.08 * sin(6 * theta - 1.4 * shift + seed * 1.7)
  }
}

// MARK: Colour

/// A plain RGB triple, so phase colours can be blended by weight.
struct OrbRGB {
  var red: Double
  var green: Double
  var blue: Double

  init(_ red: Double, _ green: Double, _ blue: Double) {
    self.red = red
    self.green = green
    self.blue = blue
  }

  func mixed(with other: OrbRGB, by amount: Double) -> OrbRGB {
    OrbRGB(
      red + (other.red - red) * amount, green + (other.green - green) * amount,
      blue + (other.blue - blue) * amount)
  }

  func color(opacity: Double) -> Color {
    Color(.sRGB, red: red, green: green, blue: blue, opacity: max(0, min(opacity, 1)))
  }
}

/// A phase's colours: the inner rings, the outer rings, and the sphere's deep body tint.
struct OrbPalette {
  var inner: OrbRGB
  var outer: OrbRGB
  var deep: OrbRGB

  /// In `OrbMix` order: paused, listeningThem, listeningMe, working, attention.
  static let phases: [OrbPalette] = [
    // Paused: monochrome and dim.
    OrbPalette(
      inner: OrbRGB(0.78, 0.78, 0.8), outer: OrbRGB(0.45, 0.45, 0.48),
      deep: OrbRGB(0.07, 0.07, 0.08)),
    // Listening to them: teal into blue.
    OrbPalette(
      inner: OrbRGB(0.2, 0.98, 0.86), outer: OrbRGB(0.22, 0.48, 1),
      deep: OrbRGB(0.02, 0.12, 0.16)),
    // Listening to me: magenta into orange. (Magenta sits where teal does, so a switch
    // between the two listening phases passes through lavender, not a muddy green.)
    OrbPalette(
      inner: OrbRGB(1, 0.3, 0.78), outer: OrbRGB(1, 0.58, 0.18),
      deep: OrbRGB(0.17, 0.04, 0.09)),
    // Working: violet, with the rim sweep on top.
    OrbPalette(
      inner: OrbRGB(0.78, 0.7, 1), outer: OrbRGB(0.5, 0.36, 1),
      deep: OrbRGB(0.08, 0.05, 0.18)),
    // Attention: amber into red.
    OrbPalette(
      inner: OrbRGB(1, 0.78, 0.22), outer: OrbRGB(1, 0.36, 0.2),
      deep: OrbRGB(0.18, 0.08, 0.02)),
  ]

  static func blend(_ weights: [Double]) -> OrbPalette {
    var result = OrbPalette(
      inner: OrbRGB(0, 0, 0), outer: OrbRGB(0, 0, 0), deep: OrbRGB(0, 0, 0))
    for (palette, weight) in zip(phases, weights) {
      result.inner = result.inner.adding(palette.inner, weight)
      result.outer = result.outer.adding(palette.outer, weight)
      result.deep = result.deep.adding(palette.deep, weight)
    }
    return result
  }
}

extension OrbRGB {
  fileprivate func adding(_ other: OrbRGB, _ weight: Double) -> OrbRGB {
    OrbRGB(red + other.red * weight, green + other.green * weight, blue + other.blue * weight)
  }
}

// MARK: Glass

/// Sets the orb under Liquid Glass, or on an opaque dark disc under Reduce Transparency.
private struct OrbGlass: ViewModifier {
  let isOpaque: Bool

  func body(content: Content) -> some View {
    if isOpaque {
      content.background(Circle().fill(Color(white: 0.06)))
    } else {
      content.glassEffect(.regular, in: Circle())
    }
  }
}

// MARK: Phase details

extension OrbPhase {
  /// The phase's slot in `OrbMix`.
  fileprivate var mixIndex: Int {
    switch self {
    case .paused: 0
    case .listeningThem: 1
    case .listeningMe: 2
    case .working: 3
    case .attention: 4
    }
  }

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

  var body: some View {
    HStack(spacing: 24) {
      ForEach([Float(0), 0.7], id: \.self) { level in
        VStack(spacing: 8) {
          OrbView(phase: phase, level: level, diameter: 96)
          OrbView(phase: phase, level: level)
          Text("level \(level, specifier: "%.1f")").font(.caption).foregroundStyle(.secondary)
        }
      }
    }
    .padding(24)
  }
}

#Preview("Paused") { OrbPreviewRow(phase: .paused) }
#Preview("Listening (them)") { OrbPreviewRow(phase: .listeningThem) }
#Preview("Listening (me)") { OrbPreviewRow(phase: .listeningMe) }
#Preview("Working") { OrbPreviewRow(phase: .working) }
#Preview("Attention") { OrbPreviewRow(phase: .attention) }
