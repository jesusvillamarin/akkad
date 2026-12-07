import CoreGraphics
import Testing

@testable import AkkadCore
@testable import AkkadSession

private let step = 1.0 / 60

private func geometry(upward: Bool = false, shift: CGFloat = 0, docked: Bool = true)
  -> IslandTransitionGeometry
{
  IslandTransitionGeometry(
    cardSize: CGSize(width: 560, height: 268), orbInset: 60, shift: shift, nearRadius: 14,
    farRadius: 32, growsUpward: upward, isDocked: docked, unit: 42)
}

private let styles: [IslandTransition.Style] = [.drop, .capsule, .bridge, .particles, .fade]

/// Every frame of a choreography, one per 60th of a second, ends included.
private func frames(
  _ style: IslandTransition.Style, opening: Bool, geometry g: IslandTransitionGeometry = geometry()
) -> [IslandTransitionFrame] {
  let field = IslandParticleField(geometry: g)
  field.prepare(began: 0, drift: 3)
  let duration = IslandTransition.duration(style, opens: opening)
  let count = Int((duration / step).rounded(.up))
  return (0...count).map { index in
    IslandTransitionFrame.make(
      style, opening: opening, position: min(Double(index) * step, duration), geometry: g,
      drift: 3 + Double(index) * step * 1.8, field: field)
  }
}

/// The orb's light in a frame is the resting orb's: nothing gathered, swollen, boiling or thrown.
private func isRestingLight(_ frame: IslandTransitionFrame) -> Bool {
  frame.gather < 1e-6 && abs(frame.swell - 1) < 1e-6 && frame.burst < 1e-6 && frame.boil < 1e-6
    && frame.tremble < 1e-6 && abs(frame.shrink - 1) < 1e-6 && abs(frame.gain - 1) < 1e-6
    && frame.sparkAlpha < 1e-6 && frame.reach < 1e-6
}

/// How much of the card `frame`'s outline covers, sampled on a grid of points.
private func covered(
  _ frame: IslandTransitionFrame, _ g: IslandTransitionGeometry, field: IslandParticleField? = nil
) -> Double {
  var inside = 0
  var total = 0
  for x in stride(from: g.card.minX + 20, to: g.card.maxX - 20, by: 9) {
    for y in stride(from: g.card.minY + 20, to: g.card.maxY - 20, by: 9) {
      total += 1
      switch frame.outline {
      case .box(let rect, _, _):
        if rect.contains(CGPoint(x: x, y: y)) { inside += 1 }
      case .bridge(_, _, let rect, _, _, _, _):
        if rect.contains(CGPoint(x: x, y: y)) { inside += 1 }
      case .cells:
        guard let field else { continue }
        let column = min(Int((x - g.card.minX) / field.cellSize.width), field.columns - 1)
        let row = min(Int((y - g.card.minY) / field.cellSize.height), field.rows - 1)
        let cell = (row * field.columns + column) * 4
        let centre = CGPoint(
          x: g.card.minX + (CGFloat(column) + 0.5) * field.cellSize.width,
          y: g.card.minY + (CGFloat(row) + 0.5) * field.cellSize.height)
        let half = CGFloat(field.cells[cell])
        if abs(x - centre.x) <= half && abs(y - centre.y) <= half { inside += 1 }
      }
    }
  }
  return Double(inside) / Double(max(total, 1))
}

@Suite("IslandTransition")
struct IslandTransitionTests {
  @Test(arguments: styles)
  func openingStartsAtTheRestingOrbAndEndsAtTheWholeCard(style: IslandTransition.Style) {
    for g in [
      geometry(), geometry(upward: true, docked: false), geometry(shift: -90, docked: false),
    ] {
      let all = frames(style, opening: true, geometry: g)
      let first = all.first!
      let last = all.last!
      #expect(isRestingLight(first))
      #expect(first.orbOffset == 0)
      #expect(first.content == 0)
      #expect(isRestingLight(last))
      #expect(abs(last.orbOffset - g.shift) < 1e-6)
      #expect(last.glass == 1)
      #expect(last.content == 1)
    }
  }

  @Test(arguments: styles)
  func closingStartsAtTheWholeCardAndEndsAtTheRestingOrb(style: IslandTransition.Style) {
    for g in [
      geometry(), geometry(upward: true, docked: false), geometry(shift: 120, docked: false),
    ] {
      let all = frames(style, opening: false, geometry: g)
      let first = all.first!
      let last = all.last!
      #expect(isRestingLight(first))
      #expect(abs(first.orbOffset - g.shift) < 1e-6)
      #expect(first.content == 1)
      #expect(isRestingLight(last))
      #expect(abs(last.orbOffset) < 1e-6)
      #expect(last.content < 1e-6)
    }
  }

  /// The whole card is covered when it opens, and none of it is left when it closes (the glass
  /// fades out, or every tile has gone).
  @Test(arguments: styles)
  func theOutlineCoversTheCardOnlyWhenOpen(style: IslandTransition.Style) {
    let g = geometry()
    let field = IslandParticleField(geometry: g)
    field.prepare(began: 0, drift: 0)
    let open = IslandTransitionFrame.make(
      style, opening: true, position: IslandTransition.duration(style, opens: true), geometry: g,
      field: field)
    #expect(covered(open, g, field: field) == 1)
    let closed = IslandTransitionFrame.make(
      style, opening: false, position: IslandTransition.duration(style, opens: false), geometry: g,
      field: field)
    #expect(closed.glass < 1e-6 || covered(closed, g, field: field) == 0)
  }

  /// Nothing jumps between two frames: the orb's move (100 pt here), its light and the card's
  /// reveal change by no more than a frame's share of choreographies about half a second long.
  @Test(arguments: styles)
  func everyFrameFollowsTheLastSmoothly(style: IslandTransition.Style) {
    for opening in [true, false] {
      let all = frames(style, opening: opening, geometry: geometry(shift: 100, docked: false))
      for (a, b) in zip(all, all.dropFirst()) {
        #expect(abs(b.orbOffset - a.orbOffset) < 30)
        #expect(abs(b.gather - a.gather) < 0.35)
        #expect(abs(b.swell - a.swell) < 0.2)
        #expect(abs(b.content - a.content) < 0.5)
      }
    }
  }

  /// A click mid-way switches to the other direction's choreography, entered where the shape
  /// matches, and ends at the other end.
  @Test(arguments: styles)
  func reversingMidWayEndsAtTheOtherEnd(style: IslandTransition.Style) {
    let transition = IslandTransition(style: style, opening: true, at: 100)
    #expect(transition.endsOpen)
    let turn = 100 + transition.duration * 0.4
    let back = transition.reversed(at: turn)
    #expect(!back.endsOpen)
    #expect(back.turned)
    #expect(back.position(at: turn) == back.start)
    #expect(back.endTime > turn && back.endTime <= turn + back.duration + 0.01)
    #expect(back.isFinished(at: back.endTime))
    #expect(!back.isFinished(at: back.endTime - 0.05))
    // Turned twice it opens again.
    #expect(back.reversed(at: turn + 0.1).endsOpen)
  }

  /// The quick variant plays the same choreography faster.
  @Test func theQuickVariantIsFaster() {
    let normal = IslandTransition(style: .particles, opening: true, at: 0)
    let quick = IslandTransition(style: .particles, opening: true, at: 0, quick: true)
    #expect(quick.endTime < normal.endTime * 0.7)
    #expect(
      abs(quick.position(at: 0.5) - normal.position(at: 0.5 * IslandTransition.quickSpeed)) < 1e-9)
  }

  /// No discontinuity at a turn, at any point of either direction, in any style: from the frame
  /// on screen at the click, nothing moves much faster than the choreographies themselves ever
  /// do (the orb's move, its light, the card's outline and reveal, the particles).
  @Test(arguments: styles)
  func aTurnCarriesOnFromTheFrameOnScreen(style: IslandTransition.Style) {
    let g = geometry(shift: 90, docked: false)
    // The fastest each value ever changes in one frame, untouched.
    var fastest = Steps()
    for opening in [true, false] {
      let all = frames(style, opening: opening, geometry: g)
      for (a, b) in zip(all, all.dropFirst()) { fastest.widen(Steps(a, b)) }
    }
    for opening in [true, false] {
      for share in [0.1, 0.25, 0.4, 0.55, 0.7, 0.85, 0.95] {
        let turn = IslandTransition.duration(style, opens: opening) * share
        let all = turnedFrames(style, opening: opening, turnAt: turn, geometry: g)
        let ti = all.firstIndex { $0.turned } ?? 0
        for (i, (a, b)) in zip(all, all.dropFirst()).enumerated() {
          let s = Steps(a.frame, b.frame)
          #expect(
            s.within(fastest), "\(style) \(opening) \(share), \(i + 1 - ti) frames after the turn")
          #expect(lightsFollow(a.lights, b.lights, within: 1.6), "\(style) \(opening) \(share)")
        }
        // It ends at the other end, at rest.
        let last = all.last!.frame
        #expect(isRestingLight(last))
        #expect(opening ? last.content < 1e-6 : last.content == 1)
      }
    }
  }

  /// No dark glass lingers around the orb: whenever the card's shape is about the gathered
  /// drop's size, there is no glass, only the orb's light.
  @Test(arguments: [IslandTransition.Style.drop, .capsule, .bridge])
  func noGlassIsLeftAtTheOrbsSize(style: IslandTransition.Style) {
    let g = geometry()
    let drop = g.dropRadius * 2
    for opening in [true, false] {
      for frame in frames(style, opening: opening, geometry: g) {
        let rect: CGRect
        switch frame.outline {
        case .box(let r, _, _): rect = r
        case .bridge(_, _, let r, _, _, _, _): rect = r
        case .cells: continue
        }
        let orb = CGPoint(x: frame.orbOffset, y: 0)
        let atOrb = hypot(rect.midX - orb.x, rect.midY - orb.y) < drop
        if max(rect.width, rect.height) < drop * 1.8, atOrb {
          #expect(frame.glass < 0.05, "\(style) \(opening): \(rect.size) with glass \(frame.glass)")
        }
      }
    }
  }

  /// The bridge's glass is gone before its blob reaches the orb's light: no dark disc under
  /// the light, not for a frame.
  @Test func theBridgesGlassIsGoneBeforeItsBlobReachesTheLight() {
    for height in [268.0, 140.0] {
      let g = IslandTransitionGeometry(
        cardSize: CGSize(width: 560, height: height), orbInset: 60, shift: 0, nearRadius: 14,
        farRadius: 32, growsUpward: false, isDocked: true, unit: 42)
      for opening in [true, false] {
        for frame in frames(.bridge, opening: opening, geometry: g) {
          guard case .bridge(let orb, _, let rect, _, _, _, _) = frame.outline else { continue }
          // The light's soft edge, with room to spare: a faint disc showed at 1.4 times.
          let light = g.dropRadius * CGFloat(max(frame.swell, 1)) * 2.2
          let dx = max(rect.minX - orb.x, 0, orb.x - rect.maxX)
          let dy = max(rect.minY - orb.y, 0, orb.y - rect.maxY)
          // The blob, before it spreads into the card (which holds the orb).
          let isBlob = rect.width < 2 * 46 + 8
          if isBlob, hypot(dx, dy) < light {
            #expect(frame.glass < 0.01, "\(opening): blob \(rect) with glass \(frame.glass)")
          }
        }
      }
    }
  }

  /// Closing, the gathered drop is visibly bigger within a fifth of a second.
  @Test func theParticleDropSwellsVisiblyAtOnce() {
    let all = frames(.particles, opening: false)
    let fifth = Int((0.2 / step).rounded())
    #expect(all[fifth].swell > 1.25)
  }

  /// Mid-open, Particles turn back: the lights out fly into the drop, which swells and bursts.
  @Test func particlesCalledBackMidOpenSwellAndBurst() {
    let all = turnedFrames(.particles, opening: true, turnAt: 0.6, geometry: geometry())
    #expect(all.contains { $0.frame.swell > 1.4 })
    #expect(all.contains { $0.frame.burst > 0.3 })
  }

  /// Mid-close, the swollen drop buds the called-in particles out again and the card forms.
  @Test func particlesTurnedMidCloseFormTheCardAgain() {
    let g = geometry()
    let all = turnedFrames(.particles, opening: false, turnAt: 0.7, geometry: g)
    let turnIndex = all.firstIndex { $0.turned }!
    #expect(all[(turnIndex + 30)...].contains { !$0.lights.isEmpty })
    #expect(all.last!.frame.content == 1)
    #expect(covered(all.last!.frame, g, field: all.last!.field) == 1)
  }

  /// The founder's ask: closing, the gathered drop swells from the very first frame and keeps
  /// growing with the particles coming in, to about 2.3 times its size, until it bursts.
  @Test func theParticleDropSwellsFromTheFirstFrameUntilItBursts() {
    let all = frames(.particles, opening: false)
    #expect(all[1].swell > 1)
    #expect(all[1].gather > 0)
    let pop = Int((IslandParticleField.burstSeconds / step).rounded(.down))
    for index in 1..<pop {
      #expect(all[index].swell > all[index - 1].swell)
    }
    #expect(abs(all[pop].swell - IslandParticleField.fullSwell) < 0.1)
    // It bursts: the drops shoot past their ring, with sparks.
    #expect(all[pop...].contains { $0.burst > 0.3 })
    #expect(all[pop...].contains { $0.sparkAlpha > 0.5 })
  }

  /// It bursts once the last particle has melted into the drop: any light still flying then is
  /// already inside it.
  @Test func theParticleDropBurstsOnceTheLastParticleIsIn() {
    let g = geometry()
    let field = IslandParticleField(geometry: g)
    field.prepare(began: 0, drift: 0)
    let early = IslandTransitionFrame.make(
      .particles, opening: false, position: 0.4, geometry: g, field: field)
    #expect(early.lightCount > 0)
    let pop = IslandTransitionFrame.make(
      .particles, opening: false, position: IslandParticleField.burstSeconds, geometry: g,
      field: field)
    let inside = OrbMorph.dropRadius * pop.swell
    for index in 0..<pop.lightCount {
      let x = Double(field.lights[3 * index])
      let y = Double(field.lights[3 * index + 1])
      #expect((x * x + y * y).squareRoot() < inside)
    }
    #expect(IslandParticleField.closeSeconds >= 1.0 && IslandParticleField.closeSeconds <= 1.2)
    #expect(IslandParticleField.openSeconds <= 0.95)
  }

  /// The drops boil while they bud particles and shrink as they give their light away.
  @Test func openingParticlesBoilTheDropsAndBudFromThem() {
    let all = frames(.particles, opening: true)
    let middle = all[all.count / 3]
    #expect(middle.boil > 0.5)
    #expect(middle.shrink < 0.9)
    #expect(middle.driftBoost > 0)
    #expect(middle.lightCount > 0)
    // A bud starts at its drop's edge.
    let g = geometry()
    let field = IslandParticleField(geometry: g)
    field.prepare(began: 0, drift: 0)
    let first = field.particlesStartingNearTheirDrop(geometry: g)
    #expect(first)
  }

  @Test func aboutAHundredAndSixtyParticlesWhateverTheCard() {
    for size in [CGSize(width: 560, height: 268), CGSize(width: 560, height: 480)] {
      let g = IslandTransitionGeometry(
        cardSize: size, orbInset: 60, shift: 0, nearRadius: 14, farRadius: 32, growsUpward: false,
        isDocked: true, unit: 42)
      let field = IslandParticleField(geometry: g)
      #expect(field.count > 120 && field.count < 200)
    }
  }

  @Test func reduceMotionIsAShortCrossfade() {
    #expect(IslandTransition.Style(.particles, reduceMotion: true) == .fade)
    #expect(IslandTransition.duration(.fade, opens: true) <= 0.2)
    let half = IslandTransitionFrame.make(
      .fade, opening: true, position: 0.075, geometry: geometry())
    #expect(half.glass > 0.3 && half.glass < 0.7)
    #expect(isRestingLight(half))
  }

  @Test(arguments: [IslandTransition.Style.drop, .capsule, .bridge])
  func theShortStylesTakeAboutHalfASecond(style: IslandTransition.Style) {
    #expect(IslandTransition.duration(style, opens: true) <= 0.45)
    #expect(IslandTransition.duration(style, opens: false) <= 0.5)
    // The quick variant, for opens and closes nobody clicked for.
    let quick = IslandTransition(style: style, opening: true, at: 0, quick: true)
    #expect(quick.endTime < 0.3)
  }
}

/// One frame as the renderer draws it, with its particle lights.
private struct Drawn {
  var frame: IslandTransitionFrame
  var lights: [Float]
  var turned: Bool
  var field: IslandParticleField
}

/// Frames of a transition turned `turnAt` seconds in, through its end, drawn the way
/// `IslandMotionRenderer` draws them: the field prepared each frame, and the turned
/// transition blending out of the last frame shown.
private func turnedFrames(
  _ style: IslandTransition.Style, opening: Bool, turnAt: Double,
  geometry g: IslandTransitionGeometry
) -> [Drawn] {
  let field = IslandParticleField(geometry: g)
  var transition = IslandTransition(style: style, opening: opening, at: 0)
  var shown: IslandTransitionFrame?
  var from: IslandTransitionFrame?
  var drawn: [Drawn] = []
  var time = 0.0
  var hasTurned = false
  while true {
    if !hasTurned && time >= turnAt {
      hasTurned = true
      transition.reverse(at: time)
      from = shown
    }
    field.prepare(began: transition.began, drift: 3 + time * 1.8, turned: transition.turned)
    let frame = IslandTransitionFrame.make(
      transition, at: time, geometry: g, drift: 3 + time * 1.8, field: field, from: from)
    drawn.append(
      Drawn(
        frame: frame, lights: style == .particles ? field.lights : [], turned: hasTurned,
        field: field))
    shown = frame
    if transition.isFinished(at: time) { break }
    time += step
  }
  return drawn
}

/// How much a frame's values changed from the one before.
private struct Steps {
  var values = [Double](repeating: 0, count: 9)

  init() {}

  init(_ a: IslandTransitionFrame, _ b: IslandTransitionFrame) {
    values = [
      Double(abs(b.orbOffset - a.orbOffset)), abs(b.gather - a.gather), abs(b.swell - a.swell),
      abs(b.content - a.content), abs(b.glass - a.glass), Double(outlineStep(a.outline, b.outline)),
      abs(b.burst - a.burst), abs(b.shrink - a.shrink), abs(b.ownsDrops - a.ownsDrops),
    ]
  }

  mutating func widen(_ other: Steps) {
    values = zip(values, other.values).map { max($0, $1) }
  }

  /// No value changed much faster than in `fastest`: a turn blends into a choreography that is
  /// itself moving, so a little over its own speed, never a jump.
  func within(_ fastest: Steps) -> Bool {
    zip(values, fastest.values).allSatisfy { $0 <= $1 * 1.4 + 0.02 }
  }
}

/// How far an outline's edges moved between two frames, points.
private func outlineStep(_ a: IslandOutline, _ b: IslandOutline) -> CGFloat {
  func rect(_ o: IslandOutline) -> CGRect? {
    switch o {
    case .box(let r, _, _): r
    case .bridge(_, _, let r, _, _, _, _): r
    case .cells: nil
    }
  }
  guard let ra = rect(a), let rb = rect(b) else { return 0 }
  return max(
    abs(ra.minX - rb.minX), abs(ra.maxX - rb.maxX), abs(ra.minY - rb.minY), abs(ra.maxY - rb.maxY))
}

/// Whether each light in `b` is within `within` orb radii of a light in `a`, or new and
/// small (a bud just starting at its drop, a peeling tile's light just starting).
private func lightsFollow(_ a: [Float], _ b: [Float], within: Float) -> Bool {
  stride(from: 0, to: b.count, by: 3).allSatisfy { j in
    if b[j + 2] < 0.09 { return true }
    return stride(from: 0, to: a.count, by: 3).contains { i in
      hypot(a[i] - b[j], a[i + 1] - b[j + 1]) < within
    }
  }
}

extension IslandParticleField {
  /// Whether the first particle's light, the frame it buds, sits at a drop's edge.
  func particlesStartingNearTheirDrop(geometry g: IslandTransitionGeometry) -> Bool {
    var t = 0.0
    var frame = open(t, geometry: g, drift: 0)
    while frame.lightCount == 0 && t < 1 {
      t += 0.002
      frame = open(t, geometry: g, drift: 0)
    }
    guard frame.lightCount > 0 else { return false }
    let x = CGFloat(lights[0])
    let y = CGFloat(lights[1])
    return (0..<OrbDrops.count).contains { drop in
      let d = OrbDrops.boiled(drop, drift: 0, frame: frame)
      return abs(hypot(x - d.centre.x, y - d.centre.y) - d.radius * 0.3) < 0.05
    }
  }
}

// MARK: Settings: animation off, speed

@Test func animationTurnedOffCrossfades() {
  for animation in IslandAnimation.allCases {
    #expect(IslandTransition.Style(animation, animates: false, reduceMotion: false) == .fade)
    #expect(IslandTransition.Style(animation, animates: true, reduceMotion: true) == .fade)
    #expect(IslandTransition.Style(animation, animates: true, reduceMotion: false) != .fade)
  }
}

@Test(arguments: IslandAnimationSpeed.allCases)
func theSpeedScalesEveryChoreography(speed: IslandAnimationSpeed) {
  for style in styles where style != .fade {
    for opening in [true, false] {
      let base = IslandTransition.duration(style, opens: opening)
      let full = IslandTransition(
        style: style, opening: opening, at: 10, durationScale: speed.durationScale)
      #expect(abs(full.playedSeconds - base * speed.durationScale) < 1e-9)
      #expect(abs(full.endTime - 10 - base * speed.durationScale) < 0.002)
      // Automatic opens and closes stay `quickSpeed` times faster than the chosen speed.
      let quick = IslandTransition(
        style: style, opening: opening, at: 10, quick: true,
        durationScale: speed.durationScale)
      #expect(
        abs(quick.playedSeconds - base * speed.durationScale / IslandTransition.quickSpeed)
          < 1e-9)
      // Halfway through in real time is halfway through the choreography.
      #expect(abs(full.position(at: 10 + full.playedSeconds / 2) - base / 2) < 1e-9)
    }
  }
}

@Test func theCrossfadeKeepsItsLengthAtEverySpeed() {
  let slow = IslandTransition(style: .fade, opening: true, at: 0, durationScale: 1.35)
  #expect(abs(slow.playedSeconds - IslandTransition.duration(.fade, opens: true)) < 1e-9)
}

@Test(arguments: [0.7, 1.35])
func theDropsBoilAtRealTimeWhateverTheSpeed(scale: Double) {
  let g = geometry()
  let field = IslandParticleField(geometry: g)
  field.prepare(began: 0, drift: 3)
  let normal = IslandTransition(style: .particles, opening: true, at: 0)
  let scaled = IslandTransition(style: .particles, opening: true, at: 0, durationScale: scale)
  // The same real moment, early in the open while both boil.
  let realTime = 0.2
  let a = IslandTransitionFrame.make(normal, at: realTime, geometry: g, drift: 3, field: field)
  let b = IslandTransitionFrame.make(scaled, at: realTime, geometry: g, drift: 3, field: field)
  // The boil's clock is real seconds since the start, at either speed.
  #expect(abs(a.boilClock - realTime) < 1e-9)
  #expect(abs(b.boilClock - realTime) < 1e-9)
}
