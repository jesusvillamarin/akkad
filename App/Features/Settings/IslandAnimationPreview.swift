import AkkadCore
import AkkadSession
import AppKit
import SwiftUI

/// The chosen open and close animation at the chosen speed, played on a small stage in Settings: the real island
/// (the same surface, transition and shader the app draws), opening, holding, closing and
/// resting in a loop, at the timing of a click. It only runs while someone can see it: off
/// screen, in a hidden or covered window, it shows an empty stage and costs nothing.
struct IslandAnimationPreview: View {
  let animation: IslandAnimation
  let speed: IslandAnimationSpeed

  static let stageSize = CGSize(width: 300, height: 170)
  /// How long the open card stays before closing, and the orb rests before the next open.
  private static let hold = 1.0
  private static let rest = 0.8

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var inputs = Self.restingInputs()
  @State private var isOnScreen = false
  @State private var isWindowVisible = false

  private var isLive: Bool { isOnScreen && isWindowVisible }
  private var style: IslandTransition.Style {
    IslandTransition.Style(animation, reduceMotion: reduceMotion)
  }

  var body: some View {
    ZStack(alignment: .top) {
      LinearGradient(
        colors: [Color(white: 0.30), Color(white: 0.15)], startPoint: .top, endPoint: .bottom)
      if isLive {
        island
      }
    }
    .frame(width: Self.stageSize.width, height: Self.stageSize.height)
    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    .allowsHitTesting(false)
    .accessibilityHidden(true)
    .background(WindowVisibilityReader(isVisible: $isWindowVisible))
    .onAppear { isOnScreen = true }
    .onDisappear { isOnScreen = false }
    // A new style or speed (or the stage coming back on screen) starts the loop again from
    // rest.
    .task(id: LoopKey(style: style, speed: speed, isLive: isLive)) {
      guard isLive else { return }
      await loop(style, durationScale: speed.durationScale)
    }
  }

  /// The island at the notch, scaled down so the open card fills the stage's width.
  private var island: some View {
    let room = IslandPlacement.lightRoom
    let open = IslandMetrics.size(layout: .live, hasTerms: false, hasCard: false)
    let scale = min(
      (Self.stageSize.width - 24) / IslandMetrics.width,
      (Self.stageSize.height - 8) / open.height)
    return IslandSurface(inputs: inputs, actions: .none)
      .padding(.top, room)
      .environment(\.islandPose, IslandPose())
      .frame(width: IslandMetrics.width, height: room + IslandMetrics.tallestIsland, alignment: .top)
      .scaleEffect(scale, anchor: .top)
      .offset(y: -room * scale)
      .frame(width: Self.stageSize.width, height: Self.stageSize.height, alignment: .top)
  }

  /// Open, hold, close, rest, until the task is cancelled. Each move runs as the app's does:
  /// the layout on the click, the motion on its own clock, the transition gone when it ends.
  private func loop(_ style: IslandTransition.Style, durationScale: Double) async {
    inputs.transition = nil
    inputs.layout = .collapsed
    do {
      try await Task.sleep(for: .seconds(Self.rest))
      while true {
        for opening in [true, false] {
          let now = Date().timeIntervalSinceReferenceDate
          let transition = IslandTransition(
            style: style, opening: opening, at: now, durationScale: durationScale)
          inputs.transition = transition
          inputs.layout = opening ? .live : .collapsed
          try await Task.sleep(for: .seconds(transition.playedSeconds))
          inputs.transition = nil
          try await Task.sleep(for: .seconds(opening ? Self.hold : Self.rest))
        }
      }
    } catch {
      inputs.transition = nil
      inputs.layout = .collapsed
    }
  }

  private struct LoopKey: Equatable {
    let style: IslandTransition.Style
    let speed: IslandAnimationSpeed
    let isLive: Bool
  }

  /// A short conversation for the card: their English, translated to Spanish, and a reply.
  private static func restingInputs() -> IslandInputs {
    let state = SessionState()
    state.isMicAvailable = true
    state.lines = [
      TranscriptLine(
        speaker: .remote, original: "Did you get a chance to look at the contract?",
        translation: "¿Pudiste revisar el contrato?"),
      TranscriptLine(speaker: .me, original: "Yes, I have a question about delivery."),
      TranscriptLine(
        speaker: .remote, original: "Sure, the delivery window is what most people ask about.",
        translation: "Claro, el plazo de entrega es lo que más preguntan."),
    ]
    var inputs = IslandInputs(layout: .collapsed, state: state, myLanguage: "Spanish")
    inputs.userLanguage = Locale.Language(identifier: "es")
    return inputs
  }
}

/// Whether the view's window is on screen and not fully covered, from AppKit's occlusion
/// state, so the preview stops when Settings is hidden, minimised or behind other windows.
private struct WindowVisibilityReader: NSViewRepresentable {
  @Binding var isVisible: Bool

  func makeNSView(context: Context) -> Probe {
    let view = Probe()
    view.onChange = { visible in
      if isVisible != visible { isVisible = visible }
    }
    return view
  }

  func updateNSView(_ view: Probe, context: Context) {
    view.onChange = { visible in
      if isVisible != visible { isVisible = visible }
    }
  }

  final class Probe: NSView {
    var onChange: ((Bool) -> Void)?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      // Selector observers go away with the view on their own.
      NotificationCenter.default.removeObserver(
        self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
      if let window {
        NotificationCenter.default.addObserver(
          self, selector: #selector(occlusionChanged),
          name: NSWindow.didChangeOcclusionStateNotification, object: window)
      }
      occlusionChanged()
    }

    @objc private func occlusionChanged() {
      let visible = window?.occlusionState.contains(.visible) ?? false
      // Not during a view update: the binding changes on the next turn of the run loop.
      DispatchQueue.main.async { [weak self] in self?.onChange?(visible) }
    }
  }
}
