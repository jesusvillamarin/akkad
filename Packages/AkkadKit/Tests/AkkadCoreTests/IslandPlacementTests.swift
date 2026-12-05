import CoreGraphics
import Testing

@testable import AkkadCore

@Suite struct IslandPlacementTests {
  private let orbSize = CGSize(width: 44, height: 44)
  private let live = CGSize(width: 560, height: 148)
  private let expanded = CGSize(width: 560, height: 420)
  private var sizes: [CGSize] {
    [orbSize, live, expanded, CGSize(width: 560, height: 700)]
  }

  /// A 14" MacBook Pro: 1512 × 982 points, a 32 pt menu bar around a notch 188 pt wide, the
  /// Dock at the bottom.
  private let macBook = IslandScreen(
    frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
    visibleFrame: CGRect(x: 0, y: 70, width: 1512, height: 880),
    notchHeight: 32, leftOfNotch: 662, rightOfNotch: 662, menuBarHeight: 32)

  /// A 1080p display without a notch, a 25 pt menu bar, no Dock.
  private let display = IslandScreen(
    frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
    visibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1055), menuBarHeight: 25)

  // MARK: Notch mode

  @Test func notchedScreenCentersUnderTheNotch() {
    let frame = IslandPlacement.notchFrame(size: live, on: macBook)
    #expect(frame == CGRect(x: 476, y: 802, width: 560, height: 148))
    #expect(frame.midX == 756)
    // Flush under the menu bar.
    #expect(frame.maxY == 950)
  }

  @Test func usesTheNotchNotTheScreenCenter() {
    var screen = macBook
    screen.leftOfNotch = 600
    screen.rightOfNotch = 700
    // The notch spans 600...812.
    #expect(IslandPlacement.notchFrame(size: live, on: screen).midX == 706)
  }

  @Test func notchModeGrowsDownwardOnly() {
    for screen in [macBook, display] {
      let frames = sizes.map { IslandPlacement.notchFrame(size: $0, on: screen) }
      #expect(Set(frames.map(\.maxY)).count == 1)
      #expect(Set(frames.map(\.midX)).count == 1)
    }
  }

  @Test func screenWithoutNotchSitsBelowTheMenuBar() {
    let frame = IslandPlacement.notchFrame(size: live, on: display)
    #expect(frame.maxY == CGFloat(1055 - 8))
    #expect(frame.midX == 960)
  }

  @Test func hiddenMenuBarStillLeavesItsRoom() {
    var screen = display
    screen.visibleFrame = screen.frame
    #expect(IslandPlacement.notchFrame(size: live, on: screen).maxY == CGFloat(1080 - 25 - 8))
  }

  @Test func externalDisplayLeftOfAndBelowThePrimary() {
    let external = IslandScreen(
      frame: CGRect(x: -1920, y: -300, width: 1920, height: 1080),
      visibleFrame: CGRect(x: -1920, y: -300, width: 1920, height: 1055), menuBarHeight: 25)
    let frame = IslandPlacement.notchFrame(size: live, on: external)
    #expect(frame.midX == -960)
    #expect(frame.maxY == CGFloat(-300 + 1055 - 8))
    #expect(external.frame.contains(frame))
  }

  @Test func menuBarTallerThanTheNotchKeepsTheIslandUnderIt() {
    var screen = macBook
    // A 37 pt menu bar around a 32 pt notch.
    screen.visibleFrame = CGRect(x: 0, y: 70, width: 1512, height: 875)
    for size in sizes {
      #expect(IslandPlacement.notchFrame(size: size, on: screen).maxY == 945)
    }
  }

  @Test func hiddenMenuBarOnANotchedScreenSitsUnderTheNotch() {
    var screen = macBook
    screen.visibleFrame = CGRect(x: 0, y: 70, width: 1512, height: 912)
    #expect(IslandPlacement.notchFrame(size: live, on: screen).maxY == 950)
  }

  @Test func notchModeStaysOnANarrowDisplay() {
    let narrow = IslandScreen(
      frame: CGRect(x: 2000, y: 0, width: 400, height: 300),
      visibleFrame: CGRect(x: 2000, y: 0, width: 400, height: 280))
    let frame = IslandPlacement.notchFrame(size: CGSize(width: 300, height: 100), on: narrow)
    #expect(frame.minX >= narrow.frame.minX)
    #expect(frame.maxX <= narrow.frame.maxX)
  }

  @Test func tooTallForTheDisplayNeverMovesIntoTheMenuBar() {
    let short = IslandScreen(
      frame: CGRect(x: 0, y: 0, width: 1024, height: 400),
      visibleFrame: CGRect(x: 0, y: 60, width: 1024, height: 315), menuBarHeight: 25)
    let frame = IslandPlacement.notchFrame(size: CGSize(width: 560, height: 700), on: short)
    // Same top edge as a small island; the bottom is cut off instead.
    #expect(frame.maxY == IslandPlacement.notchFrame(size: live, on: short).maxY)
    #expect(frame.maxY == CGFloat(375 - 8))
  }

  // MARK: Notch screen choice

  @Test func notchModePrefersTheNotchedDisplay() {
    let external = IslandScreen(
      frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
      visibleFrame: CGRect(x: 1512, y: 0, width: 1920, height: 1055))
    // The pointer is on the external display; the island still goes by the camera.
    let index = IslandPlacement.notchScreenIndex(
      of: [external, macBook], pointer: CGPoint(x: 2000, y: 500))
    #expect(index == 1)
  }

  @Test func withoutANotchNotchModeFollowsThePointer() {
    let left = IslandScreen(
      frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
      visibleFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1055))
    #expect(
      IslandPlacement.notchScreenIndex(of: [display, left], pointer: CGPoint(x: -100, y: 10))
        == 1)
    // Pointer on no display: the first one.
    #expect(
      IslandPlacement.notchScreenIndex(of: [display, left], pointer: CGPoint(x: 9000, y: 0))
        == 0)
    #expect(IslandPlacement.notchScreenIndex(of: [], pointer: .zero) == nil)
  }

  // MARK: Floating mode

  private let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)

  @Test func defaultOrbIsTopLeftAndOpensRightDown() {
    let orb = IslandPlacement.defaultOrb(size: orbSize, in: visible)
    #expect(orb == CGRect(x: 16, y: 875 - 44 - 16, width: 44, height: 44))
    #expect(IslandPlacement.opening(forOrb: orb, in: visible) == .rightDown)
  }

  @Test func opensTowardTheSideWithMoreRoom() {
    let topRight = CGRect(x: 1300, y: 800, width: 44, height: 44)
    #expect(
      IslandPlacement.opening(forOrb: topRight, in: visible)
        == IslandOpening(towardLeft: true, upward: false))
    let bottomLeft = CGRect(x: 40, y: 30, width: 44, height: 44)
    #expect(
      IslandPlacement.opening(forOrb: bottomLeft, in: visible)
        == IslandOpening(towardLeft: false, upward: true))
  }

  @Test func islandKeepsTheOrbAtItsCorner() {
    let orb = CGRect(x: 1300, y: 800, width: 44, height: 44)
    let opening = IslandPlacement.opening(forOrb: orb, in: visible)
    let frame = IslandPlacement.floatingFrame(
      size: live, orb: orb, opening: opening, in: visible)
    // Opens left and down: the orb at the top-right corner.
    #expect(frame.maxX == orb.maxX)
    #expect(frame.maxY == orb.maxY)
    #expect(IslandPlacement.orb(size: orbSize, in: frame, opening: opening) == orb)
  }

  @Test func opensUpFromALowOrb() {
    let orb = CGRect(x: 200, y: 20, width: 44, height: 44)
    let opening = IslandPlacement.opening(forOrb: orb, in: visible)
    let frame = IslandPlacement.floatingFrame(
      size: expanded, orb: orb, opening: opening, in: visible)
    #expect(frame.minX == orb.minX)
    #expect(frame.minY == orb.minY)
  }

  @Test(arguments: [
    // Off each edge: left, right, bottom, top.
    CGRect(x: -30, y: 400, width: 44, height: 44),
    CGRect(x: 1430, y: 400, width: 44, height: 44),
    CGRect(x: 700, y: -20, width: 44, height: 44),
    CGRect(x: 700, y: 870, width: 44, height: 44),
  ])
  func floatingFrameIsClampedAtEachEdge(orb: CGRect) {
    let opening = IslandPlacement.opening(forOrb: orb, in: visible)
    for size in sizes {
      let frame = IslandPlacement.floatingFrame(
        size: size, orb: orb, opening: opening, in: visible)
      #expect(visible.contains(frame))
      #expect(frame.size == size)
    }
  }

  @Test func centeredOrbWithoutRoomEitherSideStaysOnScreen() {
    let narrow = CGRect(x: 0, y: 0, width: 1000, height: 875)
    let orb = CGRect(x: 478, y: 400, width: 44, height: 44)
    let opening = IslandPlacement.opening(forOrb: orb, in: narrow)
    let frame = IslandPlacement.floatingFrame(size: live, orb: orb, opening: opening, in: narrow)
    #expect(narrow.contains(frame))
  }

  /// The orb's place in the island's frame: the corner the island mirrors its layout to.
  private func orbCorner(of frame: CGRect, opening: IslandOpening) -> CGRect {
    IslandPlacement.orb(size: orbSize, in: frame, opening: opening)
  }

  @Test(arguments: [
    // One orb per quadrant, and orbs pulled back from each edge (saved off-screen).
    CGRect(x: 200, y: 700, width: 44, height: 44),
    CGRect(x: 1200, y: 700, width: 44, height: 44),
    CGRect(x: 200, y: 100, width: 44, height: 44),
    CGRect(x: 1200, y: 100, width: 44, height: 44),
    CGRect(x: -60, y: 900, width: 44, height: 44),
    CGRect(x: 1500, y: -80, width: 44, height: 44),
  ])
  func orbStaysPutWhenTheIslandOpensAndCloses(saved: CGRect) {
    let orb = IslandPlacement.clamp(saved, to: visible)
    let opening = IslandPlacement.opening(forOrb: orb, in: visible)
    let collapsed = IslandPlacement.floatingFrame(
      size: orbSize, orb: orb, opening: opening, in: visible)
    #expect(collapsed == orb)
    // Each opened shape, and back again: the orb's corner never moves.
    for size in [live, expanded, CGSize(width: 560, height: 700)] {
      let opened = IslandPlacement.floatingFrame(
        size: size, orb: orb, opening: opening, in: visible)
      #expect(visible.contains(opened))
      #expect(orbCorner(of: opened, opening: opening) == orb)
      let closed = IslandPlacement.floatingFrame(
        size: orbSize, orb: orbCorner(of: opened, opening: opening), opening: opening,
        in: visible)
      #expect(closed == collapsed)
    }
  }

  @Test func eachQuadrantOpensAwayFromItsCorner() {
    let cases: [(CGRect, IslandOpening)] = [
      (CGRect(x: 200, y: 700, width: 44, height: 44), .rightDown),
      (
        CGRect(x: 1200, y: 700, width: 44, height: 44),
        IslandOpening(towardLeft: true, upward: false)
      ),
      (
        CGRect(x: 200, y: 100, width: 44, height: 44),
        IslandOpening(towardLeft: false, upward: true)
      ),
      (
        CGRect(x: 1200, y: 100, width: 44, height: 44),
        IslandOpening(towardLeft: true, upward: true)
      ),
    ]
    for (orb, expected) in cases {
      #expect(IslandPlacement.opening(forOrb: orb, in: visible) == expected)
    }
  }

  @Test func islandTooBigForTheRoomMovesOnlyAlongTheClampedAxis() {
    // Opens right and down, but 560 pt don't fit to the right of a centred orb on a narrow
    // screen: the island shifts left (the orb with it, the one case it can't stay put) and
    // keeps its top edge.
    let narrow = CGRect(x: 0, y: 0, width: 1000, height: 875)
    let orb = CGRect(x: 470, y: 700, width: 44, height: 44)
    let opening = IslandPlacement.opening(forOrb: orb, in: narrow)
    let opened = IslandPlacement.floatingFrame(size: live, orb: orb, opening: opening, in: narrow)
    #expect(narrow.contains(opened))
    #expect(opened.maxY == orb.maxY)
    #expect(opened.maxX == narrow.maxX)
  }

  @Test func clampKeepsTheTopOfSomethingTooTall() {
    let tall = CGRect(x: 100, y: -500, width: 200, height: 1000)
    let clamped = IslandPlacement.clamp(tall, to: visible)
    #expect(clamped.maxY == visible.maxY)
    #expect(clamped.minX == 100)
  }
}
