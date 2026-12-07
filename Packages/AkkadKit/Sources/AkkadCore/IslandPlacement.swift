import CoreGraphics

/// One display's geometry, in AppKit screen coordinates (origin at the bottom left of the
/// primary display, y up). Plain values so the placement math is testable without `NSScreen`.
public struct IslandScreen: Equatable, Sendable {
  /// The whole display (`NSScreen.frame`).
  public var frame: CGRect
  /// The display minus the menu bar and the Dock (`NSScreen.visibleFrame`).
  public var visibleFrame: CGRect
  /// The notch's height (`safeAreaInsets.top`); 0 on a display without one.
  public var notchHeight: CGFloat
  /// The widths of the menu bar either side of the notch (`auxiliaryTopLeftArea` and
  /// `auxiliaryTopRightArea`); 0 without a notch. Only widths are used, so the notch is found
  /// the same way whatever coordinate space those rects are in.
  public var leftOfNotch: CGFloat
  public var rightOfNotch: CGFloat
  /// The menu bar's height, for a display whose `visibleFrame` doesn't show it (menu bar
  /// hidden, or a secondary display without one).
  public var menuBarHeight: CGFloat

  public init(
    frame: CGRect, visibleFrame: CGRect, notchHeight: CGFloat = 0, leftOfNotch: CGFloat = 0,
    rightOfNotch: CGFloat = 0, menuBarHeight: CGFloat = 24
  ) {
    self.frame = frame
    self.visibleFrame = visibleFrame
    self.notchHeight = notchHeight
    self.leftOfNotch = leftOfNotch
    self.rightOfNotch = rightOfNotch
    self.menuBarHeight = menuBarHeight
  }

  /// The horizontal centre of the notch, or of the display when it has none.
  public var notchMidX: CGFloat {
    guard notchHeight > 0, leftOfNotch > 0, rightOfNotch > 0 else { return frame.midX }
    let notchMinX = frame.minX + leftOfNotch
    let notchMaxX = frame.maxX - rightOfNotch
    return (notchMinX + notchMaxX) / 2
  }

  /// Where the island may be: the visible frame, and never the room of the menu bar or the
  /// notch, even while the menu bar is hidden.
  public var usableFrame: CGRect {
    let reserved = notchHeight > 0 ? notchHeight : menuBarHeight
    let top = min(visibleFrame.maxY, frame.maxY - reserved)
    return CGRect(
      x: visibleFrame.minX, y: visibleFrame.minY, width: visibleFrame.width,
      height: top - visibleFrame.minY)
  }
}

/// Where the island's window goes (design "The island"). Pure geometry; the app feeds it
/// `NSScreen` values and the island's size.
///
/// Everything hangs from one point, the orb's centre. Resting, the island is a square of twice
/// `orbInset` around it. Open, the card is that wide and tall as it needs, with the orb centred
/// `orbInset` below its top edge (it grows downward) or above its bottom edge (it grows
/// upward, from a low orb). So the orb stays still while the card grows out of it.
public enum IslandPlacement {
  /// From the orb's centre to the island edge it grows away from, and half the side of the
  /// resting island.
  public static let orbInset: CGFloat = 60
  /// The orb's size, at rest and at the top of the card.
  public static let orbDiameter: CGFloat = 84
  /// The side of the square the orb's light is drawn on, over the orb's size: the glow has
  /// room, and a resting orb that takes clicks takes them over the circle that fits it.
  public static let orbLightScale: CGFloat = 1.4
  /// Between the menu bar and the docked island on a display without a notch.
  public static let menuBarGap: CGFloat = 8
  /// The room the island's window keeps beyond the orb, on the side away from the card, so the
  /// light that reaches past the orb while the card opens or closes (a burst, its sparks) fades
  /// out inside the window instead of being cut at its edge. The same in every pose, so the
  /// orb's place in the window never changes; at the notch that room is over the menu bar, and
  /// the light fades before it.
  public static let lightRoom: CGFloat = 60
  /// How far from the notch spot a dropped orb still snaps back to it: sideways either way,
  /// and downward. Anywhere above it (the menu bar, the notch) snaps too.
  public static let snapReach = CGSize(width: 110, height: 70)

  // MARK: Screens

  /// The display for a point: the one under it, else the nearest. With the pointer this is the
  /// screen the user is working on, where the island starts. Nil without displays.
  public static func screenIndex(for point: CGPoint, in screens: [IslandScreen]) -> Int? {
    screens.indices.min {
      distance(from: point, to: screens[$0].frame)
        < distance(
          from: point, to: screens[$1].frame)
    }
  }

  // MARK: The notch

  /// The orb's centre with the island docked at the notch: top centre of the display, the
  /// island's top edge flush under the menu bar (or the notch, whichever reaches lower), or
  /// `menuBarGap` below it on a display without a notch. Centred on the notch.
  public static func dockedOrb(on screen: IslandScreen) -> CGPoint {
    let gap = screen.notchHeight > 0 ? 0 : menuBarGap
    return CGPoint(x: screen.notchMidX, y: screen.usableFrame.maxY - gap - orbInset)
  }

  /// Whether an orb dropped at `orb` goes back to this display's notch.
  public static func snapsToNotch(_ orb: CGPoint, on screen: IslandScreen) -> Bool {
    let dock = dockedOrb(on: screen)
    return abs(orb.x - dock.x) <= snapReach.width && orb.y >= dock.y - snapReach.height
  }

  // MARK: A moved orb

  /// `orb` moved so the resting island is on the display and clear of the menu bar.
  public static func clampOrb(_ orb: CGPoint, to screen: IslandScreen) -> CGPoint {
    let usable = screen.usableFrame
    return CGPoint(
      x: clamped(orb.x - orbInset, length: 2 * orbInset, in: usable.minX, usable.maxX)
        + orbInset,
      y: clamped(orb.y - orbInset, length: 2 * orbInset, in: usable.minY, usable.maxY)
        + orbInset)
  }

  /// Whether the card grows upward from this orb: only when the `tallest` island doesn't fit
  /// below it and there is more room above.
  public static func growsUpward(orb: CGPoint, tallest: CGFloat, on screen: IslandScreen)
    -> Bool
  {
    let usable = screen.usableFrame
    let below = orb.y + orbInset - usable.minY
    let above = usable.maxY - (orb.y - orbInset)
    return below < tallest && above > below
  }

  /// How far sideways a card of `width` sits from centred on the orb so it stays on the
  /// display: 0 when centred fits. A card wider than the display keeps its leading edge.
  public static func cardShift(orb: CGPoint, width: CGFloat, on screen: IslandScreen) -> CGFloat {
    let usable = screen.usableFrame
    let centred = orb.x - width / 2
    return clamped(centred, length: width, in: usable.minX, usable.maxX) - centred
  }

  // MARK: The window

  /// The window holding an island of `size` whose card sits `shift` sideways from the orb. It
  /// is pinned to the orb: centred on it horizontally (wide enough on both sides for a shifted
  /// card) and with its top (growing down) or bottom (growing up) edge `orbInset` from the
  /// orb's centre, plus `behind` of room past that edge. Resizing it therefore never moves the
  /// orb. An island taller than the room is cut off at the far end rather than moved.
  public static func windowFrame(
    size: CGSize, orb: CGPoint, growsUpward: Bool, shift: CGFloat, behind: CGFloat = 0
  ) -> CGRect {
    let width = size.width + 2 * abs(shift)
    let height = size.height + behind
    return CGRect(
      x: orb.x - width / 2,
      y: growsUpward ? orb.y - orbInset - behind : orb.y + orbInset + behind - height,
      width: width, height: height)
  }

  // MARK: Helpers

  /// The origin on one axis that keeps a span of `length` between `low` and `high`, or at
  /// `low` when the span is longer than that.
  private static func clamped(
    _ origin: CGFloat, length: CGFloat, in low: CGFloat, _ high: CGFloat
  ) -> CGFloat {
    guard length <= high - low else { return low }
    return min(max(origin, low), high - length)
  }

  private static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
    let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
    let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
    return hypot(dx, dy)
  }
}
