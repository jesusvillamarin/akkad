import CoreGraphics
import Testing

@testable import AkkadCore

@Suite struct IslandPlacementTests {
  private let inset = IslandPlacement.orbInset
  private let resting = CGSize(
    width: 2 * IslandPlacement.orbInset, height: 2 * IslandPlacement.orbInset)
  private let live = CGSize(width: 560, height: 220)
  private let expanded = CGSize(width: 560, height: 480)
  private var sizes: [CGSize] {
    [resting, live, expanded, CGSize(width: 560, height: 700)]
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

  /// A MacBook to the left of that display, as the main display's neighbour.
  private let sideMacBook = IslandScreen(
    frame: CGRect(x: -1728, y: -37, width: 1728, height: 1117),
    visibleFrame: CGRect(x: -1728, y: -37, width: 1728, height: 1085),
    notchHeight: 32, leftOfNotch: 771.5, rightOfNotch: 771.5, menuBarHeight: 22)

  // MARK: Which screen

  /// With an external monitor in front, the island starts where the pointer is, not on the
  /// laptop's screen just because that one has the notch.
  @Test func startsOnTheScreenUnderThePointer() {
    let screens = [display, sideMacBook]
    #expect(IslandPlacement.screenIndex(for: CGPoint(x: 1059, y: 61), in: screens) == 0)
    #expect(IslandPlacement.screenIndex(for: CGPoint(x: -800, y: 900), in: screens) == 1)
  }

  @Test func aPointOffEveryScreenTakesTheNearestOne() {
    let screens = [display, sideMacBook]
    #expect(IslandPlacement.screenIndex(for: CGPoint(x: 2500, y: 500), in: screens) == 0)
    #expect(IslandPlacement.screenIndex(for: CGPoint(x: -3000, y: 0), in: screens) == 1)
    // The very top edge belongs to the screen, though CGRect.contains leaves it out.
    #expect(IslandPlacement.screenIndex(for: CGPoint(x: 900, y: 1080), in: screens) == 0)
    #expect(IslandPlacement.screenIndex(for: .zero, in: []) == nil)
  }

  // MARK: The notch

  @Test func dockedOrbSitsUnderTheNotch() {
    let orb = IslandPlacement.dockedOrb(on: macBook)
    // Centred on the notch, its square's top flush under the menu bar.
    #expect(orb == CGPoint(x: 756, y: 950 - inset))
  }

  @Test func usesTheNotchNotTheScreenCenter() {
    var screen = macBook
    screen.leftOfNotch = 600
    screen.rightOfNotch = 700
    // The notch spans 600...812.
    #expect(IslandPlacement.dockedOrb(on: screen).x == 706)
  }

  @Test func screenWithoutNotchDocksBelowTheMenuBar() {
    let orb = IslandPlacement.dockedOrb(on: display)
    #expect(orb == CGPoint(x: 960, y: 1055 - 8 - inset))
  }

  @Test func hiddenMenuBarStillLeavesItsRoom() {
    var screen = display
    screen.visibleFrame = screen.frame
    #expect(IslandPlacement.dockedOrb(on: screen).y == 1080 - 25 - 8 - inset)
  }

  @Test func menuBarTallerThanTheNotchKeepsTheIslandUnderIt() {
    var screen = macBook
    // A 37 pt menu bar around a 32 pt notch.
    screen.visibleFrame = CGRect(x: 0, y: 70, width: 1512, height: 875)
    #expect(IslandPlacement.dockedOrb(on: screen).y == 945 - inset)
  }

  @Test func hiddenMenuBarOnANotchedScreenSitsUnderTheNotch() {
    var screen = macBook
    screen.visibleFrame = CGRect(x: 0, y: 70, width: 1512, height: 912)
    #expect(IslandPlacement.dockedOrb(on: screen).y == 950 - inset)
  }

  @Test func dockedIslandGrowsDownwardFromTheSameTop() {
    for screen in [macBook, display, sideMacBook] {
      let orb = IslandPlacement.dockedOrb(on: screen)
      let frames = sizes.map {
        IslandPlacement.windowFrame(size: $0, orb: orb, growsUpward: false, shift: 0)
      }
      #expect(Set(frames.map(\.maxY)).count == 1)
      #expect(Set(frames.map(\.midX)).count == 1)
      // Never over the menu bar.
      #expect(frames[0].maxY <= screen.usableFrame.maxY)
    }
  }

  /// The resting window holds the orb's whole light, so the glow is never cut, and neither it
  /// nor the area that takes the orb's clicks reaches past the window into the menu bar.
  @Test func theRestingWindowHoldsTheOrbsWholeLight() {
    let light = IslandPlacement.orbDiameter * IslandPlacement.orbLightScale
    #expect(light <= 2 * inset)
  }

  // MARK: Snapping back

  @Test func droppingNearTheTopCentreSnapsToTheNotch() {
    let dock = IslandPlacement.dockedOrb(on: macBook)
    for offset in [CGPoint.zero, CGPoint(x: 90, y: -50), CGPoint(x: -90, y: 30)] {
      let orb = CGPoint(x: dock.x + offset.x, y: dock.y + offset.y)
      #expect(IslandPlacement.snapsToNotch(orb, on: macBook))
    }
  }

  @Test func droppingElsewhereStaysThere() {
    let dock = IslandPlacement.dockedOrb(on: macBook)
    for offset in [CGPoint(x: 200, y: 0), CGPoint(x: -200, y: 0), CGPoint(x: 0, y: -150)] {
      let orb = CGPoint(x: dock.x + offset.x, y: dock.y + offset.y)
      #expect(!IslandPlacement.snapsToNotch(orb, on: macBook))
    }
  }

  /// Dragged up into the menu bar over the notch: still the notch.
  @Test func droppingOnTheNotchItselfSnaps() {
    #expect(IslandPlacement.snapsToNotch(CGPoint(x: 756, y: 975), on: macBook))
  }

  // MARK: A moved orb

  private let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
  private var plain: IslandScreen {
    IslandScreen(frame: visible, visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875))
  }

  @Test(arguments: [
    // Off each edge: left, right, bottom, top (into the menu bar).
    CGPoint(x: -30, y: 400), CGPoint(x: 1500, y: 400), CGPoint(x: 700, y: -20),
    CGPoint(x: 700, y: 899),
  ])
  func aMovedOrbIsKeptOnScreenAndOutOfTheMenuBar(saved: CGPoint) {
    let orb = IslandPlacement.clampOrb(saved, to: plain)
    let square = IslandPlacement.windowFrame(size: resting, orb: orb, growsUpward: false, shift: 0)
    #expect(plain.usableFrame.contains(square))
  }

  @Test func anOrbAlreadyOnScreenIsLeftAlone() {
    let orb = CGPoint(x: 300, y: 500)
    #expect(IslandPlacement.clampOrb(orb, to: plain) == orb)
  }

  @Test func restingSquareIsTheSameWhicheverWayItGrows() {
    let orb = CGPoint(x: 300, y: 500)
    let down = IslandPlacement.windowFrame(size: resting, orb: orb, growsUpward: false, shift: 0)
    let up = IslandPlacement.windowFrame(size: resting, orb: orb, growsUpward: true, shift: 0)
    #expect(down == up)
    #expect(down == CGRect(x: 300 - inset, y: 500 - inset, width: 2 * inset, height: 2 * inset))
  }

  /// Room behind the orb is added past the edge the island hangs from: the orb and the card
  /// stay where they were.
  @Test func roomBehindTheOrbLeavesTheIslandInPlace() {
    let orb = CGPoint(x: 300, y: 500)
    let size = CGSize(width: 560, height: 400)
    for upward in [false, true] {
      let plain = IslandPlacement.windowFrame(
        size: size, orb: orb, growsUpward: upward, shift: 0)
      let roomy = IslandPlacement.windowFrame(
        size: size, orb: orb, growsUpward: upward, shift: 0, behind: 60)
      #expect(roomy.height == plain.height + 60)
      #expect(roomy.contains(plain))
      #expect(upward ? roomy.maxY == plain.maxY : roomy.minY == plain.minY)
    }
  }

  @Test func growsDownwardWhileTheTallestIslandFitsBelow() {
    // 480 pt fit below a high orb, and below a middle one with more room above.
    for y in [800.0, 460.0] {
      #expect(!IslandPlacement.growsUpward(orb: CGPoint(x: 700, y: y), tallest: 480, on: plain))
    }
  }

  @Test func growsUpwardFromALowOrb() {
    #expect(IslandPlacement.growsUpward(orb: CGPoint(x: 700, y: 120), tallest: 480, on: plain))
  }

  @Test func withoutRoomEitherWayItTakesTheBiggerSide() {
    #expect(!IslandPlacement.growsUpward(orb: CGPoint(x: 700, y: 600), tallest: 2000, on: plain))
    #expect(IslandPlacement.growsUpward(orb: CGPoint(x: 700, y: 200), tallest: 2000, on: plain))
  }

  @Test func cardIsCentredOnTheOrbWhenThereIsRoom() {
    #expect(IslandPlacement.cardShift(orb: CGPoint(x: 700, y: 500), width: 560, on: plain) == 0)
  }

  @Test func cardSlidesInsideTheScreenNearAnEdge() {
    // The orb 100 pt from the left: a centred card would start at -180.
    #expect(IslandPlacement.cardShift(orb: CGPoint(x: 100, y: 500), width: 560, on: plain) == 180)
    #expect(
      IslandPlacement.cardShift(orb: CGPoint(x: 1396, y: 500), width: 560, on: plain) == -236)
  }

  /// The window is pinned to the orb: centred on it and with the same edge for every size, so
  /// resizing never moves the orb. A card slid aside gets a window wide enough on both sides.
  @Test(arguments: [false, true], [0.0, 180.0, -236.0])
  func windowStaysPinnedToTheOrb(upward: Bool, shift: Double) {
    let orb = CGPoint(x: 700, y: 450)
    for size in sizes {
      let isResting = size == resting
      let window = IslandPlacement.windowFrame(
        size: size, orb: orb, growsUpward: upward, shift: isResting ? 0 : shift)
      #expect(window.midX == orb.x)
      #expect(upward ? window.minY == orb.y - inset : window.maxY == orb.y + inset)
      let card = CGRect(
        x: orb.x + (isResting ? 0 : shift) - size.width / 2, y: window.minY, width: size.width,
        height: size.height)
      #expect(window.contains(card))
      #expect(window.height == size.height)
    }
  }

  @Test func narrowDisplayKeepsTheCardsLeadingEdge() {
    let narrow = IslandScreen(
      frame: CGRect(x: 2000, y: 0, width: 400, height: 300),
      visibleFrame: CGRect(x: 2000, y: 0, width: 400, height: 280))
    let orb = IslandPlacement.dockedOrb(on: narrow)
    let shift = IslandPlacement.cardShift(orb: orb, width: 560, on: narrow)
    #expect(orb.x + shift - 280 == narrow.frame.minX)
  }
}
