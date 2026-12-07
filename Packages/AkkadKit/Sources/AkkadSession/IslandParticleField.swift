import CoreGraphics
import Foundation

/// The particles of the Particles style, for one card: where each lands on the card (a regular
/// grid of cells), when it leaves, and the buffers each frame fills for the shaders. Built once
/// per card geometry; a frame only rewrites the preallocated buffers, so drawing allocates
/// nothing per particle.
///
/// **Open** (`openSeconds`): each drop boils on its own (pulsing, wobbling, a faster turn) and
/// shrinks as it gives its light away. A particle buds out of the drop that faces its cell,
/// joined to it by a liquid neck (the shader melts the two together), pinches off, flies out on a
/// slight curve and lands: its cell's glass grows as a disc that merges with its neighbours, so
/// the card forms as a wet front from the orb outwards. The drops fill again at the end.
///
/// **Close** (`closeSeconds`): the drops gather into one from the first frame, and that drop
/// starts swelling at once. The card peels into particles from its far edges inward; each tile
/// shrinks and its light flies into the drop, which swells in step with what has come in,
/// trembling more as it fills, to about 2.3 times its size. Just after the last one it bursts:
/// the drops shoot past their ring and spring back, with a ring of sparks.
///
/// **Turns.** A click mid-way plays the other direction from what is on screen, particle by
/// particle (`prepare(… turned: true)` keeps each one's last state): opening, the particles in
/// flight turn back into the drops and the close's call-in and burst follow; closing, the lights
/// on their way in fly back to their cells, the tiles not yet peeled stay, and the swollen drop
/// buds the rest out again.
public final class IslandParticleField {
  /// How long each plays. The timings below are written in design time (`designOpenSeconds`,
  /// `designCloseSeconds`) and play compressed in proportion, every phase kept.
  public static let openSeconds = 0.9
  public static let closeSeconds = 1.1
  static let designOpenSeconds = 1.4
  /// The last particle reaches the drop (`lastArrival`), the drop bursts (`popAt`) and the
  /// drops settle back on their ring.
  static let designCloseSeconds = popAt + 0.6
  /// Design seconds per second played.
  static let openPace = designOpenSeconds / openSeconds
  static let closePace = designCloseSeconds / closeSeconds
  /// When the drop bursts, in seconds played.
  public static let burstSeconds = popAt / closePace
  static let lastArrival = maxPeel + flightSeconds
  /// A particle melts into the swollen drop well before it reaches its centre: the burst
  /// follows the last one that is seen.
  static let popAt = lastArrival - 0.12
  /// The latest a tile starts peeling, and how long its particle takes to reach the drop.
  static let maxPeel = 0.67
  static let flightSeconds = 0.5
  /// How long a particle stays joined to its drop while it buds.
  static let budSeconds = 0.14
  /// About this many particles, whatever the card's size.
  static let targetCount = 160.0
  /// The gathered drop's size when the last particle is in.
  static let fullSwell = 2.3
  /// The particles' brightness while they are called in, over the drops'.
  static let closeParticleGain = 0.42

  private struct Particle {
    /// Its cell's centre, in the island's coordinates.
    var target: CGPoint
    /// Its distance from the orb over the farthest particle's, 0…1.
    var reach: Double
    /// When it buds, opening; when its tile peels, closing.
    var emit: Double
    var peel: Double
    /// How far its flight bows sideways, points.
    var curve: CGFloat
    /// Its own place and size within its cell, so the cells never read as a grid: where its
    /// light starts (points from the cell's centre) and how large it is.
    var jitter: CGPoint
    var size: Double
  }

  public let geometry: IslandTransitionGeometry
  public let columns: Int
  public let rows: Int
  public let cellSize: CGSize
  private let particles: [Particle]
  /// The drop each particle buds from, chosen when a transition starts.
  private var sources: [Int]
  private var preparedFor: Double?
  /// Where each particle was in the last frame: its light (x, y, radius in orb radii from the
  /// orb's centre; radius 0 for none) and what it was doing.
  private var now: [Float]
  private var kinds: [Kind]
  /// The same at the turn, when the transition being drawn turned from another.
  private var from: [Float]
  private var fromKinds: [Kind]
  private var fromCells: [Float]
  private var isTurned = false
  /// Of the particles out of the drops at a close's turn, the share of all of them: a turn
  /// early in the open calls fewer in, so the drop swells less.
  private var turnShare = 1.0

  private enum Kind: UInt8 {
    /// In the drops: not out yet, or back in.
    case inDrops
    /// A light out of the drops, budding or flying.
    case flying
    /// Settled in its cell: landed, or a tile not yet peeled.
    case settled
  }
  /// This frame's lights: x, y and radius per particle, in orb radii from the orb's centre.
  public private(set) var lights: [Float]
  /// This frame's cells, row by row: the half side of the cell's glass, its corner radius,
  /// and its offset from the cell's centre (points).
  public private(set) var cells: [Float]
  /// The most lights any frame held, for measuring.
  public private(set) var peakLights = 0

  public init(geometry: IslandTransitionGeometry) {
    self.geometry = geometry
    let card = geometry.card
    let side = max((card.width * card.height / Self.targetCount).squareRoot(), 12)
    columns = max(Int((card.width / side).rounded()), 1)
    rows = max(Int((card.height / side).rounded()), 1)
    cellSize = CGSize(width: card.width / CGFloat(columns), height: card.height / CGFloat(rows))
    var random = SplitMix(seed: 7)
    var targets: [(CGPoint, CGFloat)] = []
    var farthest: CGFloat = 1
    var nearest = CGFloat.infinity
    let orb = CGPoint(x: geometry.shift, y: 0)
    for row in 0..<rows {
      for column in 0..<columns {
        let target = CGPoint(
          x: card.minX + (CGFloat(column) + 0.5) * cellSize.width,
          y: card.minY + (CGFloat(row) + 0.5) * cellSize.height)
        let distance = hypot(target.x - orb.x, target.y - orb.y)
        farthest = max(farthest, distance)
        nearest = min(nearest, distance)
        targets.append((target, distance))
      }
    }
    particles = targets.map { target, distance in
      let reach = Double(distance / farthest)
      let jitter = random.next()
      // The far edges peel first, so the card comes apart from the outside in; the nearest
      // cell peels last, at `maxPeel`.
      let inward = Double((farthest - distance) / max(farthest - nearest, 1))
      let peel = 0.1 + inward * 0.41 + jitter * 0.16
      let curve = CGFloat(random.next() * 2 - 1) * 36
      let offset = CGPoint(
        x: CGFloat(random.next() * 2 - 1) * 0.22 * side,
        y: CGFloat(random.next() * 2 - 1) * 0.22 * side)
      return Particle(
        target: target, reach: reach, emit: 0.08 + reach * 0.55 + jitter * 0.08,
        peel: min(peel, Self.maxPeel), curve: curve, jitter: offset,
        size: 0.85 + 0.35 * random.next())
    }
    sources = Array(repeating: 0, count: particles.count)
    now = Array(repeating: 0, count: particles.count * 3)
    kinds = Array(repeating: .inDrops, count: particles.count)
    from = now
    fromKinds = kinds
    fromCells = Array(repeating: 0, count: particles.count * 4)
    lights = []
    lights.reserveCapacity(particles.count * 3)
    cells = Array(repeating: 0, count: particles.count * 4)
  }

  public var count: Int { particles.count }

  /// Picks, for the transition that began at `began` with the drops' clock at `drift`, the
  /// drop each particle buds from: the one that will face its cell when it leaves. `turned`:
  /// it turned from the transition drawn until now, so each particle carries on from its last
  /// frame.
  public func prepare(began: Double, drift: Double, turned: Bool = false, opening: Bool = true) {
    guard preparedFor != began else { return }
    preparedFor = began
    isTurned = turned
    if turned {
      // Once per click: copying here is no per-frame cost.
      from = now
      fromKinds = kinds
      fromCells = cells
      let out = fromKinds.reduce(0) { $0 + ($1 == .inDrops ? 0 : 1) }
      // A whole tile with fewer than two whole neighbours would stand alone as a dark piece
      // while the card comes back: it goes back to the drops and buds out again instead.
      for index in fromKinds.indices where opening && fromKinds[index] == .settled {
        let row = index / columns
        let column = index % columns
        var whole = 0
        for (r, c) in [(row - 1, column), (row + 1, column), (row, column - 1), (row, column + 1)]
        where r >= 0 && r < rows && c >= 0 && c < columns {
          if kinds[r * columns + c] == .settled { whole += 1 }
        }
        if whole < 2 { fromKinds[index] = .inDrops }
      }
      turnShare = max(Double(out) / Double(max(particles.count, 1)), 0.3)
    } else {
      turnShare = 1
    }
    for (index, particle) in particles.enumerated() {
      // The drops turn about 1.6 times faster while they boil.
      let at = drift + OrbMotion.driftRate * particle.emit * 1.6
      let to = CGPoint(
        x: (particle.target.x - geometry.shift * 0.5) / geometry.unit,
        y: particle.target.y / geometry.unit)
      let length = max(hypot(to.x, to.y), 1e-4)
      var best = 0
      var bestFacing = -2.0
      for drop in 0..<OrbDrops.count {
        let centre = OrbDrops.centre(drop, at)
        let facing =
          Double(centre.x * to.x + centre.y * to.y)
          / max(Double(hypot(centre.x, centre.y) * length), 1e-4)
        if facing > bestFacing {
          bestFacing = facing
          best = drop
        }
      }
      sources[index] = best
    }
  }

  // MARK: Open

  func open(_ t: Double, geometry: IslandTransitionGeometry, drift: Double)
    -> IslandTransitionFrame
  {
    var frame = IslandTransitionFrame()
    let duration = Self.designOpenSeconds
    let end = smooth(duration - 0.1, duration, t)
    frame.boil = smooth(0, 0.25, t) * (1 - smooth(0.7, 1.1, t))
    // The boil's wobble keeps its own pace in real time.
    frame.boilClock = t / Self.openPace
    frame.shrink = 1 - 0.3 * smooth(0.1, 0.4, t) * (1 - smooth(0.9, 1.3, t))
    frame.gain = 1 + 0.35 * frame.boil
    frame.driftBoost = 1.3 * frame.boil
    frame.orbOffset = geometry.shift * CGFloat(smooth(0, 0.6, t))
    frame.outline = .cells(gooey: 0.45 * min(cellSize.width, cellSize.height))
    let unit = geometry.unit
    let orb = CGPoint(x: frame.orbOffset, y: 0)
    let full = 0.75 * Float(max(cellSize.width, cellSize.height))
    lights.removeAll(keepingCapacity: true)
    // How many have landed, counted smoothly so the content never jumps when many land at once.
    var landed = 0.0
    for (index, particle) in particles.enumerated() {
      let cell = index * 4
      // Where it is going, from the orb's centre, in orb radii.
      let to = CGPoint(x: (particle.target.x - orb.x) / unit, y: (particle.target.y - orb.y) / unit)
      if isTurned, fromKinds[index] != .inDrops {
        // Turned from a close: a tile not yet peeled stays (the card left whole, joined to its
        // neighbours; a tile left on its own was sent back to the drops in `prepare`); a light
        // on its way in flies back.
        if fromKinds[index] == .settled {
          for k in 0..<4 { cells[cell + k] = fromCells[cell + k] }
          settle(index)
          landed += 1
          continue
        }
        // Nearest first, as an open lands them, so the card comes back as one wet front from
        // the orb outwards rather than as pieces landing all over it at once.
        let delay = 0.04 + particle.reach * 0.3 + (particle.size - 0.85) / 0.35 * 0.06
        let e = spring(t - delay, 0.45, 0.2)
        let start = CGPoint(x: CGFloat(from[index * 3]), y: CGFloat(from[index * 3 + 1]))
        // A light that had only just left its tile is still over it: the tile's glass stays
        // and the light melts back into it at once, instead of the glass going and coming
        // back under a dot.
        let away = Double(hypot(start.x - to.x, start.y - to.y) * unit)
        let cellSide = Double(max(cellSize.width, cellSize.height))
        let near = 1 - smooth(0.5 * cellSide, 1.5 * cellSide, away)
        // The glass only spreads in the last stretch, centred on the light and growing out of
        // it, and the light stays until it is under.
        let radius =
          mix(Double(from[index * 3 + 2]), 0.08, min(e, 1)) * (1 - smooth(0.9, 0.99, e))
          * mix(1, 1 - smooth(0, 0.18, t), near)
        let spread = Float(smooth(0.8, 0.99, e))
        let at = along(start, to, e, 0)
        let offset = CGPoint(x: (at.x - to.x) * unit, y: (at.y - to.y) * unit)
        let left = Float(mix(1 - smooth(0, 0.08, t), 1, near))
        if full * spread >= fromCells[cell] * left {
          cells[cell] = full * spread
          cells[cell + 1] = full * spread
          cells[cell + 2] = Float(offset.x)
          cells[cell + 3] = Float(offset.y)
        } else {
          for k in 0..<4 { cells[cell + k] = fromCells[cell + k] * left }
        }
        if near > 0 {
          // Still over its tile: the tile fills out again where it is.
          // It fills out when the front coming from the orb reaches it, never ahead of it; until
          // then what is left of it fades like the others.
          let g = Float(smooth(delay, delay + 0.12, t))
          let w = Float(near)
          let fading = Float(1 - smooth(0, 0.1, t))
          for k in 0..<4 {
            let rest = fromCells[cell + k] * fading
            let refill = k < 2 ? rest + (full - rest) * g : rest * (1 - g)
            cells[cell + k] = cells[cell + k] * (1 - w) + refill * w
          }
        }
        if e > 0.9, radius <= 0.004 { settle(index) } else { track(index, at, radius: radius) }
        landed += smooth(0.7, 1, e)
        continue
      }
      let since = t - particle.emit
      // A tile left on its own at a turn fades as quickly as a flying light's glass, until
      // its own light lands there again.
      let leftover = isTurned ? Float(1 - smooth(0, 0.1, t)) : 0
      guard since > 0 else {
        for k in 0..<4 { cells[cell + k] = fromCells[cell + k] * leftover }
        inDrops(index)
        continue
      }
      let drop = OrbDrops.boiled(sources[index], drift: drift, frame: frame)
      let dx = to.x - drop.centre.x
      let dy = to.y - drop.centre.y
      let length = max(hypot(dx, dy), 1e-4)
      let direction = CGPoint(x: dx / length, y: dy / length)
      if since < Self.budSeconds {
        // A bud grows out of the drop toward its cell, still joined to it.
        let out = drop.radius * CGFloat(0.3 + 1.5 * smooth(0, Self.budSeconds, since))
        track(
          index,
          CGPoint(x: drop.centre.x + direction.x * out, y: drop.centre.y + direction.y * out),
          radius: 0.1 * smooth(0, 0.05, since))
        for k in 0..<4 { cells[cell + k] = fromCells[cell + k] * leftover }
        continue
      }
      // Pinched off: it flies to its cell, and the glass spreads there as it lands.
      let e = spring(since - Self.budSeconds, 0.45, 0.2)
      let start = CGPoint(
        x: drop.centre.x + direction.x * drop.radius * 1.8,
        y: drop.centre.y + direction.y * drop.radius * 1.8)
      let radius = mix(0.1, 0.07, min(e, 1)) * (1 - smooth(0.8, 1, e))
      if e > 0.9, radius <= 0.004 {
        settle(index)
      } else {
        track(index, along(start, to, e, particle.curve / unit), radius: radius)
      }
      // The glass spreads under the light as it lands, never ahead of it.
      let spread = Float(smooth(0.72, 1.05, e))
      cells[cell] = full * spread
      cells[cell + 1] = full * spread
      cells[cell + 2] = 0
      cells[cell + 3] = 0
      landed += smooth(0.7, 1, e)
    }
    frame.lightCount = lights.count / 3
    peakLights = max(peakLights, frame.lightCount)
    frame.glass = 1
    let share = landed / Double(max(particles.count, 1))
    // Turned, many land close together: the content comes in over a wider share of them.
    frame.content = mix(smooth(isTurned ? 0.5 : 0.75, 1, share), 1, end)
    return frame
  }

  // MARK: Close

  func close(_ t: Double, geometry: IslandTransitionGeometry, drift: Double)
    -> IslandTransitionFrame
  {
    var frame = IslandTransitionFrame()
    frame.content = 1 - smooth(0, 0.15, t)
    // The particles' light, away from the gathered drop, is softer than the drops': the mass
    // flowing in reads as light on its way, not as a bright sheet over the card.
    frame.particleGain = Self.closeParticleGain
    frame.boilClock = t / Self.closePace
    frame.orbOffset = geometry.shift * CGFloat(1 - smooth(0.15, 1.1, t))
    // Whole tiles meet edge to edge; as they peel they melt into each other, so the card tears
    // off as a liquid rather than coming apart cell by cell.
    let cellMin = Double(min(cellSize.width, cellSize.height))
    frame.outline = .cells(gooey: CGFloat(mix(1, 0.4 * cellMin, smooth(0.04, 0.3, t))))
    let unit = geometry.unit
    let orb = CGPoint(x: frame.orbOffset, y: 0)
    let half = Float(max(cellSize.width, cellSize.height) / 2 + 0.5)
    lights.removeAll(keepingCapacity: true)
    var absorbed = 0.0
    // The particles called in: all of them, or those out of the drops at a turn.
    var called = 0.0
    for (index, particle) in particles.enumerated() {
      let cell = index * 4
      // The tile it peels from: the whole cell, or its glass as it was at a turn.
      var tile0: (Float, Float, Float, Float) = (half, 1, 0, 0)
      if isTurned {
        switch fromKinds[index] {
        case .inDrops:
          // Never out, or already back: nothing to call in.
          cells[cell] = 0
          inDrops(index)
          continue
        case .flying:
          // Turned from an open while out: it turns back into the drop at once.
          called += 1
          let flight = min(t / Self.flightSeconds, 1)
          absorbed += flight
          // Its glass goes with it at once, never left behind as a dark blob.
          let shrink = Float(1 - smooth(0, 0.08, t))
          for k in 0..<4 { cells[cell + k] = fromCells[cell + k] * shrink }
          guard flight < 1 else {
            inDrops(index)
            continue
          }
          let start = CGPoint(x: CGFloat(from[index * 3]), y: CGFloat(from[index * 3 + 1]))
          let e = flight * flight * (3 - 2 * flight)
          track(
            index, along(start, .zero, e, 0),
            radius: mix(Double(from[index * 3 + 2]), 0.12, smooth(0, 0.2, t)))
          continue
        case .settled:
          tile0 = (fromCells[cell], fromCells[cell + 1], fromCells[cell + 2], fromCells[cell + 3])
        }
      }
      called += 1
      let since = t - particle.peel
      guard since > 0 else {
        // Not peeled yet: the whole tile.
        cells[cell] = tile0.0
        cells[cell + 1] = tile0.1
        cells[cell + 2] = tile0.2
        cells[cell + 3] = tile0.3
        settle(index)
        continue
      }
      // The tile shrinks and starts toward the drop; its light carries on. Turned from an
      // open, its glass is a landed disc, larger than the light leaving it: it goes faster and
      // stays where it is, under the light, so no dark blob drifts off on its own.
      let tile = 1 - smooth(0, isTurned ? 0.08 : 0.16, since)
      let flight = min(max((since - 0.08) / (Self.flightSeconds - 0.08), 0), 1)
      absorbed += flight
      let toward = CGPoint(x: orb.x - particle.target.x, y: orb.y - particle.target.y)
      let towardLength = max(hypot(toward.x, toward.y), 1)
      let nudge = isTurned ? 0 : CGFloat(1 - tile) * cellSize.width * 0.4 / towardLength
      cells[cell] = tile0.0 * Float(tile)
      cells[cell + 1] = Float(mix(Double(tile0.0), Double(tile0.1), tile) * tile)
      // What is left of the tile drifts toward its own spot as it goes, off the grid.
      let loose = isTurned ? 0 : CGFloat(1 - tile)
      cells[cell + 2] = tile0.2 * Float(tile) + Float(toward.x * nudge + particle.jitter.x * loose)
      cells[cell + 3] = tile0.3 * Float(tile) + Float(toward.y * nudge + particle.jitter.y * loose)
      guard flight < 1 else {
        inDrops(index)
        continue
      }
      let e = pow(flight, 2.2)
      let from = CGPoint(
        x: (particle.target.x + particle.jitter.x - orb.x) / unit,
        y: (particle.target.y + particle.jitter.y - orb.y) / unit)
      // It leaves as a blob about the size of its tile, large enough to melt into the
      // neighbours peeling with it, and thins to a droplet as it flies.
      let radius =
        particle.size * mix(0.2, 0.09, smooth(0.1, 0.55, flight)) * smooth(0, 0.1, since)
      track(index, along(from, .zero, e, particle.curve * 0.6 / unit), radius: radius)
    }
    frame.lightCount = lights.count / 3
    peakLights = max(peakLights, frame.lightCount)
    frame.glass = 1

    // The gathered drop: it starts gathering and swelling on the first frame, and keeps growing
    // in step with the particles coming in.
    let filled = absorbed / max(called, 1)
    if t < Self.popAt {
      let start = 1 - pow(1 - min(t / 0.3, 1), 2)
      // Seen growing at once: a quick first swell on the clock alone, then in step with what
      // has come in.
      let early = 1 - pow(1 - min(t / 0.35, 1), 3)
      let fill = 0.15 * t / Self.popAt + 0.3 * early + 0.55 * filled
      frame.gather = start
      frame.swell = 1 + (Self.fullSwell - 1) * fill * turnShare
      frame.tremble = fill * fill
      frame.gain = 1 + 0.6 * fill
    } else {
      // The burst: the drops shoot past their ring and spring back, with a ring of sparks.
      let x = t - Self.popAt
      let fade = 1 - smooth(0.42, 0.55, x)
      frame.gather = 1 - smooth(0, 0.1, x)
      // Only seen while gathered: back to its resting size once the drops are apart.
      frame.swell = mix(1, 1 + (Self.fullSwell - 1) * turnShare, 1 - smooth(0.1, 0.4, x))
      frame.burst = 0.65 * smooth(0, 0.06, x) * (1 - spring(x - 0.06, 0.5, 0.35)) * fade
      frame.gain = 1 + 0.6 * frame.gather
      let q = min(x / 0.5, 1)
      frame.sparkRadius = Double(36 + 64 * (1 - pow(1 - q, 3))) / Double(unit)
      frame.sparkAlpha = 1 - q
    }
    return frame
  }

  // MARK: Helpers

  /// Particle `index` is a light at `point` this frame (drawn while it has a size).
  private func track(_ index: Int, _ point: CGPoint, radius: Double) {
    now[index * 3] = Float(point.x)
    now[index * 3 + 1] = Float(point.y)
    now[index * 3 + 2] = Float(radius)
    kinds[index] = .flying
    guard radius > 0.004 else { return }
    lights.append(Float(point.x))
    lights.append(Float(point.y))
    lights.append(Float(radius))
  }

  private func inDrops(_ index: Int) {
    now[index * 3 + 2] = 0
    kinds[index] = .inDrops
  }

  private func settle(_ index: Int) {
    now[index * 3 + 2] = 0
    kinds[index] = .settled
  }

  /// From `a` to `b` at `e`, bowed `curve` sideways in the middle.
  private func along(_ a: CGPoint, _ b: CGPoint, _ e: Double, _ curve: CGFloat) -> CGPoint {
    let dx = b.x - a.x
    let dy = b.y - a.y
    let length = max(hypot(dx, dy), 1e-4)
    let bend = curve * CGFloat(sin(Double.pi * min(max(e, 0), 1)))
    let x = CGFloat(e)
    return CGPoint(x: a.x + dx * x - dy / length * bend, y: a.y + dy * x + dx / length * bend)
  }
}

/// The orb's drops as `Orb.metal` places them, so a particle buds exactly from a drop's edge.
/// Kept in step with the shader's `dropCentre`, `dropSize` and boil by hand.
enum OrbDrops {
  static let count = 6

  static func centre(_ i: Int, _ t: Double) -> CGPoint {
    let fi = Double(i)
    let angle = fi * 1.0472 + t * 0.24 + 0.13 * sin(t * (0.31 + 0.04 * fi) + fi * 2.3)
    let radius =
      0.66 + 0.02 * sin(fi * 1.7 + 0.4) + 0.05 * sin(t * (0.29 + 0.05 * fi) + fi * 2.1)
    return CGPoint(x: radius * cos(angle), y: radius * sin(angle) * 0.96)
  }

  static func size(_ i: Int) -> Double {
    let x = Double(i) * 0.437 + 0.21
    return 0.17 + 0.065 * (x - x.rounded(.down))
  }

  /// Drop `i` as drawn in `frame`: gathered, thrown out, jittered and pulsing by its boil.
  static func boiled(_ i: Int, drift: Double, frame: IslandTransitionFrame)
    -> (centre: CGPoint, radius: CGFloat)
  {
    let fi = Double(i)
    let clock = frame.boilClock
    let ring = centre(i, drift)
    let spread = 1 + frame.burst
    let g = frame.gather
    let jitter = frame.boil * 0.06
    let x = ring.x * spread * (1 - g) + jitter * sin(clock * (13 + fi) + fi * 1.7)
    let y = ring.y * spread * (1 - g) + jitter * cos(clock * (11 + 1.6 * fi) + fi)
    let own =
      size(i) * frame.shrink * (1 + frame.boil * 0.16 * sin(clock * (9 + 1.3 * fi) + fi * 2))
    let radius = mix(own, OrbMorph.dropRadius * frame.swell, g)
    return (CGPoint(x: x, y: y), CGFloat(radius))
  }
}

/// A small, seeded random generator: the same particles for the same card every time.
struct SplitMix {
  var state: UInt64
  init(seed: UInt64) { state = seed }

  mutating func next() -> Double {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    z ^= z >> 31
    return Double(z >> 11) / Double(1 << 53)
  }
}
