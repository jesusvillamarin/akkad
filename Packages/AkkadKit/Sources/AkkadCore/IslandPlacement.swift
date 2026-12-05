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
}

/// Which way the floating island opens from its orb: toward the side with more room, on each
/// axis. The orb stays at the matching corner of the island.
public struct IslandOpening: Equatable, Sendable {
  /// The island extends to the left of the orb (the orb is at its trailing edge).
  public var towardLeft: Bool
  /// The island extends above the orb (the orb is at its bottom edge).
  public var upward: Bool

  public init(towardLeft: Bool, upward: Bool) {
    self.towardLeft = towardLeft
    self.upward = upward
  }

  /// Right and down: the orb at the island's top-left corner.
  public static let rightDown = IslandOpening(towardLeft: false, upward: false)
}

/// Where the island's window goes, for both display modes (design "Display modes"). Pure
/// geometry on `CGRect`s; the app feeds it `NSScreen` values and the island's size.
public enum IslandPlacement {
  /// Between the menu bar and the island on a display without a notch.
  public static let menuBarGap: CGFloat = 8
  /// Between the screen edges and the floating orb's first position.
  public static let orbMargin: CGFloat = 16

  // MARK: Notch

  /// Notch mode: top centre. On a notched display the island's top edge is flush under the
  /// menu bar (or the notch, whichever reaches lower), centred on the notch; without a notch
  /// it is `menuBarGap` below the menu bar. The top edge is the same for every size, so the
  /// island grows downward only, and it never moves up into the menu bar: an island taller
  /// than the display is cut off at the bottom instead. Sideways it is kept on the display.
  public static func notchFrame(size: CGSize, on screen: IslandScreen) -> CGRect {
    let top: CGFloat
    if screen.notchHeight > 0 {
      // The menu bar can be taller than the notch; a hidden one leaves the notch's edge.
      top = min(screen.frame.maxY - screen.notchHeight, screen.visibleFrame.maxY)
    } else {
      let menuBarBottom = min(
        screen.visibleFrame.maxY, screen.frame.maxY - screen.menuBarHeight)
      top = menuBarBottom - menuBarGap
    }
    var rect = CGRect(
      x: screen.notchMidX - size.width / 2, y: top - size.height, width: size.width,
      height: size.height)
    rect.origin.x = clampedOrigin(
      rect.minX, length: size.width, in: screen.frame.minX...screen.frame.maxX)
    return rect
  }

  /// Which display notch mode uses: the one with a notch (the built-in display, next to the
  /// camera), else the one under the pointer, else the first. Nil without displays.
  public static func notchScreenIndex(of screens: [IslandScreen], pointer: CGPoint) -> Int? {
    if let notched = screens.firstIndex(where: { $0.notchHeight > 0 }) { return notched }
    if let underPointer = screens.firstIndex(where: { $0.frame.contains(pointer) }) {
      return underPointer
    }
    return screens.isEmpty ? nil : 0
  }

  // MARK: Floating

  /// The floating orb's first position: the top-left corner of the visible area, so the
  /// island opens right and down and the orb (drawn at the island's top-left) stays put.
  public static func defaultOrb(size: CGSize, in visibleFrame: CGRect) -> CGRect {
    CGRect(
      x: visibleFrame.minX + orbMargin,
      y: visibleFrame.maxY - size.height - orbMargin, width: size.width, height: size.height)
  }

  /// The side with more room from `orb`, on each axis (ties open right and down).
  public static func opening(forOrb orb: CGRect, in visibleFrame: CGRect) -> IslandOpening {
    let roomLeft = orb.minX - visibleFrame.minX
    let roomRight = visibleFrame.maxX - orb.maxX
    let roomBelow = orb.minY - visibleFrame.minY
    let roomAbove = visibleFrame.maxY - orb.maxY
    return IslandOpening(towardLeft: roomLeft > roomRight, upward: roomAbove > roomBelow)
  }

  /// Floating mode: the island of `size` opened from `orb` the way `opening` says, with the orb
  /// at the matching corner, then clamped to `visibleFrame` (never off-screen). At the orb's
  /// own size this is the orb, clamped.
  public static func floatingFrame(
    size: CGSize, orb: CGRect, opening: IslandOpening, in visibleFrame: CGRect
  ) -> CGRect {
    clamp(frame(size: size, orb: orb, opening: opening), to: visibleFrame)
  }

  /// The island of `size` opened from `orb`, not clamped (while the user drags it).
  public static func frame(size: CGSize, orb: CGRect, opening: IslandOpening) -> CGRect {
    CGRect(
      x: opening.towardLeft ? orb.maxX - size.width : orb.minX,
      y: opening.upward ? orb.minY : orb.maxY - size.height,
      width: size.width, height: size.height)
  }

  /// The orb's rect in an island `frame` opened the way `opening` says: its anchor corner.
  /// Used when the user drops a dragged island, so the orb follows where it was dropped.
  public static func orb(size: CGSize, in frame: CGRect, opening: IslandOpening) -> CGRect {
    CGRect(
      x: opening.towardLeft ? frame.maxX - size.width : frame.minX,
      y: opening.upward ? frame.minY : frame.maxY - size.height,
      width: size.width, height: size.height)
  }

  /// `rect` moved (not resized) to lie inside `bounds`. When it is larger than `bounds` it
  /// keeps its leading and top edges inside.
  public static func clamp(_ rect: CGRect, to bounds: CGRect) -> CGRect {
    var result = rect
    result.origin.x = clampedOrigin(rect.minX, length: rect.width, in: bounds.minX...bounds.maxX)
    if rect.height > bounds.height {
      result.origin.y = bounds.maxY - rect.height
    } else {
      result.origin.y = min(max(rect.minY, bounds.minY), bounds.maxY - rect.height)
    }
    return result
  }

  /// An origin on one axis that keeps a span of `length` inside `range`, or at its start when
  /// the span is longer than the range.
  private static func clampedOrigin(
    _ origin: CGFloat, length: CGFloat, in range: ClosedRange<CGFloat>
  ) -> CGFloat {
    guard length <= range.upperBound - range.lowerBound else { return range.lowerBound }
    return min(max(origin, range.lowerBound), range.upperBound - length)
  }
}
