import AkkadCore
import CoreGraphics
import Foundation

// The island's card opening out of the orb and closing back into it (design "Island open/close
// animations"). One clock (`IslandTransition`) and one pure frame model
// (`IslandTransitionFrame.make`) feed both the orb's light and the card's outline in the same
// frame, so the two never drift apart and read as one element.
//
// Coordinates are the island's: points, origin at the resting orb's centre, y down.

// MARK: Clock

/// The clock of one open or close: which choreography plays, and where it is at any moment.
/// A pure value, so the model, the views and the tests agree on every frame.
///
/// A click mid-way switches to the other direction's choreography (`reversed(at:)`), entered
/// at the point that matches what is on screen, and the frame model blends out of the frame
/// shown at the turn (`IslandTransitionFrame.make(…, from:)`), so nothing ever jumps: an
/// opening card that is called back gathers into the orb as a close does, and a closing one
/// grows out again as an open does.
public struct IslandTransition: Equatable, Sendable {
  public enum Style: Equatable, Sendable {
    case drop, capsule, bridge, particles
    /// Reduce Motion, or animation turned off in Settings: a short crossfade.
    case fade

    public init(_ animation: IslandAnimation, animates: Bool = true, reduceMotion: Bool) {
      if reduceMotion || !animates {
        self = .fade
        return
      }
      switch animation {
      case .drop: self = .drop
      case .capsule: self = .capsule
      case .bridge: self = .bridge
      case .particles: self = .particles
      }
    }
  }

  /// How much faster than normal the quick variant plays.
  public static let quickSpeed = 1.6

  public let style: Style
  /// The choreography: the card opening (true) or closing.
  public let opens: Bool
  /// When it began (or turned), in seconds on the caller's clock. Also tells one transition
  /// from the next.
  public let began: Double
  /// Choreography seconds per real second: 1 normally, `quickSpeed` for the quick variant,
  /// divided by the Settings speed's duration scale.
  public let speed: Double
  /// Where in its choreography it began: 0, or the point matching the frame it turned from.
  public let start: Double
  /// It began as a turn of another transition: its first frames blend out of that one's.
  public let turned: Bool

  /// `durationScale`: the Settings speed (`IslandAnimationSpeed.durationScale`), which
  /// stretches or shortens the whole choreography. The crossfade keeps its length.
  public init(
    style: Style, opening: Bool, at time: Double, quick: Bool = false, durationScale: Double = 1
  ) {
    let scale = style == .fade ? 1 : max(durationScale, 0.1)
    self.init(
      style: style, opens: opening, began: time, speed: (quick ? Self.quickSpeed : 1) / scale,
      start: 0, turned: false)
  }

  /// Seconds it plays for from its start, on the caller's clock.
  public var playedSeconds: Double { (duration - start) / speed }

  private init(
    style: Style, opens: Bool, began: Double, speed: Double, start: Double, turned: Bool
  ) {
    self.style = style
    self.opens = opens
    self.began = began
    self.speed = speed
    self.start = start
    self.turned = turned
  }

  /// The choreography's length, seconds.
  public var duration: Double { Self.duration(style, opens: opens) }

  /// How long a choreography plays (the quick variant divides it by `quickSpeed`).
  public static func duration(_ style: Style, opens: Bool) -> Double {
    switch style {
    case .drop, .capsule, .bridge: opens ? 0.45 : 0.5
    case .particles: opens ? IslandParticleField.openSeconds : IslandParticleField.closeSeconds
    case .fade: 0.15
    }
  }

  /// The length each choreography's curves are written for. It plays in `duration`: every
  /// phase compressed in proportion, none dropped.
  static func designDuration(_ style: Style, opens: Bool) -> Double {
    switch style {
    case .drop: opens ? 0.62 : 0.7
    case .capsule, .bridge: 0.72
    case .particles:
      opens ? IslandParticleField.designOpenSeconds : IslandParticleField.designCloseSeconds
    case .fade: 0.15
    }
  }

  /// Seconds of design time per second played.
  static func pace(_ style: Style, opens: Bool) -> Double {
    designDuration(style, opens: opens) / duration(style, opens: opens)
  }

  /// Whether the card is open once it ends.
  public var endsOpen: Bool { opens }

  /// Seconds into the choreography at `time`.
  public func position(at time: Double) -> Double {
    min(max(start + speed * (time - began), start), duration)
  }

  /// Seconds into the choreography since it began or turned, at `time`.
  public func elapsed(at time: Double) -> Double { position(at: time) - start }

  /// The other direction's choreography from what shows at `time`.
  public func reversed(at time: Double) -> IslandTransition {
    let from = Self.openness(style, opens: opens, position(at: time))
    return IslandTransition(
      style: style, opens: !opens, began: time, speed: speed,
      start: Self.entry(style, opens: !opens, openness: from), turned: true)
  }

  public mutating func reverse(at time: Double) { self = reversed(at: time) }

  /// When it reaches its end.
  public var endTime: Double { began + (duration - start) / speed + 0.001 }

  public func isFinished(at time: Double) -> Bool { time >= endTime }

  /// How open the card's shape is `t` seconds into a choreography, 0 (the orb alone) to 1.
  /// Particles turn particle by particle instead (`IslandParticleField`), so its choreographies
  /// are always entered at their start.
  static func openness(_ style: Style, opens: Bool, _ played: Double) -> Double {
    let d = duration(style, opens: opens)
    let t = played * pace(style, opens: opens)
    switch style {
    case .drop:
      return opens
        ? IslandTransitionFrame.dropOpenGrowth(t) : IslandTransitionFrame.dropCloseGrowth(t)
    case .capsule:
      let (wide, tall) =
        opens
        ? IslandTransitionFrame.capsuleOpenGrowth(t) : IslandTransitionFrame.capsuleCloseGrowth(t)
      return (wide + tall) / 2
    case .bridge:
      let (drip, spread) =
        opens
        ? IslandTransitionFrame.bridgeOpenGrowth(t) : IslandTransitionFrame.bridgeCloseGrowth(t)
      return (drip + spread) / 2
    case .fade, .particles: return opens ? played / d : 1 - played / d
    }
  }

  /// The first point of a choreography whose shape is as open as `openness`: an open entered
  /// once it has grown that far, a close once it has shrunk that far.
  static func entry(_ style: Style, opens: Bool, openness target: Double) -> Double {
    guard style != .particles else { return 0 }
    let d = duration(style, opens: opens)
    var t = 0.0
    while t < d {
      let o = openness(style, opens: opens, t)
      if opens ? o >= target : o <= target { return t }
      t += 0.004
    }
    return d
  }
}

// MARK: Geometry

/// Where the card is around the orb, fixed for one transition.
public struct IslandTransitionGeometry: Equatable, Sendable {
  /// The open card, in the island's coordinates.
  public var card: CGRect
  /// How far sideways the open card's orb sits from the resting orb.
  public var shift: CGFloat
  /// The card's corner radius on the orb's edge, and on the far edge.
  public var nearRadius: CGFloat
  public var farRadius: CGFloat
  public var growsUpward: Bool
  /// At the notch: the light fades before the menu bar, at the island's top edge.
  public var isDocked: Bool
  /// The orb's radius, points: the shader's unit.
  public var unit: CGFloat
  /// From the orb's centre to the card's near edge.
  public var orbInset: CGFloat

  public init(
    cardSize: CGSize, orbInset: CGFloat, shift: CGFloat, nearRadius: CGFloat,
    farRadius: CGFloat, growsUpward: Bool, isDocked: Bool, unit: CGFloat
  ) {
    card = CGRect(
      x: shift - cardSize.width / 2, y: growsUpward ? orbInset - cardSize.height : -orbInset,
      width: cardSize.width, height: cardSize.height)
    self.shift = shift
    self.nearRadius = nearRadius
    self.farRadius = farRadius
    self.growsUpward = growsUpward
    self.isDocked = isDocked
    self.unit = unit
    self.orbInset = orbInset
  }

  /// +1 when the card hangs below the orb, -1 above it.
  var away: CGFloat { growsUpward ? -1 : 1 }

  /// The radius of the one drop the orb's drops gather into, points.
  var dropRadius: CGFloat { CGFloat(OrbMorph.dropRadius) * unit }

  /// How far past the orb's centre (orb radii) the light may reach before the menu bar.
  public var edge: Double { isDocked && !growsUpward ? -Double(orbInset / unit) : -1e4 }
}

// MARK: Frame

/// The card's outline in one frame, in the island's coordinates.
public enum IslandOutline: Equatable, Sendable {
  /// A rounded box: `near` is the radius of the corners on the orb's side.
  case box(CGRect, near: CGFloat, far: CGFloat)
  /// A circle at the orb and a box, joined by a liquid neck: a thread from the orb to `drop`,
  /// `neck` points thick at its ends and thinner in the middle, all melted together.
  case bridge(
    orb: CGPoint, radius: CGFloat, box: CGRect, near: CGFloat, far: CGFloat, drop: CGPoint,
    neck: CGFloat)
  /// The particle field's cells (`IslandParticleField.cells`), merged over `gooey` points.
  case cells(gooey: CGFloat)
}

/// Everything a transition shows in one frame: the orb's light and the card's outline, from the
/// same numbers.
public struct IslandTransitionFrame: Equatable, Sendable {
  /// The orb's sideways move from its resting place, points.
  public var orbOffset: CGFloat = 0
  /// The drops gather into one (the orb's own gather wins when larger).
  public var gather = 0.0
  /// How hard each drop boils on its own: pulsing, wobbling, jittering.
  public var boil = 0.0
  /// The boil's and tremble's clock, seconds.
  public var boilClock = 0.0
  /// The drops' size while they give their light away (1 at rest).
  public var shrink = 1.0
  /// The gathered drop's size over its resting size.
  public var swell = 1.0
  /// The gathered drop trembling as it fills.
  public var tremble = 0.0
  /// The drops thrown past their ring (0 at rest).
  public var burst = 0.0
  /// The light's brightness over its resting brightness.
  public var gain = 1.0
  /// The particles' light away from the gathered drop, over the drops' brightness.
  public var particleGain = 1.0
  /// The drops' turn, faster by this share.
  public var driftBoost = 0.0
  /// A ring of sparks: its radius (orb radii) and strength.
  public var sparkRadius = 0.0
  public var sparkAlpha = 0.0
  /// How far the light's canvas opens beyond the resting orb's square, 0…1.
  public var reach = 0.0
  /// The card's glass and its content (shown once the shape is nearly whole), 0…1.
  public var glass = 1.0
  public var content = 1.0
  public var outline = IslandOutline.box(.zero, near: 0, far: 0)
  /// How many particle lights the field holds this frame.
  public var lightCount = 0
  /// How much the transition owns the drops' shape, 0…1: the orb's own wave, line or
  /// thinking gather is held meanwhile (its colours and brightness still show), let go over the
  /// first and last moments so it never jumps.
  public var ownsDrops = 0.0

  public init() {}

  /// The resting frame of an open card (`open`) or of the orb alone.
  public static func resting(open: Bool, geometry: IslandTransitionGeometry) -> Self {
    var frame = Self()
    frame.orbOffset = open ? geometry.shift : 0
    frame.glass = open ? 1 : 0
    frame.content = open ? 1 : 0
    frame.outline = .box(
      geometry.card.insetBy(dx: -2, dy: -2), near: geometry.nearRadius, far: geometry.farRadius)
    return frame
  }

  /// The frame of `transition` at `time`. `drift` is the drops' clock as drawn now (the
  /// particles bud from where the drops are); `field` holds the particle style's particles,
  /// and gets this frame's lights and cells. `from` is the frame shown when a turned
  /// transition turned: its first frames blend out of it.
  public static func make(
    _ transition: IslandTransition, at time: Double, geometry: IslandTransitionGeometry,
    drift: Double = 0, field: IslandParticleField? = nil, from: Self? = nil
  ) -> Self {
    var frame = make(
      transition.style, opening: transition.opens, position: transition.position(at: time),
      geometry: geometry, drift: drift, field: field, turned: transition.turned)
    // The drops boil at the same real pace whatever the speed: a faster or slower motion
    // changes where they go, not how fast their surface wobbles.
    frame.boilClock /= transition.speed
    guard transition.turned, let from else { return frame }
    let elapsed = transition.elapsed(at: time)
    let seconds = blendSeconds(transition.style)
    var blended = from.blended(to: frame, seconds > 0 ? smooth(0, seconds, elapsed) : 1)
    if transition.style == .particles {
      // The particles' choreographies glide the orb over most of their length: turned, it
      // glides from where it is straight to where it ends, never back first.
      let end = transition.opens ? geometry.shift : 0
      blended.orbOffset = mix(from.orbOffset, end, smooth(0, 0.6, elapsed))
    }
    return blended
  }

  /// How long a turned transition takes to blend out of the frame it turned from. Particles
  /// take longer: the gathered drop splits (or gathers) while the particles turn back.
  static func blendSeconds(_ style: IslandTransition.Style) -> Double {
    switch style {
    case .particles: 0.27
    // A crossfade entered at the matching point is already where it was.
    case .fade: 0
    default: 0.13
    }
  }

  /// The frame `t` seconds into a choreography. `turned`: entered from a turn, so the drops
  /// are already the transition's.
  public static func make(
    _ style: IslandTransition.Style, opening: Bool, position t: Double,
    geometry: IslandTransitionGeometry, drift: Double = 0, field: IslandParticleField? = nil,
    turned: Bool = false
  ) -> Self {
    let duration = IslandTransition.duration(style, opens: opening)
    // The curves are written in design time; they play compressed into `duration`.
    let pace = IslandTransition.pace(style, opens: opening)
    let d = t * pace
    var frame: Self
    switch style {
    case .drop: frame = opening ? dropOpen(d, geometry) : dropClose(d, geometry)
    case .capsule: frame = opening ? capsuleOpen(d, geometry) : capsuleClose(d, geometry)
    case .bridge: frame = opening ? bridgeOpen(d, geometry) : bridgeClose(d, geometry)
    case .fade: frame = fade(opening ? t / duration : 1 - t / duration, geometry)
    case .particles:
      guard let field else { return resting(open: !opening, geometry: geometry) }
      frame =
        opening
        ? field.open(d, geometry: geometry, drift: drift)
        : field.close(d, geometry: geometry, drift: drift)
    }
    // The canvas opens at the start and is back to the resting square at the end, so the first
    // and last frames are the resting orb's.
    let ends = 1 - smooth(duration - 0.06, duration, t)
    frame.reach = style == .fade ? 0 : (turned ? 1 : smooth(0, 0.06, t)) * ends
    // The orb's own shape (a wave as they speak) gives way over the first 150 ms and comes
    // back over the last.
    frame.ownsDrops =
      style == .fade
      ? 0 : (turned ? 1 : smooth(0, 0.15, t)) * (1 - smooth(duration - 0.15, duration, t))
    return frame
  }

  /// This frame `x` of the way to `other`. The particles' lights and cells are the field's,
  /// which turns them itself.
  func blended(to other: Self, _ x: Double) -> Self {
    guard x < 1 else { return other }
    var frame = other
    frame.orbOffset = mix(orbOffset, other.orbOffset, x)
    frame.gather = mix(gather, other.gather, x)
    frame.boil = mix(boil, other.boil, x)
    frame.shrink = mix(shrink, other.shrink, x)
    frame.swell = mix(swell, other.swell, x)
    frame.tremble = mix(tremble, other.tremble, x)
    frame.burst = mix(burst, other.burst, x)
    frame.gain = mix(gain, other.gain, x)
    frame.particleGain = mix(particleGain, other.particleGain, x)
    frame.driftBoost = mix(driftBoost, other.driftBoost, x)
    frame.sparkRadius = mix(sparkRadius, other.sparkRadius, x)
    frame.sparkAlpha = mix(sparkAlpha, other.sparkAlpha, x)
    frame.reach = mix(reach, other.reach, x)
    frame.glass = mix(glass, other.glass, x)
    frame.content = mix(content, other.content, x)
    frame.ownsDrops = mix(ownsDrops, other.ownsDrops, x)
    // The boil's clock carries on from where it was.
    frame.boilClock = boilClock + (other.boilClock - boilClock) * x
    frame.outline = outline.blended(to: other.outline, x)
    return frame
  }
}

extension IslandOutline {
  /// This outline `x` of the way to `other` (the same kind; otherwise `other`).
  func blended(to other: Self, _ x: Double) -> Self {
    switch (self, other) {
    case (.box(let a, let an, let af), .box(let b, let bn, let bf)):
      return .box(lerp(a, b, x), near: mix(an, bn, x), far: mix(af, bf, x))
    case (
      .bridge(let ao, let ar, let ab, let an, let af, let ad, let ak),
      .bridge(let bo, let br, let bb, let bn, let bf, let bd, let bk)
    ):
      return .bridge(
        orb: lerp(ao, bo, x), radius: mix(ar, br, x), box: lerp(ab, bb, x), near: mix(an, bn, x),
        far: mix(af, bf, x), drop: lerp(ad, bd, x), neck: mix(ak, bk, x))
    case (.cells(let a), .cells(let b)):
      return .cells(gooey: mix(a, b, x))
    default:
      return x < 0.5 ? self : other
    }
  }
}

// MARK: Drop, Capsule, Liquid bridge

extension IslandTransitionFrame {
  /// The box `g` of the way from the gathered drop (at `orb`) to the card.
  fileprivate static func grow(
    _ g: Double, orb: CGPoint, _ geometry: IslandTransitionGeometry
  ) -> IslandOutline {
    let r = geometry.dropRadius
    let card = geometry.card.insetBy(dx: -2, dy: -2)
    let start = CGRect(x: orb.x - r, y: orb.y - r, width: 2 * r, height: 2 * r)
    return .box(
      lerp(start, card, g), near: mix(r, geometry.nearRadius, g), far: mix(r, geometry.farRadius, g)
    )
  }

  /// The drops merge into one as the glass comes out of it, and bloom again as it fills.
  fileprivate static func merge(_ t: Double, rise: Double, holdUntil: Double, bloom: Double)
    -> Double
  {
    smooth(0, rise, t) * (1 - smooth(holdUntil, holdUntil + bloom, t))
  }

  static func dropOpenGrowth(_ t: Double) -> Double {
    let duration = IslandTransition.designDuration(.drop, opens: true)
    return mix(spring(t - 0.03, 0.5, 0.22), 1, smooth(duration - 0.1, duration, t))
  }

  static func dropCloseGrowth(_ t: Double) -> Double {
    let duration = IslandTransition.designDuration(.drop, opens: false)
    return max(1 - spring(t - 0.04, 0.42, 0.12), -0.15) * (1 - smooth(duration - 0.12, duration, t))
  }

  static func dropOpen(_ t: Double, _ geometry: IslandTransitionGeometry) -> Self {
    var frame = Self()
    let g = dropOpenGrowth(t)
    frame.orbOffset = geometry.shift * CGFloat(smooth(0, 1, g))
    frame.gather = merge(t, rise: 0.1, holdUntil: 0.24, bloom: 0.3)
    frame.swell = 1 + 0.18 * smooth(0.04, 0.14, t) * (1 - smooth(0.18, 0.42, t))
    frame.glass = glassShown(g)
    frame.content = smooth(0.55, 0.95, g)
    frame.outline = grow(g, orb: CGPoint(x: frame.orbOffset, y: 0), geometry)
    return frame
  }

  static func dropClose(_ t: Double, _ geometry: IslandTransitionGeometry) -> Self {
    var frame = Self()
    let duration = IslandTransition.designDuration(.drop, opens: false)
    let g = dropCloseGrowth(t)
    frame.orbOffset = geometry.shift * CGFloat(smooth(0, 1, g))
    frame.gather = merge(t, rise: 0.16, holdUntil: 0.46, bloom: 0.22)
    frame.swell = 1 + swallow(t, at: 0.24, size: 0.32, ends: duration)
    frame.glass = glassShown(g)
    frame.content = 1 - smooth(0, 0.14, t)
    frame.outline = grow(g, orb: CGPoint(x: frame.orbOffset, y: 0), geometry)
    return frame
  }

  /// The glass's opacity for a shape `g` of the way from the gathered drop to the card. Near
  /// the drop's size there is no glass at all, only the orb's light: a dark shape behind the
  /// light would read as a second element. It comes in once the shape clearly leaves the light.
  static func glassShown(_ g: Double) -> Double { smooth(0.1, 0.32, g) }

  /// The bridge's glass shows once its drop has fallen clear of the orb's light (or has spread
  /// into the card, which holds the orb); the neck still joins it to the orb, under the light.
  static func bridgeGlass(drip: Double, spread: Double, _ geometry: IslandTransitionGeometry)
    -> Double
  {
    let r = geometry.dropRadius
    let fall = min(104, geometry.card.height * 0.42)
    // From the light's soft edge to the drop's near edge, points.
    let gap = CGFloat(drip) * fall - mix(r, 46, drip) - r * 1.3
    // Only well clear of the light's glow: closer, it read as a faint disc under the orb.
    return max(smooth(Double(r) * 0.95, Double(r) * 1.7, Double(gap)), smooth(0.25, 0.6, spread))
  }

  /// The orb swallowing the card: a swell from `at` and a little bounce, gone by `ends`.
  fileprivate static func swallow(_ t: Double, at: Double, size: Double, ends: Double) -> Double {
    size * smooth(at - 0.06, at + 0.04, t) * (1 - spring(t - at - 0.04, 0.34, 0.45))
      * (1 - smooth(ends - 0.1, ends, t))
  }

  static func capsuleOpenGrowth(_ t: Double) -> (wide: Double, tall: Double) {
    let duration = IslandTransition.designDuration(.capsule, opens: true)
    let end = smooth(duration - 0.1, duration, t)
    return (mix(spring(t - 0.03, 0.4, 0.18), 1, end), mix(spring(t - 0.18, 0.46, 0.2), 1, end))
  }

  static func capsuleCloseGrowth(_ t: Double) -> (wide: Double, tall: Double) {
    let duration = IslandTransition.designDuration(.capsule, opens: false)
    let end = 1 - smooth(duration - 0.1, duration, t)
    return (
      max(1 - spring(t - 0.2, 0.38, 0.14), -0.15) * end,
      max(1 - spring(t - 0.04, 0.36, 0.1), -0.1) * end
    )
  }

  static func capsuleOpen(_ t: Double, _ geometry: IslandTransitionGeometry) -> Self {
    var frame = Self()
    let (wide, tall) = capsuleOpenGrowth(t)
    frame.orbOffset = geometry.shift * CGFloat(smooth(0, 1, wide))
    frame.gather = merge(t, rise: 0.15, holdUntil: 0.3, bloom: 0.3)
    frame.swell = 1 + 0.15 * smooth(0.04, 0.14, t) * (1 - smooth(0.2, 0.45, t))
    frame.glass = glassShown(wide)
    frame.content = smooth(0.5, 0.95, tall)
    frame.outline = capsule(wide: wide, tall: tall, orbX: frame.orbOffset, geometry)
    return frame
  }

  static func capsuleClose(_ t: Double, _ geometry: IslandTransitionGeometry) -> Self {
    var frame = Self()
    let duration = IslandTransition.designDuration(.capsule, opens: false)
    let (wide, tall) = capsuleCloseGrowth(t)
    frame.orbOffset = geometry.shift * CGFloat(smooth(0, 1, wide))
    frame.gather = merge(t, rise: 0.16, holdUntil: 0.48, bloom: 0.22)
    frame.swell = 1 + swallow(t, at: 0.4, size: 0.3, ends: duration)
    frame.glass = glassShown(wide)
    frame.content = 1 - smooth(0, 0.14, t)
    frame.outline = capsule(wide: wide, tall: tall, orbX: frame.orbOffset, geometry)
    return frame
  }

  /// A capsule around the orb, `wide` of the way to the card's width and `tall` to its height.
  fileprivate static func capsule(
    wide: Double, tall: Double, orbX: CGFloat, _ geometry: IslandTransitionGeometry
  ) -> IslandOutline {
    let r = geometry.dropRadius
    let card = geometry.card.insetBy(dx: -2, dy: -2)
    let rect = CGRect(
      x: mix(orbX - r, card.minX, wide), y: mix(-r, card.minY, tall),
      width: 0, height: 0)
    let maxX = mix(orbX + r, card.maxX, wide)
    let maxY = mix(r, card.maxY, tall)
    return .box(
      CGRect(
        x: rect.minX, y: rect.minY, width: max(maxX - rect.minX, 0),
        height: max(maxY - rect.minY, 0)),
      near: mix(r, geometry.nearRadius, tall), far: mix(r, geometry.farRadius, tall))
  }

  static func bridgeOpenGrowth(_ t: Double) -> (drip: Double, spread: Double) {
    let duration = IslandTransition.designDuration(.bridge, opens: true)
    let end = smooth(duration - 0.1, duration, t)
    return (mix(spring(t - 0.03, 0.36, 0.2), 1, end), mix(spring(t - 0.22, 0.44, 0.2), 1, end))
  }

  static func bridgeCloseGrowth(_ t: Double) -> (drip: Double, spread: Double) {
    let duration = IslandTransition.designDuration(.bridge, opens: false)
    let end = 1 - smooth(duration - 0.1, duration, t)
    return (
      max(1 - spring(t - 0.26, 0.34, 0.2), -0.1) * end,
      max(1 - spring(t - 0.03, 0.36, 0.1), -0.05) * end
    )
  }

  static func bridgeOpen(_ t: Double, _ geometry: IslandTransitionGeometry) -> Self {
    var frame = Self()
    let (drip, spread) = bridgeOpenGrowth(t)
    frame.orbOffset = geometry.shift * CGFloat(smooth(0, 1, drip))
    frame.gather = merge(t, rise: 0.15, holdUntil: 0.3, bloom: 0.3)
    frame.swell = 1 + 0.2 * smooth(0.02, 0.12, t) * (1 - smooth(0.15, 0.4, t))
    frame.glass = bridgeGlass(drip: drip, spread: spread, geometry)
    frame.content = smooth(0.55, 0.95, spread)
    frame.outline = bridge(drip: drip, spread: spread, t: t, orbX: frame.orbOffset, geometry)
    return frame
  }

  static func bridgeClose(_ t: Double, _ geometry: IslandTransitionGeometry) -> Self {
    var frame = Self()
    let duration = IslandTransition.designDuration(.bridge, opens: false)
    let (drip, spread) = bridgeCloseGrowth(t)
    frame.orbOffset = geometry.shift * CGFloat(smooth(0, 1, drip))
    frame.gather = merge(t, rise: 0.16, holdUntil: 0.5, bloom: 0.2)
    frame.swell = 1 + swallow(t, at: 0.46, size: 0.32, ends: duration)
    frame.glass = bridgeGlass(drip: drip, spread: spread, geometry)
    frame.content = 1 - smooth(0, 0.14, t)
    frame.outline = bridge(
      drip: drip, spread: spread, t: duration - t, orbX: frame.orbOffset, geometry)
    return frame
  }

  /// A blob at the orb and a drop `drip` of the way down from it, which spreads (`spread`)
  /// into the card, joined by a liquid neck. `t` is the time from the closed end.
  fileprivate static func bridge(
    drip: Double, spread: Double, t: Double, orbX: CGFloat, _ geometry: IslandTransitionGeometry
  ) -> IslandOutline {
    let r = geometry.dropRadius
    let orb = CGPoint(x: orbX, y: 0)
    let fall = min(104, geometry.card.height * 0.42) * geometry.away
    let centre = CGPoint(x: orb.x, y: CGFloat(drip) * fall)
    let radius = mix(r, 46, drip)
    let drop = CGRect(
      x: centre.x - radius, y: centre.y - radius, width: 2 * radius, height: 2 * radius)
    let card = geometry.card.insetBy(dx: -2, dy: -2)
    // The thread thins as the drop falls away, and is gone once the card has spread.
    let neck = mix(r * 0.9, r * 0.45, min(max(drip, 0), 1)) * CGFloat(1 - smooth(0.6, 1, spread))
    return .bridge(
      orb: orb, radius: r * 0.9, box: lerp(drop, card, spread),
      near: mix(radius, geometry.nearRadius, spread), far: mix(radius, geometry.farRadius, spread),
      drop: centre, neck: max(neck, 0))
  }

  static func fade(_ x: Double, _ geometry: IslandTransitionGeometry) -> Self {
    var frame = resting(open: true, geometry: geometry)
    let shown = smooth(0, 1, x)
    frame.orbOffset = geometry.shift * CGFloat(shown)
    frame.glass = shown
    frame.content = shown
    return frame
  }
}

// MARK: Curves

/// 0 below `edge0`, 1 above `edge1`, a smooth S between.
func smooth(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
  let v = min(max((x - edge0) / (edge1 - edge0), 0), 1)
  return v * v * (3 - 2 * v)
}

func mix(_ a: Double, _ b: Double, _ x: Double) -> Double { a + (b - a) * x }
func mix(_ a: CGFloat, _ b: CGFloat, _ x: Double) -> CGFloat { a + (b - a) * CGFloat(x) }
func mix(_ a: Float, _ b: Float, _ x: Float) -> Float { a + (b - a) * x }

func lerp(_ a: CGRect, _ b: CGRect, _ x: Double) -> CGRect {
  let minX = mix(a.minX, b.minX, x)
  let minY = mix(a.minY, b.minY, x)
  return CGRect(
    x: minX, y: minY, width: max(mix(a.maxX, b.maxX, x) - minX, 0),
    height: max(mix(a.maxY, b.maxY, x) - minY, 0))
}

func lerp(_ a: CGPoint, _ b: CGPoint, _ x: Double) -> CGPoint {
  CGPoint(x: mix(a.x, b.x, x), y: mix(a.y, b.y, x))
}

/// A spring's step response from 0 to 1, `t` seconds after it starts: `duration` is its
/// period and `bounce` its overshoot (0 none), as SwiftUI's springs are described.
func spring(_ t: Double, _ duration: Double, _ bounce: Double) -> Double {
  guard t > 0 else { return 0 }
  let omega = 2 * Double.pi / duration
  let damping = 1 - bounce
  if damping >= 1 {
    return 1 - exp(-omega * t) * (1 + omega * t)
  }
  let damped = omega * (1 - damping * damping).squareRoot()
  return 1 - exp(-damping * omega * t)
    * (cos(damped * t) + damping * omega / damped * sin(damped * t))
}
