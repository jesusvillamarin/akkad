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
  /// A capsule of fixed height with the latest lines, subtitle style.
  case live
  /// The full history of the session, scrollable.
  case expanded
  /// The say-it text field under the latest lines.
  case typing
}

/// Every measurement of the island in one place: the view lays itself out with them and the
/// window sizes itself from them, so the two can't drift apart. Heights are fixed by
/// construction (line limits), never measured, so the window can resize before the island's
/// spring finishes.
enum IslandMetrics {
  static let width: CGFloat = 560
  /// The collapsed island: the orb with a little glass around it.
  static let collapsedSide: CGFloat = 44
  static let orbDiameter: CGFloat = 32
  /// Space between the island's edge and its content.
  static let padding: CGFloat = 16
  static let columnGap: CGFloat = 14
  static let rowGap: CGFloat = 8
  /// The transcript's window in Live: room for 4 text rows (two remote sentences, each a
  /// translation over its original) or 3 plus the grey line. Equals the controls column.
  static let transcriptHeight: CGFloat = 116
  static let controlSize: CGFloat = 26
  static let controlGap: CGFloat = 4
  static let chipRowHeight: CGFloat = 28
  static let fieldHeight: CGFloat = 40
  /// The say-it card: a status line, what was said and up to 3 lines at 22 pt.
  static let cardHeight: CGFloat = 128
  static let expandedHeight: CGFloat = 420
  /// Between the island and the suggestion bubbles under it.
  static let bubbleGap: CGFloat = 8
  /// A suggestion bubble: 2 lines of reply and 2 of translation, at most.
  static let bubbleHeight: CGFloat = 88
  static let noticeHeight: CGFloat = 36

  static let spring = Animation.spring(duration: 0.45, bounce: 0.2)

  static func cornerRadius(for layout: IslandLayout) -> CGFloat {
    layout == .collapsed ? collapsedSide / 2 : 32
  }

  /// The island's size, without the suggestion bubbles under it. Term chips and the say-it
  /// card add a row to Live and Typing; Expanded gives them room inside its fixed height.
  static func size(layout: IslandLayout, hasTerms: Bool, hasCard: Bool) -> CGSize {
    switch layout {
    case .collapsed:
      return CGSize(width: collapsedSide, height: collapsedSide)
    case .expanded:
      return CGSize(width: width, height: expandedHeight)
    case .live, .typing:
      var height = padding * 2 + transcriptHeight
      if hasTerms { height += rowGap + chipRowHeight }
      if layout == .typing { height += rowGap + fieldHeight }
      if hasCard { height += rowGap + cardHeight }
      return CGSize(width: width, height: height)
    }
  }

  /// The room the suggestion bubbles (and a notice) need under the island, gap included.
  static func bubbleZoneHeight(count: Int, hasNotice: Bool) -> CGFloat {
    let rows = count + (hasNotice ? 1 : 0)
    guard rows > 0 else { return 0 }
    let bubbles = CGFloat(count) * bubbleHeight
    let notice = hasNotice ? noticeHeight : 0
    return bubbleGap + bubbles + notice + CGFloat(rows - 1) * bubbleGap
  }
}

// MARK: Glass

extension EnvironmentValues {
  /// The point of its window the island is pinned to: top centre in notch mode, the orb's
  /// corner in floating mode. The window grows and shrinks around that point, so the island
  /// never moves when the window resizes. In floating mode the island mirrors its layout to
  /// match: the orb sits in that corner and the island (and its bubbles) grow away from it.
  @Entry var islandAnchor = Alignment.top
}

/// The island's surface: Liquid Glass, or an opaque window-coloured fill under Reduce
/// Transparency.
private struct IslandGlass<S: InsettableShape>: ViewModifier {
  let shape: S
  let isInteractive: Bool
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  func body(content: Content) -> some View {
    if reduceTransparency {
      content
        .background(shape.fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(shape.strokeBorder(.primary.opacity(0.15), lineWidth: 0.5))
    } else if isInteractive {
      content.glassEffect(.regular.interactive(), in: shape)
    } else {
      content.glassEffect(.regular, in: shape)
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
  /// Why the last Start did nothing, for the attention area.
  var setupMessage: String?
  /// "Listening · Chrome · EN → ES · On-device", under the orb in Expanded.
  var statusLine = ""
  /// The user's language, for the say-it field's prompt.
  var myLanguage: String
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

/// A drag of the floating orb, which moves the island's window.
enum IslandDragPhase {
  /// The press moved past the tap threshold.
  case began
  case moved
  case ended
}

/// What the island's buttons and gestures do. Previews and renders use `none`.
struct IslandActions {
  var tap: @MainActor () -> Void = {}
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
  /// Floating mode only: dragging the orb moves the window. Nil makes the orb part of the
  /// island's tap area, as in notch mode.
  var drag: (@MainActor (IslandDragPhase) -> Void)?

  static let none = IslandActions()
}

// MARK: The island

/// The island (design "The island"): a Dynamic-Island-like glass capsule with the
/// conversation (translation big, original small), the orb, the controls, on-demand
/// suggestions and the say-it field. Collapsed it is only the orb; it grows into a capsule
/// when there is speech and into the full history when tapped, all as one glass shape.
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
      setupMessage: model.setupMessage,
      statusLine: Self.statusLine(model: model),
      myLanguage: settings.languagePair.mine.setupName,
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
    var drag: (@MainActor (IslandDragPhase) -> Void)?
    if model.settings.displayMode == .floating {
      drag = { model.islandDragged($0) }
    }
    self.init(
      tap: { model.islandTapped() },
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
      drag: drag)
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

/// The island drawn from plain values. Pinned to the window's `islandAnchor` (top centre by
/// default), so it fills whatever window it is hosted in; the window follows `IslandMetrics`.
///
/// The orb sits in the anchor's corner: top-leading for a top-centre or top-leading anchor,
/// and mirrored for the others (controls on the far side, the extra rows and the bubbles
/// above the island when the orb is at the bottom), so a floating orb stays where it is on
/// screen whichever way the island opens. Text stays leading-aligned.
struct IslandSurface: View {
  let inputs: IslandInputs
  let actions: IslandActions
  @Environment(\.islandAnchor) private var anchor
  @State private var isIslandHovered = false
  @State private var areBubblesHovered = false
  /// Kept when the field closes without submitting (for example a click into Meet).
  @State private var draft = ""
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var layout: IslandLayout { inputs.layout }

  /// The orb is at the island's trailing edge (the island opened to the left of it).
  private var isOrbTrailing: Bool { anchor.horizontal == .trailing }
  /// The orb is at the island's bottom edge (the island opened upward).
  private var isOrbAtBottom: Bool { anchor.vertical == .bottom }
  /// The island's corner the orb sits in.
  private var orbCorner: Alignment {
    Alignment(
      horizontal: isOrbTrailing ? .trailing : .leading, vertical: isOrbAtBottom ? .bottom : .top)
  }

  private var hasBubbles: Bool {
    inputs.shownSuggestions.contains { !inputs.usedSuggestions.contains($0.text) }
      || inputs.shownNotice != nil
  }

  /// One value for everything that changes the island's frame or corners.
  private struct FrameKey: Equatable {
    var layout: IslandLayout
    var size: CGSize
  }

  var body: some View {
    // The bubbles grow away from the orb: under the island, or above it when the orb is at
    // the bottom. The island keeps its place in the stack either way, so it is never rebuilt.
    VStack(spacing: IslandMetrics.bubbleGap) {
      if isOrbAtBottom { bubbles }
      island
      if !isOrbAtBottom { bubbles }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: anchor)
    .onChange(of: isIslandHovered || areBubblesHovered) { _, isHovered in
      actions.setHovered(isHovered)
    }
    // The bubbles can leave under the pointer (✕, the last reply copied), and a hover that
    // never ends would keep the island from collapsing.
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

  // MARK: Island

  private var island: some View {
    let size = inputs.size
    let shape = RoundedRectangle(
      cornerRadius: IslandMetrics.cornerRadius(for: layout), style: .continuous)
    return ZStack(alignment: orbCorner) {
      if layout != .collapsed {
        content.transition(.opacity)
      }
      // One orb for every layout, so it travels instead of being swapped.
      IslandOrb(
        state: inputs.state, status: inputs.status, isDictating: inputs.isDictating,
        diameter: IslandMetrics.orbDiameter
      )
      .modifier(OrbHandle(tap: actions.tap, drag: actions.drag))
      .padding(layout == .collapsed ? orbInset : IslandMetrics.padding)
    }
    .frame(width: size.width, height: size.height, alignment: orbCorner)
    .clipShape(shape)
    .islandGlass(in: shape)
    .contentShape(shape)
    .onHover { isIslandHovered = $0 }
    .onTapGesture { actions.tap() }
    .animation(
      reduceMotion ? .easeOut(duration: 0.15) : IslandMetrics.spring,
      value: FrameKey(layout: layout, size: size)
    )
    .accessibilityElement(children: .contain)
    .accessibilityAction(
      named: layout == .collapsed ? "Open" : layout == .expanded ? "Collapse" : "Expand"
    ) {
      actions.tap()
    }
  }

  private var orbInset: CGFloat {
    (IslandMetrics.collapsedSide - IslandMetrics.orbDiameter) / 2
  }

  /// Everything but the orb. In Expanded it fills the island; otherwise its rows have fixed
  /// heights, so the island's size follows `IslandMetrics`. The orb's row comes first, or last
  /// when the orb is at the bottom, with the other rows on the far side of it.
  private var content: some View {
    VStack(alignment: .leading, spacing: IslandMetrics.rowGap) {
      if isOrbAtBottom { extraRows(nearestLast: true) }
      orbRow
      if !isOrbAtBottom { extraRows(nearestLast: false) }
    }
    .padding(IslandMetrics.padding)
    .frame(
      maxWidth: .infinity, maxHeight: .infinity,
      alignment: isOrbAtBottom ? .bottomLeading : .topLeading
    )
  }

  /// The orb's space, the transcript and the controls, with the controls on the side away
  /// from the orb.
  private var orbRow: some View {
    HStack(alignment: isOrbAtBottom ? .bottom : .top, spacing: IslandMetrics.columnGap) {
      if isOrbTrailing { controls } else { orbSpace }
      main
      if isOrbTrailing { orbSpace } else { controls }
    }
    .frame(height: layout == .expanded ? nil : IslandMetrics.transcriptHeight)
    .frame(maxHeight: layout == .expanded ? .infinity : nil)
  }

  /// The orb itself is drawn over the content, so it can travel between layouts.
  private var orbSpace: some View {
    Color.clear.frame(width: IslandMetrics.orbDiameter, height: IslandMetrics.orbDiameter)
  }

  private var controls: some View {
    IslandControls(inputs: inputs, actions: actions, isHovered: isIslandHovered)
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
      TermChipRow(terms: inputs.terms, calloutBelow: isOrbAtBottom)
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

  /// The middle column: the latest lines, the full history, or what needs the user.
  @ViewBuilder
  private var main: some View {
    let attention = IslandAttention(inputs: inputs)
    switch layout {
    case .expanded:
      // The status line sits beside the orb: first, or last when the orb is at the bottom.
      VStack(alignment: .leading, spacing: 8) {
        if !isOrbAtBottom { statusLine }
        if let attention {
          IslandAttentionView(attention: attention, isBusy: inputs.isBusy, actions: actions)
        } else {
          ExpandedTranscript(state: inputs.state, placeholder: placeholder)
        }
        if isOrbAtBottom { statusLine }
      }
    default:
      if let attention {
        IslandAttentionView(attention: attention, isBusy: inputs.isBusy, actions: actions)
      } else {
        LiveTranscript(state: inputs.state, placeholder: placeholder)
      }
    }
  }

  private var statusLine: some View {
    Text(inputs.statusLine)
      .font(.system(size: 12))
      .foregroundStyle(.tertiary)
      .lineLimit(1)
      .frame(height: IslandMetrics.orbDiameter, alignment: .leading)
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

// MARK: Orb

/// Floating mode: the orb is the island's handle. A press that moves less than `threshold`
/// is a tap (the island's own tap); past it, the press drags the window and no tap follows.
/// In notch mode (`drag` nil) the gesture is off and the island's tap covers the orb.
private struct OrbHandle: ViewModifier {
  static let threshold: CGFloat = 4

  let tap: @MainActor () -> Void
  let drag: (@MainActor (IslandDragPhase) -> Void)?
  @State private var isDragging = false

  func body(content: Content) -> some View {
    content
      .contentShape(Circle())
      .gesture(
        DragGesture(minimumDistance: 0)
          .onChanged { value in
            guard let drag else { return }
            if !isDragging {
              // Measured in the window, which hasn't moved yet; once dragging, the window
              // follows the pointer in screen coordinates instead.
              let distance = hypot(value.translation.width, value.translation.height)
              guard distance >= Self.threshold else { return }
              isDragging = true
              drag(.began)
            }
            drag(.moved)
          }
          .onEnded { _ in
            if isDragging {
              isDragging = false
              drag?(.ended)
            } else {
              tap()
            }
          },
        including: drag == nil ? .subviews : .all)
  }
}

/// The orb, with the session's levels read here and nowhere else, so the ~20 level updates a
/// second redraw only this leaf and not the whole island.
private struct IslandOrb: View {
  let state: SessionState
  let status: SessionStatus
  let isDictating: Bool
  let diameter: CGFloat

  var body: some View {
    let phase = OrbPhase.resolve(
      status: status, isDictating: isDictating, isSayItWorking: state.sayIt?.isWorking == true,
      isSuggesting: state.isSuggesting, remoteLevel: state.remoteLevel,
      micLevel: state.micLevel)
    // The orb listens to the lane that is speaking.
    let level = phase == .listeningMe ? state.micLevel : state.remoteLevel
    OrbView(phase: phase, level: level, diameter: diameter)
  }
}

// MARK: Controls

/// Suggest, Say it, pause/play and Settings, down the island's trailing edge. Dimmed until
/// the pointer is over the island.
private struct IslandControls: View {
  let inputs: IslandInputs
  let actions: IslandActions
  let isHovered: Bool

  var body: some View {
    VStack(spacing: IslandMetrics.controlGap) {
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
    .opacity(isHovered ? 1 : 0.6)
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
        .foregroundStyle(isActive || isHovered ? .primary : .secondary)
        .frame(width: IslandMetrics.controlSize, height: IslandMetrics.controlSize)
        .background(
          Circle().fill(.primary.opacity(isActive ? 0.16 : isHovered ? 0.1 : 0))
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
        "Entonces, ¿tuviste oportunidad de revisar el contrato que te enviamos la semana pasada?"
      ),
      mine("Sí, lo revisé ayer. Tengo un par de preguntas sobre el plazo de entrega."),
      remote(
        "Sure, go ahead. The delivery window is the part most people ask about.",
        "Claro, adelante. El plazo de entrega es lo que más suele preguntar la gente."),
      remote(
        "We can do thirty days, but ninety days gives you net terms.",
        "Podemos hacerlo en treinta días, pero con noventa tendrías condiciones netas."),
      mine("¿Y si lo dividimos en dos entregas?"),
      remote(
        "That could work. Let me check with the warehouse team about a split shipment.",
        isTranslating
          ? nil
          : "Podría funcionar. Déjame consultar con el equipo de almacén un envío dividido."),
    ]
  }

  static let pending =
    "and I think they usually need about two days to confirm anything like that, so"

  static let suggestions = [
    ReplySuggestion(
      text: "Sí, dos entregas nos vendrían mejor.",
      translation: "Yes, two deliveries would suit us better."),
    ReplySuggestion(
      text: "¿Cuánto cuesta el envío dividido?",
      translation: "How much does the split shipment cost?"),
    ReplySuggestion(
      text: "Perfecto, avísame cuando lo confirmes.",
      translation: "Perfect, let me know when you confirm."),
  ]

  static let terms = [
    TermNote(term: "net terms", explanation: "Payment due some days after delivery, not upfront."),
    TermNote(term: "split shipment", explanation: "One order sent in several deliveries."),
  ]

  /// The island's inputs for a fixture, as for a user whose language is Spanish.
  static func inputs(
    _ layout: IslandLayout, _ state: SessionState, status: SessionStatus = .listening
  ) -> IslandInputs {
    IslandInputs(layout: layout, state: state, status: status, myLanguage: "Spanish")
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
  var height: CGFloat = 480

  var body: some View {
    ZStack(alignment: .top) {
      LinearGradient(
        colors: [.indigo.opacity(0.7), .black, .teal.opacity(0.5)], startPoint: .topLeading,
        endPoint: .bottomTrailing)
      IslandSurface(inputs: inputs, actions: .none)
        .padding(.top, 16)
    }
    .frame(width: 640, height: height)
  }
}

#Preview("Collapsed") {
  IslandPreview(
    inputs: IslandPreviewFixtures.inputs(.collapsed, IslandPreviewFixtures.state()), height: 120)
}

#Preview("Live, 4 lines and the grey line") {
  IslandPreview(
    inputs: IslandPreviewFixtures.inputs(.live, IslandPreviewFixtures.state(lineCount: 4)),
    height: 220)
}

#Preview("Expanded") {
  IslandPreview(
    inputs: IslandPreviewFixtures.inputs(.expanded, IslandPreviewFixtures.state()), height: 480)
}

#Preview("Suggestions") {
  var inputs = IslandPreviewFixtures.inputs(.live, IslandPreviewFixtures.state(lineCount: 4))
  inputs.suggestions = IslandPreviewFixtures.suggestions
  inputs.terms = IslandPreviewFixtures.terms
  return IslandPreview(inputs: inputs, height: 560)
}

#Preview("Typing") {
  let state = IslandPreviewFixtures.state(lineCount: 4)
  state.sayIt = SayItCard(
    source: "¿Cuánto tarda el envío?", translation: "How long does the shipping take?",
    isWorking: false)
  var inputs = IslandPreviewFixtures.inputs(.typing, state)
  inputs.showsSayItCard = true
  return IslandPreview(inputs: inputs, height: 480)
}

#Preview("Attention") {
  IslandPreview(
    inputs: IslandPreviewFixtures.inputs(
      .live, IslandPreviewFixtures.state(lineCount: 0, hasPending: false),
      status: .error("The speech service refused the connection.")),
    height: 220)
}
#endif
