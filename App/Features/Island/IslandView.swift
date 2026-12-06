import AkkadAssist
import AkkadCore
import AkkadSession
import AppKit
import SwiftUI

// MARK: Layout and measurements

/// The shapes the island takes (design "The island"). `AppModel.islandLayout` holds the
/// current one; the window reads `AppModel.islandSize` / `islandWindowSize` to follow it.
enum IslandLayout: Equatable, Sendable {
  /// Just the orb.
  case collapsed
  /// A card of fixed height under the orb with the latest lines, subtitle style.
  case live
  /// The full history of the session, scrollable.
  case expanded
  /// The say-it text field under the latest lines.
  case typing
}

/// How the island hangs from its orb, decided by the window's controller from where the orb
/// is on screen.
struct IslandPose: Equatable, Sendable {
  /// At the notch: black glass. Anywhere else: regular Liquid Glass.
  var isDocked = true
  /// A low orb opens the card above itself instead of below.
  var growsUpward = false
  /// How far sideways the open card sits from centred on the resting orb, to stay on screen.
  var shift: CGFloat = 0
}

extension EnvironmentValues {
  @Entry var islandPose = IslandPose()
}

/// Every measurement of the island in one place: the view lays itself out with them and the
/// window sizes itself from them, so the two can't drift apart. Heights are fixed by
/// construction (line limits), never measured, so the window can resize before the island's
/// spring finishes.
enum IslandMetrics {
  static let width: CGFloat = 560
  /// The resting island: the orb alone in a square with room for its glow.
  static let restingSide = 2 * IslandPlacement.orbInset
  /// The orb, the same size alone and at the top of the open card.
  static let orbDiameter = IslandPlacement.orbDiameter
  /// The card's first row (its last, when it grew upward): the orb in the middle and two
  /// controls on each side, level with the orb's centre.
  static let headerHeight: CGFloat = 104
  /// Space between the card's edges and its content.
  static let padding: CGFloat = 16
  static let rowGap: CGFloat = 8
  /// The transcript's window in Live: room for 4 text rows (two remote sentences, each a
  /// translation over its original) or 3 plus the grey line.
  static let transcriptHeight: CGFloat = 148
  static let controlSize: CGFloat = 30
  static let controlGap: CGFloat = 6
  static let statusLineHeight: CGFloat = 18
  static let chipRowHeight: CGFloat = 28
  static let fieldHeight: CGFloat = 40
  /// The say-it card: a status line, what was said and up to 3 lines at 22 pt.
  static let cardHeight: CGFloat = 128
  static let expandedHeight: CGFloat = 480
  /// Between the card and the suggestion bubbles beyond it.
  static let bubbleGap: CGFloat = 8
  /// A suggestion bubble: 2 lines of reply and 2 of translation, at most.
  static let bubbleHeight: CGFloat = 88
  static let noticeHeight: CGFloat = 36
  static let cornerRadius: CGFloat = 32
  /// At the notch the card's top corners are tighter, so it reads as coming out of it.
  static let dockedTopRadius: CGFloat = 14

  static let spring = Animation.spring(duration: 0.45, bounce: 0.2)

  /// The island's size, without the suggestion bubbles beyond it. Term chips and the say-it
  /// card add a row to Live and Typing; Expanded gives them room inside its fixed height.
  static func size(layout: IslandLayout, hasTerms: Bool, hasCard: Bool) -> CGSize {
    switch layout {
    case .collapsed:
      return CGSize(width: restingSide, height: restingSide)
    case .expanded:
      return CGSize(width: width, height: expandedHeight)
    case .live, .typing:
      var height = headerHeight + transcriptHeight + padding
      if hasTerms { height += rowGap + chipRowHeight }
      if layout == .typing { height += rowGap + fieldHeight }
      if hasCard { height += rowGap + cardHeight }
      return CGSize(width: width, height: height)
    }
  }

  /// The most room the island can ask for, bubbles included: which way it grows from a moved
  /// orb is chosen for this, so nothing it shows later ends up off the screen.
  static var tallestIsland: CGFloat {
    expandedHeight
      + bubbleZoneHeight(count: AssistRequestBuilder.maxSuggestions, hasNotice: true)
  }

  /// The room the suggestion bubbles (and a notice) need beyond the card, gap included.
  static func bubbleZoneHeight(count: Int, hasNotice: Bool) -> CGFloat {
    let rows = count + (hasNotice ? 1 : 0)
    guard rows > 0 else { return 0 }
    let bubbles = CGFloat(count) * bubbleHeight
    let notice = hasNotice ? noticeHeight : 0
    return bubbleGap + bubbles + notice + CGFloat(rows - 1) * bubbleGap
  }
}

// MARK: Glass

/// The island's surface. At the notch it is black glass: Liquid Glass over a black ground,
/// solid at the top so it blends with the notch's hardware and a little of the call showing
/// through lower down, with the dark appearance and brighter greys for the quieter text.
/// Anywhere else it is regular Liquid Glass. The two crossfade as the island leaves or rejoins
/// the notch. Under Reduce Transparency both are opaque.
private struct IslandGlass<S: InsettableShape>: ViewModifier {
  let shape: S
  let isInteractive: Bool
  @Environment(\.islandPose) private var pose
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorScheme) private var colorScheme

  /// Opaque where it meets the notch.
  private static var blackGround: LinearGradient {
    LinearGradient(
      stops: [
        .init(color: .black, location: 0), .init(color: .black.opacity(0.9), location: 0.35),
        .init(color: .black.opacity(0.82), location: 1),
      ], startPoint: .top, endPoint: .bottom)
  }

  func body(content: Content) -> some View {
    surface(textStyled(content))
      .environment(\.colorScheme, pose.isDocked ? .dark : colorScheme)
      .animation(.easeInOut(duration: 0.3), value: pose.isDocked)
  }

  /// On black, the system's dimmer greys fall too low to read at a glance during a call.
  private func textStyled(_ content: Content) -> some View {
    let isDocked = pose.isDocked
    return content.foregroundStyle(
      isDocked ? AnyShapeStyle(.white) : AnyShapeStyle(.primary),
      isDocked ? AnyShapeStyle(.white.opacity(0.68)) : AnyShapeStyle(.secondary),
      isDocked ? AnyShapeStyle(.white.opacity(0.48)) : AnyShapeStyle(.tertiary))
  }

  @ViewBuilder
  private func surface(_ content: some View) -> some View {
    if reduceTransparency {
      content
        .background(
          shape.fill(pose.isDocked ? Color(white: 0.05) : Color(nsColor: .windowBackgroundColor))
        )
        .overlay(shape.strokeBorder(.primary.opacity(0.15), lineWidth: 0.5))
    } else {
      content
        .glassEffect(isInteractive ? .regular.interactive() : .regular, in: shape)
        .background(shape.fill(Self.blackGround).opacity(pose.isDocked ? 1 : 0))
    }
  }
}

extension View {
  /// Puts the view on the island's glass, cut to `shape`.
  func islandGlass(in shape: some InsettableShape, isInteractive: Bool = false) -> some View {
    modifier(IslandGlass(shape: shape, isInteractive: isInteractive))
  }
}

// MARK: Inputs

/// Everything the island draws, as plain values, so the same view serves the app (fed by
/// `AppModel`) and previews and renders (fed by a `SessionState` stub).
@MainActor
struct IslandInputs {
  var layout: IslandLayout = .live
  /// The session's state. Read in the leaf views that show it, so a level or a partial
  /// redraws only them.
  var state: SessionState
  /// The status to show: the session's, or why Akkad stopped a failed one.
  var status: SessionStatus = .listening
  var isRunning = true
  var isBusy = false
  var isDictating = false
  /// The drops are merged into one bubble, as the card opens out of it or closes into it.
  var isGathering = false
  /// Why the last Start did nothing, for the attention area.
  var setupMessage: String?
  /// "Listening · Chrome · EN → ES · On-device", under the orb in Expanded.
  var statusLine = ""
  /// The user's language, for the say-it field's prompt.
  var myLanguage: String
  /// The user's language, for the names the transcript gives each speaker.
  var userLanguage = Locale.Language(identifier: "en")
  var hasAnthropicKey = true
  var sayItHelp = "Say it for me"
  /// Replies of the last request and the ones already copied (they fade away).
  var suggestions: [ReplySuggestion] = []
  var usedSuggestions: Set<String> = []
  var terms: [TermNote] = []
  var notice: String?
  var showsSayItCard = false
  var showsMuteTip = false

  var size: CGSize {
    IslandMetrics.size(layout: layout, hasTerms: !terms.isEmpty, hasCard: showsSayItCard)
  }

  var shownSuggestions: [ReplySuggestion] { layout == .collapsed ? [] : suggestions }
  var shownNotice: String? { layout == .collapsed ? nil : notice }

  /// Suggest works: a session is listening and there is an Anthropic key.
  var canSuggest: Bool { isRunning && hasAnthropicKey && status.acceptsSuggestions }

  var suggestHelp: String {
    if !isRunning { return "Start listening to get reply suggestions" }
    if !hasAnthropicKey { return "Add your Anthropic key in Settings to get reply suggestions" }
    if !status.acceptsSuggestions { return "Reply suggestions work once Akkad is listening" }
    return "Suggest replies"
  }
}

/// A drag of the orb or the card, which moves the island.
enum IslandDragPhase {
  /// The press moved past the tap threshold.
  case began
  case moved
  case ended
}

/// What the island's buttons and gestures do. Previews and renders use `none`.
struct IslandActions {
  var tap: @MainActor () -> Void = {}
  /// A click on the orb: opens the card, or closes it again.
  var orbTap: @MainActor () -> Void = {}
  var suggest: @MainActor () -> Void = {}
  var toggleSayIt: @MainActor () -> Void = {}
  var togglePlayback: @MainActor () -> Void = {}
  var openSettings: @MainActor () -> Void = {}
  var restart: @MainActor () -> Void = {}
  var submitTyped: @MainActor (String) -> Void = { _ in }
  var endTyping: @MainActor () -> Void = {}
  var dismissSuggestions: @MainActor () -> Void = {}
  var useSuggestion: @MainActor (String) -> Void = { _ in }
  var dismissSayItCard: @MainActor () -> Void = {}
  var dismissMuteTip: @MainActor () -> Void = {}
  var setHovered: @MainActor (Bool) -> Void = { _ in }
  var drag: @MainActor (IslandDragPhase) -> Void = { _ in }

  static let none = IslandActions()
}

// MARK: The island

/// The island (design "The island"): at rest only the orb, floating with its own light. When
/// someone speaks, a card grows out of it with the orb at its top, the conversation under it
/// (who said it and the translation big, the original small), the controls either side of the
/// orb, and on-demand suggestions, term notes and the say-it field. A click opens the whole
/// history; the orb or the card drags the island anywhere, and back to the notch.
///
/// A thin wrapper: it connects `AppModel` to `IslandSurface`, which takes plain values.
struct IslandView: View {
  let model: AppModel

  var body: some View {
    IslandSurface(inputs: IslandInputs(model: model), actions: IslandActions(model: model))
      .modifier(IslandWatchers(model: model))
  }
}

extension IslandInputs {
  @MainActor
  init(model: AppModel) {
    let settings = model.displayedSettings
    let layout = model.islandLayout
    self.init(
      layout: layout,
      state: model.state,
      status: model.displayedStatus,
      isRunning: model.isRunning,
      isBusy: model.isBusy,
      isDictating: model.isDictating,
      isGathering: model.isIslandGathering,
      setupMessage: model.setupMessage,
      statusLine: Self.statusLine(model: model),
      myLanguage: settings.languagePair.mine.setupName,
      userLanguage: settings.languagePair.mine,
      hasAnthropicKey: model.hasKey(.anthropic),
      sayItHelp: model.sayItHint,
      suggestions: model.visibleSuggestions,
      usedSuggestions: model.usedSuggestions,
      terms: model.visibleTerms,
      notice: model.state.assistantNotice,
      showsSayItCard: model.isSayItCardShown,
      showsMuteTip: model.showsMuteTip)
  }

  /// "Listening · Chrome · EN → ES · On-device".
  @MainActor
  private static func statusLine(model: AppModel) -> String {
    let status = model.displayedStatus
    let shown = model.displayedSettings
    let pair = shown.languagePair
    // The first on-device start may download speech models, which takes a while.
    let label =
      status == .starting && shown.engine == .onDevice
      ? "Preparing on-device speech…" : status.label
    var parts = [
      label, shown.targetApp.shortName, "\(pair.theirs.shortCode) → \(pair.mine.shortCode)",
    ]
    if let translation = model.sessionTranslation { parts.append(translation.label) }
    return parts.joined(separator: " · ")
  }
}

extension IslandActions {
  @MainActor
  init(model: AppModel) {
    self.init(
      tap: { model.islandTapped() },
      orbTap: { model.islandOrbTapped() },
      suggest: { model.requestSuggestions() },
      toggleSayIt: {
        if model.islandLayout == .typing {
          model.endTypingSayIt()
        } else {
          model.beginTypingSayIt()
        }
      },
      togglePlayback: {
        Task {
          if model.isRunning {
            await model.stop()
          } else {
            await model.start(.keepTranscript)
          }
        }
      },
      openSettings: { model.showSettings() },
      restart: { Task { await model.restart() } },
      submitTyped: { model.sayItTyped($0) },
      endTyping: { model.endTypingSayIt() },
      dismissSuggestions: { model.dismissSuggestions() },
      useSuggestion: { model.useSuggestion($0) },
      dismissSayItCard: { model.dismissSayItCard() },
      dismissMuteTip: { model.dismissMuteTip() },
      setHovered: { model.setIslandHovered($0) },
      drag: { model.islandDragged($0) })
  }
}

/// Tells the model when something new reaches the screen, so it can open the island and
/// restart the quiet timer. A modifier of its own, so reading the transcript here doesn't
/// make the island's body run on every partial.
private struct IslandWatchers: ViewModifier {
  let model: AppModel

  /// What changes when something new lands in the transcript. Keyed on the last line, not on
  /// the line count: the count stops changing once the oldest lines are dropped.
  private struct TextKey: Equatable {
    var lastID: UUID?
    var isLastRemote: Bool
    var isLastTranslated: Bool
    var pending: String
  }

  private var textKey: TextKey {
    let state = model.state
    let last = state.lines.last
    return TextKey(
      lastID: last?.id, isLastRemote: last?.speaker == .remote,
      isLastTranslated: last?.translation != nil, pending: state.pendingRemoteText)
  }

  func body(content: Content) -> some View {
    content
      .onChange(of: textKey) { old, new in
        // The grey line emptying (its sentence committed) is not new text; neither is the
        // empty transcript of a fresh session.
        let isNewText = new.lastID != old.lastID || new.isLastTranslated != old.isLastTranslated
        guard isNewText || !new.pending.isEmpty, new.lastID != nil || !new.pending.isEmpty
        else { return }
        model.islandTextArrived(isRemote: !new.pending.isEmpty || new.isLastRemote)
      }
      .onChange(of: model.state.sayIt) { model.islandSayItChanged() }
      .onChange(of: model.state.suggestions.count) { old, new in
        if new > old { model.islandReveal() }
      }
      .onChange(of: model.needsAttention) { _, needsAttention in
        if needsAttention { model.islandReveal() }
      }
      .onChange(of: model.isIslandHeld) { model.islandHoldChanged() }
      // The window follows the island's size.
      .onChange(of: model.islandWindowSize) { model.islandWindowSizeChanged() }
  }
}

/// The island drawn from plain values, filling whatever window it is hosted in: the window
/// follows `IslandMetrics` and is pinned to the orb (`IslandPlacement.windowFrame`), so the
/// island hangs from the window's top centre, or from its bottom centre when it grew upward.
/// The orb is drawn there in every layout, and the card grows out of it.
struct IslandSurface: View {
  let inputs: IslandInputs
  let actions: IslandActions
  @Environment(\.islandPose) private var pose
  @State private var isCardHovered = false
  @State private var isOrbHovered = false
  @State private var areBubblesHovered = false
  /// Kept when the field closes without submitting (for example a click into Meet).
  @State private var draft = ""
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var layout: IslandLayout { inputs.layout }
  private var isOpen: Bool { layout != .collapsed }
  private var isUpward: Bool { pose.growsUpward }
  /// The window's edge the island hangs from.
  private var edge: Alignment { isUpward ? .bottom : .top }
  private var edgeInset: Edge.Set { isUpward ? .bottom : .top }

  private var hasBubbles: Bool {
    inputs.shownSuggestions.contains { !inputs.usedSuggestions.contains($0.text) }
      || inputs.shownNotice != nil
  }

  private var isHovered: Bool { isCardHovered || isOrbHovered || areBubblesHovered }

  /// One value for everything that changes the card's frame.
  private struct FrameKey: Equatable {
    var layout: IslandLayout
    var size: CGSize
  }

  var body: some View {
    ZStack(alignment: edge) {
      // The bubbles grow away from the orb: under the card, or above it when it grew upward.
      VStack(spacing: IslandMetrics.bubbleGap) {
        if isUpward { bubbles }
        if isOpen {
          card.transition(growOut)
        }
        if !isUpward { bubbles }
      }
      .offset(x: pose.shift)
      orb
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge)
    .animation(
      reduceMotion ? .easeOut(duration: 0.15) : IslandMetrics.spring,
      value: FrameKey(layout: layout, size: inputs.size)
    )
    .onChange(of: isHovered) { _, isHovered in
      actions.setHovered(isHovered)
    }
    // The card and the bubbles can leave under the pointer, and a hover that never ends would
    // keep the island from collapsing.
    .onChange(of: isOpen) { _, isOpen in
      if !isOpen { isCardHovered = false }
    }
    .onChange(of: hasBubbles) { _, hasBubbles in
      if !hasBubbles { areBubblesHovered = false }
    }
  }

  private var bubbles: some View {
    SuggestionBubbles(
      suggestions: inputs.shownSuggestions, used: inputs.usedSuggestions,
      notice: inputs.shownNotice, onUse: actions.useSuggestion,
      onDismiss: actions.dismissSuggestions
    )
    .onHover { areBubblesHovered = $0 }
  }

  // MARK: Orb

  /// One orb for every layout: it keeps its identity (and its motion) as the card comes and
  /// goes. At rest it is alone; open it sits at the card's top.
  private var orb: some View {
    IslandOrb(
      state: inputs.state, status: inputs.status, isDictating: inputs.isDictating,
      diameter: IslandMetrics.orbDiameter, takesClicks: !isOpen, gathered: inputs.isGathering
    )
    .frame(width: IslandMetrics.restingSide, height: IslandMetrics.restingSide)
    .modifier(
      // At rest its whole light is the handle; in the card, the circle itself.
      IslandHandle(
        area: Circle().inset(by: isOpen ? 10 : 6), actions: actions, tap: actions.orbTap)
    )
    .onHover { isOrbHovered = $0 }
    // `restingSide` is centred on the orb, which sits `orbInset` from the edge.
    .padding(edgeInset, IslandPlacement.orbInset - IslandMetrics.restingSide / 2)
    .offset(x: isOpen ? pose.shift : 0)
    .accessibilityAction(named: accessibilityActionName) { actions.tap() }
  }

  // MARK: Card

  private var cardShape: UnevenRoundedRectangle {
    let radius = IslandMetrics.cornerRadius
    let top = pose.isDocked ? IslandMetrics.dockedTopRadius : radius
    return UnevenRoundedRectangle(
      topLeadingRadius: top, bottomLeadingRadius: radius, bottomTrailingRadius: radius,
      topTrailingRadius: top, style: .continuous)
  }

  private var card: some View {
    let size = inputs.size
    let shape = cardShape
    return
      content
      .modifier(RevealFade())
      .frame(width: size.width, height: size.height, alignment: edge)
      .clipShape(shape)
      .islandGlass(in: shape)
      .modifier(IslandHandle(area: shape, actions: actions, tap: actions.tap))
      .onHover { isCardHovered = $0 }
      .accessibilityElement(children: .contain)
      .accessibilityAction(named: accessibilityActionName) { actions.tap() }
  }

  private var accessibilityActionName: String {
    layout == .collapsed ? "Open" : layout == .expanded ? "Collapse" : "Expand"
  }

  /// The card grows out of the bubble the drops merged into, from the inside out, and shrinks
  /// back into it.
  private var growOut: AnyTransition {
    guard !reduceMotion else { return .opacity }
    let size = inputs.size
    // The orb's centre in the card's own space: centred unless the card slid aside to stay on
    // screen, and `orbInset` from the edge it grows away from.
    let anchor = CGPoint(
      x: size.width / 2 - pose.shift,
      y: isUpward ? size.height - IslandPlacement.orbInset : IslandPlacement.orbInset)
    let topRadius = pose.isDocked ? IslandMetrics.dockedTopRadius : IslandMetrics.cornerRadius
    func reveal(_ progress: CGFloat) -> BubbleReveal {
      BubbleReveal(
        progress: progress, anchor: anchor, topRadius: topRadius,
        bottomRadius: IslandMetrics.cornerRadius)
    }
    return .modifier(active: reveal(0), identity: reveal(1))
  }

  /// Everything in the card but the orb: the orb's row with the controls, then the
  /// conversation and the extra rows. Mirrored when the card grew upward. In Expanded it fills
  /// the card; otherwise its rows have fixed heights, so the card's size follows
  /// `IslandMetrics`.
  private var content: some View {
    VStack(spacing: 0) {
      if isUpward {
        VStack(spacing: IslandMetrics.rowGap) {
          extraRows(nearestLast: true)
          main
          if layout == .expanded { statusLine }
        }
        .padding(.top, IslandMetrics.padding)
        header
      } else {
        header
        VStack(spacing: IslandMetrics.rowGap) {
          if layout == .expanded { statusLine }
          main
          extraRows(nearestLast: false)
        }
        .padding(.bottom, IslandMetrics.padding)
      }
    }
    .padding(.horizontal, IslandMetrics.padding)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge)
  }

  /// The orb's row: its space in the middle (the orb itself is drawn over the card, so it can
  /// stay put while the card comes and goes), Suggest and Say it on the leading side,
  /// pause/play and Settings on the trailing side, all level with the orb's centre.
  private var header: some View {
    IslandControls(inputs: inputs, actions: actions, isHovered: isHovered)
      .frame(height: IslandMetrics.controlSize)
      .padding(edgeInset, IslandPlacement.orbInset - IslandMetrics.controlSize / 2)
      .frame(height: IslandMetrics.headerHeight, alignment: edge)
  }

  /// The term chips, the say-it field and card. In reading order away from the orb's row:
  /// listed last-to-first above it (`nearestLast`), so the chips always touch the transcript
  /// their explanation is drawn over.
  @ViewBuilder
  private func extraRows(nearestLast: Bool) -> some View {
    if nearestLast {
      sayItCard
      sayItField
      termChips
    } else {
      termChips
      sayItField
      sayItCard
    }
  }

  @ViewBuilder
  private var termChips: some View {
    if !inputs.terms.isEmpty {
      TermChipRow(terms: inputs.terms, calloutBelow: isUpward)
    }
  }

  @ViewBuilder
  private var sayItField: some View {
    if layout == .typing {
      SayItField(
        language: inputs.myLanguage, draft: $draft, onSubmit: actions.submitTyped,
        onClose: actions.endTyping)
    }
  }

  @ViewBuilder
  private var sayItCard: some View {
    if inputs.showsSayItCard, let card = inputs.state.sayIt {
      SayItCardView(
        card: card, isListening: inputs.isDictating, showsMuteTip: inputs.showsMuteTip,
        onDismiss: actions.dismissSayItCard, onDismissTip: actions.dismissMuteTip)
    }
  }

  /// The latest lines, the full history, or what needs the user.
  @ViewBuilder
  private var main: some View {
    let attention = IslandAttention(inputs: inputs)
    if let attention {
      IslandAttentionView(attention: attention, isBusy: inputs.isBusy, actions: actions)
        .frame(height: layout == .expanded ? nil : IslandMetrics.transcriptHeight)
        .frame(maxHeight: layout == .expanded ? .infinity : nil)
    } else if layout == .expanded {
      ExpandedTranscript(
        state: inputs.state, language: inputs.userLanguage, placeholder: placeholder
      )
      .frame(maxHeight: .infinity)
    } else {
      LiveTranscript(state: inputs.state, language: inputs.userLanguage, placeholder: placeholder)
    }
  }

  private var statusLine: some View {
    Text(inputs.statusLine)
      .font(.system(size: 12))
      .foregroundStyle(.tertiary)
      .lineLimit(1)
      .frame(height: IslandMetrics.statusLineHeight)
  }

  /// What the empty transcript says: what the session is doing.
  private var placeholder: String {
    switch inputs.status {
    case .idle: "Paused. Press play to listen."
    case .starting: "Starting…"
    case .waitingForCallApp: "Waiting for the call app…"
    default: "What they say appears here, translated."
    }
  }
}

// MARK: Bubble reveal

extension EnvironmentValues {
  /// How far the card has grown out of its bubble: 0 the bubble, 1 the whole card.
  @Entry fileprivate var islandReveal: CGFloat = 1
}

/// The card's shape while it grows out of the bubble (or shrinks back into it): a circle at the
/// orb that grows, edge by edge, into the card's rounded rectangle.
private struct BubbleShape: Shape {
  /// The bubble's width: the gathered drop and a little of its glow.
  static let diameter: CGFloat = 34

  var progress: CGFloat
  /// The orb's centre, in the card's space.
  let anchor: CGPoint
  let topRadius: CGFloat
  let bottomRadius: CGFloat

  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  func path(in rect: CGRect) -> Path {
    let amount = min(max(progress, 0), 1.08)
    let half = Self.diameter / 2
    func mix(_ from: CGFloat, _ to: CGFloat) -> CGFloat { from + (to - from) * amount }
    let minX = mix(anchor.x - half, rect.minX)
    let maxX = mix(anchor.x + half, rect.maxX)
    let minY = mix(anchor.y - half, rect.minY)
    let maxY = mix(anchor.y + half, rect.maxY)
    let box = CGRect(x: minX, y: minY, width: max(maxX - minX, 0), height: max(maxY - minY, 0))
    let limit = min(box.width, box.height) / 2
    let top = min(mix(half, topRadius), limit)
    let bottom = min(mix(half, bottomRadius), limit)
    return UnevenRoundedRectangle(
      topLeadingRadius: top, bottomLeadingRadius: bottom, bottomTrailingRadius: bottom,
      topTrailingRadius: top, style: .continuous
    ).path(in: box)
  }
}

/// The transition: the card, glass and all, seen through the growing bubble.
private struct BubbleReveal: ViewModifier, @preconcurrency Animatable {
  var progress: CGFloat
  let anchor: CGPoint
  let topRadius: CGFloat
  let bottomRadius: CGFloat

  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  func body(content: Content) -> some View {
    content
      .mask(
        BubbleShape(
          progress: progress, anchor: anchor, topRadius: topRadius, bottomRadius: bottomRadius)
      )
      .environment(\.islandReveal, progress)
  }
}

/// What is written on the card shows once the bubble has grown, and goes before it shrinks.
private struct RevealFade: ViewModifier {
  @Environment(\.islandReveal) private var reveal

  func body(content: Content) -> some View {
    let x = min(max((reveal - 0.35) / 0.4, 0), 1)
    content.opacity(x * x * (3 - 2 * x))
  }
}

// MARK: Handle

/// The orb and the card are the island's handles: a press that stays within `threshold` is a
/// click; past it, the press drags the island and no click follows. Buttons and fields on the
/// card keep their own clicks.
private struct IslandHandle<Area: Shape>: ViewModifier {
  private static var threshold: CGFloat { 4 }

  let area: Area
  let actions: IslandActions
  /// What a click (a press that never became a drag) does.
  let tap: @MainActor () -> Void
  @State private var isDragging = false

  func body(content: Content) -> some View {
    content
      .contentShape(area)
      .gesture(
        DragGesture(minimumDistance: 0)
          .onChanged { value in
            if !isDragging {
              // Measured in the window, which hasn't moved yet; once dragging, the window
              // follows the pointer in screen coordinates instead.
              let distance = hypot(value.translation.width, value.translation.height)
              guard distance >= Self.threshold else { return }
              isDragging = true
              actions.drag(.began)
            }
            actions.drag(.moved)
          }
          .onEnded { _ in
            if isDragging {
              isDragging = false
              actions.drag(.ended)
            } else {
              tap()
            }
          })
  }
}

/// The orb, with the session's levels and bands read here and nowhere else, so the ~20 level
/// updates a second redraw only this leaf and not the whole island.
private struct IslandOrb: View {
  let state: SessionState
  let status: SessionStatus
  let isDictating: Bool
  let diameter: CGFloat
  /// At rest the orb has nothing behind it and takes its own clicks; in the card, the card does.
  let takesClicks: Bool
  /// The drops are held merged into one bubble.
  let gathered: Bool

  var body: some View {
    let phase = OrbPhase.resolve(
      status: status, isDictating: isDictating, isSayItWorking: state.sayIt?.isWorking == true,
      isSuggesting: state.isSuggesting, remoteLevel: state.remoteLevel,
      micLevel: state.micLevel)
    OrbView(
      phase: phase, remote: LaneLevels(level: state.remoteLevel, bands: state.remoteBands),
      mic: LaneLevels(level: state.micLevel, bands: state.micBands), diameter: diameter,
      takesClicks: takesClicks, gathered: gathered)
  }
}

// MARK: Controls

/// Suggest and Say it on one side of the orb, pause/play and Settings on the other. Dimmed
/// until the pointer is over the island.
private struct IslandControls: View {
  let inputs: IslandInputs
  let actions: IslandActions
  let isHovered: Bool

  var body: some View {
    HStack(spacing: IslandMetrics.controlGap) {
      IslandIconButton(
        help: inputs.suggestHelp, isDisabled: !inputs.canSuggest,
        isWorking: inputs.state.isSuggesting, action: actions.suggest
      ) {
        if inputs.state.isSuggesting {
          ProgressView().controlSize(.small)
        } else {
          Image(systemName: "sparkles")
        }
      }
      IslandIconButton(
        help: inputs.sayItHelp, isDisabled: !inputs.isRunning,
        isActive: inputs.layout == .typing, action: actions.toggleSayIt
      ) {
        Image(systemName: "translate")
      }
      Spacer(minLength: 0)
      IslandIconButton(
        help: inputs.isRunning ? "Stop listening" : "Start listening",
        isDisabled: !inputs.isRunning && inputs.isBusy, action: actions.togglePlayback
      ) {
        Image(systemName: inputs.isRunning ? "pause.fill" : "play.fill")
      }
      IslandIconButton(help: "Settings", action: actions.openSettings) {
        Image(systemName: "gearshape")
      }
    }
    .opacity(isHovered ? 1 : 0.85)
    .animation(.easeOut(duration: 0.2), value: isHovered)
  }
}

private struct IslandIconButton<Label: View>: View {
  let help: String
  var isDisabled = false
  var isActive = false
  /// A spinner is showing: the button waits, but stays fully lit.
  var isWorking = false
  let action: @MainActor () -> Void
  @ViewBuilder let label: Label
  @State private var isHovered = false

  var body: some View {
    Button(action: action) {
      label
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.primary)
        .frame(width: IslandMetrics.controlSize, height: IslandMetrics.controlSize)
        .background(
          Circle().fill(.primary.opacity(isActive ? 0.24 : isHovered ? 0.2 : 0.12))
        )
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .disabled(isDisabled)
    // Not `.disabled`: that would dim the spinner too.
    .allowsHitTesting(!isWorking)
    .opacity(isDisabled ? 0.4 : 1)
    .onHover { isHovered = $0 }
    .help(help)
    .accessibilityLabel(help)
  }
}

// MARK: Status

/// A small coloured dot for the session status.
struct StatusDot: View {
  let status: SessionStatus

  var body: some View {
    Circle()
      .fill(status.dotColor)
      .frame(width: 8, height: 8)
      .accessibilityHidden(true)
  }
}

/// What the attention area shows instead of the transcript.
enum IslandAttention {
  case permission
  case reconnecting
  case error(String)
  /// Why the last Start did nothing.
  case setup(String)

  init?(inputs: IslandInputs) {
    switch inputs.status {
    case .permissionNeeded: self = .permission
    case .reconnecting: self = .reconnecting
    case .error(let message): self = .error(message)
    default:
      guard !inputs.isRunning, let message = inputs.setupMessage else { return nil }
      self = .setup(message)
    }
  }
}

/// The message and the action (Restart, Open Settings) that replace the transcript when the
/// orb is in attention.
private struct IslandAttentionView: View {
  let attention: IslandAttention
  let isBusy: Bool
  let actions: IslandActions

  var body: some View {
    switch attention {
    case .permission:
      PermissionHelpView(isBusy: isBusy, onRestart: actions.restart, padding: 0)
    case .reconnecting:
      message(
        title: "Reconnecting…", symbol: "arrow.triangle.2.circlepath",
        detail: "The speech connection dropped. Akkad is bringing it back.", buttons: .restart)
    case .error(let detail):
      message(
        title: "Something went wrong", symbol: "exclamationmark.triangle.fill", detail: detail,
        buttons: .restartAndSettings)
    case .setup(let detail):
      message(
        title: "Couldn't start", symbol: "exclamationmark.circle.fill", detail: detail,
        buttons: .settings)
    }
  }

  /// The actions offered under a message.
  private enum Buttons {
    case restart, settings, restartAndSettings
  }

  private func message(title: String, symbol: String, detail: String, buttons: Buttons)
    -> some View
  {
    VStack(alignment: .leading, spacing: 6) {
      Label(title, systemImage: symbol)
        .font(.system(size: 15, weight: .semibold))
        .foregroundStyle(.orange)
      Text(detail)
        .font(.system(size: 14))
        .foregroundStyle(.secondary)
        .lineLimit(3)
        .fixedSize(horizontal: false, vertical: true)
      HStack {
        if buttons != .settings {
          Button("Restart", action: actions.restart).disabled(isBusy)
        }
        if buttons != .restart {
          Button("Open Settings", action: actions.openSettings)
        }
      }
      .controlSize(.small)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

}

// MARK: Previews

#if DEBUG
/// A conversation for previews and renders: Spanish is the user's language, English is
/// theirs, so each of their lines shows the Spanish translation big over the English
/// original.
@MainActor
enum IslandPreviewFixtures {
  private static func remote(_ original: String, _ translation: String?) -> TranscriptLine {
    TranscriptLine(speaker: .remote, original: original, translation: translation)
  }

  private static func mine(_ original: String) -> TranscriptLine {
    TranscriptLine(speaker: .me, original: original)
  }

  /// Six lines, the last one still translating when `isTranslating`.
  static func lines(isTranslating: Bool = false) -> [TranscriptLine] {
    [
      remote(
        "So, did you get a chance to look at the contract we sent over last week?",
        "Entonces, ¿pudiste revisar el contrato que te enviamos la semana pasada?"
      ),
      mine("Yes, I went through it yesterday. I have a question about delivery."),
      remote(
        "Sure, go ahead. The delivery window is the part most people ask about.",
        "Claro, adelante. El plazo de entrega es lo que más preguntan."),
      mine("What if we split it into two shipments?"),
      remote(
        "We can do thirty days, but ninety days gives you net terms.",
        "Podemos en treinta días, pero con noventa tendrías pago a plazos."),
      remote(
        "That could work. Let me check with the warehouse team.",
        isTranslating ? nil : "Podría funcionar. Déjame consultarlo con almacén."),
    ]
  }

  static let pending = "and I think they usually need about two days to confirm"

  static let suggestions = [
    ReplySuggestion(
      text: "Two shipments would work better for us.",
      translation: "Dos envíos nos vendrían mejor."),
    ReplySuggestion(
      text: "How much does the split shipment cost?",
      translation: "¿Cuánto cuesta el envío dividido?"),
  ]

  static let terms = [
    TermNote(term: "net terms", explanation: "Pago unos días después de la entrega."),
    TermNote(term: "split shipment", explanation: "Un pedido enviado en varias entregas."),
  ]

  /// The island's inputs for a fixture, as for a user whose language is Spanish.
  static func inputs(
    _ layout: IslandLayout, _ state: SessionState, status: SessionStatus = .listening
  ) -> IslandInputs {
    var inputs = IslandInputs(layout: layout, state: state, status: status, myLanguage: "Spanish")
    inputs.userLanguage = Locale.Language(identifier: "es")
    inputs.statusLine = "Listening · Chrome · EN → ES · On-device"
    return inputs
  }

  static func state(
    lineCount: Int = 6, hasPending: Bool = true, isTranslating: Bool = false,
    status: SessionStatus = .listening
  ) -> SessionState {
    let state = SessionState()
    state.status = status
    state.isMicAvailable = true
    state.lines = Array(lines(isTranslating: isTranslating).suffix(lineCount))
    state.pendingRemoteText = hasPending ? pending : ""
    state.remoteLevel = 0.5
    return state
  }
}

/// The island over a dark, colourful stand-in for the call behind it.
private struct IslandPreview: View {
  let inputs: IslandInputs
  var pose = IslandPose()
  var height: CGFloat = 520

  var body: some View {
    ZStack(alignment: .top) {
      LinearGradient(
        colors: [.indigo.opacity(0.7), .black, .teal.opacity(0.5)], startPoint: .topLeading,
        endPoint: .bottomTrailing)
      IslandSurface(inputs: inputs, actions: .none)
        .environment(\.islandPose, pose)
    }
    .frame(width: 640, height: height)
  }
}

#Preview("Resting") {
  IslandPreview(
    inputs: IslandPreviewFixtures.inputs(.collapsed, IslandPreviewFixtures.state()), height: 120)
}

#Preview("Speaking at the notch") {
  IslandPreview(
    inputs: IslandPreviewFixtures.inputs(.live, IslandPreviewFixtures.state(lineCount: 4)),
    height: 260)
}

#Preview("Speaking, moved") {
  IslandPreview(
    inputs: IslandPreviewFixtures.inputs(.live, IslandPreviewFixtures.state(lineCount: 4)),
    pose: IslandPose(isDocked: false), height: 260)
}

#Preview("Expanded") {
  IslandPreview(inputs: IslandPreviewFixtures.inputs(.expanded, IslandPreviewFixtures.state()))
}

#Preview("Suggestions") {
  var inputs = IslandPreviewFixtures.inputs(.live, IslandPreviewFixtures.state(lineCount: 4))
  inputs.suggestions = IslandPreviewFixtures.suggestions
  inputs.terms = IslandPreviewFixtures.terms
  return IslandPreview(inputs: inputs, height: 520)
}

#Preview("Typing, grown upward") {
  let state = IslandPreviewFixtures.state(lineCount: 4)
  state.sayIt = SayItCard(
    source: "¿Cuánto tarda el envío?", translation: "How long does the shipping take?",
    isWorking: false)
  var inputs = IslandPreviewFixtures.inputs(.typing, state)
  inputs.showsSayItCard = true
  return IslandPreview(inputs: inputs, pose: IslandPose(isDocked: false, growsUpward: true))
}

#Preview("Attention") {
  IslandPreview(
    inputs: IslandPreviewFixtures.inputs(
      .live, IslandPreviewFixtures.state(lineCount: 0, hasPending: false),
      status: .error("The speech service refused the connection.")),
    height: 260)
}
#endif
