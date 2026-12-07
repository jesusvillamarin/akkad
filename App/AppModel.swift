import AkkadAssist
import AkkadAudio
import AkkadCore
import AkkadSession
import AkkadSpeech
import AkkadTranslation
import AppKit
import Foundation
import Observation
import Translation

/// The app's root state: settings, which keys exist, the current session and the windows.
///
/// Every `start` builds a new `Session` with fresh captures and providers from the current
/// settings; a `Session` and its captures are never reused. The one exception is the
/// conversation summarizer, which a start that keeps the transcript carries over (see
/// `summarizer`). API keys are read from the Keychain only while building a session; none is
/// kept here, apart from inside that summarizer's client.
@MainActor @Observable
final class AppModel {
  /// How `start` treats the transcript already on screen.
  enum StartMode {
    /// A new conversation: an empty island.
    case fresh
    /// Resume or restart from the island: the transcript stays.
    case keepTranscript
  }

  /// Which translator a session uses. Shown in the menu and in the expanded island's status
  /// line, so a slower cloud fallback is never silent.
  enum TranslationBackend {
    /// Apple's on-device models, for both directions of the pair.
    case onDevice
    /// Claude, because the pair isn't installed for on-device translation.
    case claude

    /// One quiet word for the menu and the status line.
    var label: String {
      switch self {
      case .onDevice: "On-device"
      case .claude: "Claude"
      }
    }

    var help: String {
      switch self {
      case .onDevice: "Translated on this Mac"
      case .claude: "Translated by Claude: the language pack isn't downloaded for both directions"
      }
    }
  }

  static let defaultSettings = AppSettings(
    languagePair: LanguagePair(
      theirs: Locale.Language(identifier: "en"), mine: Locale.Language(identifier: "es")),
    targetApp: .chrome,
    engine: .cloud)
  static let defaultModel = defaultSettings.llmModel
  /// The push-to-talk combinations for "say it for me", in order of preference; the first
  /// one macOS accepts is used. The default may move off ⌥Space once the founder's probe shows
  /// whether macOS 26 still registers Option-only hot keys.
  static let sayItHotkeys: [KeyCombo] = [.optionSpace, .controlShiftSpace]
  /// The Keychain service the API keys are stored under (`KeychainStore`'s default).
  nonisolated private static let keychainService = "dev.akkad.keys"
  private static let settingsDefaultsKey = "settings"
  private static let muteTipShownKey = "sayItMuteTipShown"

  var settings: AppSettings {
    didSet {
      guard settings != oldValue else { return }
      // Settings apply to the next session.
      saveSettings()
    }
  }
  /// What the island shows. A new one per session.
  private(set) var state = SessionState()
  /// The settings the island's transcript belongs to (the running or last session), so the
  /// status line doesn't follow picker changes made in the menu meanwhile.
  private(set) var sessionSettings: AppSettings?
  /// The translator of the running or last session.
  private(set) var sessionTranslation: TranslationBackend?
  /// True while `start` is building providers (keeps a second click from starting twice).
  private(set) var isStarting = false
  /// True until the released session's `stop()` returns. No new session starts meanwhile, so
  /// two sessions never run at once.
  private(set) var isStopping = false
  /// Why Akkad stopped a session that failed while running. `Session.stop` resets the
  /// session's own status, so the reason is kept here until the next start.
  private(set) var stoppedError: String?
  /// Why the last Start did nothing, shown in the setup view and the island.
  var setupMessage: String?
  /// Shown at the top of Settings, for example when a key is missing.
  var settingsNotice: String?
  /// Which keys are in the Keychain. Never their values.
  private(set) var storedKeys: Set<SecretKey> = []
  /// Keys the Keychain couldn't be asked about (locked or unavailable), which may be stored.
  private(set) var unreadableKeys: Set<SecretKey> = []
  /// The current session's latency log, when the debug toggle was on at start.
  private(set) var latencyLog: LatencyLog?
  /// The say-it hotkey registered for the current session, if any.
  private(set) var registeredHotkey: KeyCombo?
  /// True when no say-it hotkey could be registered while the mic was available.
  private(set) var isHotkeyUnavailable = false
  /// True from press to release of the say-it hotkey.
  private(set) var isDictating = false
  /// True while the island's say-it text field is open (and has keyboard focus).
  private(set) var isTypingSayIt = false
  /// The one-time "mute the call while you dictate" tip.
  private(set) var showsMuteTip = false
  /// Which shape the island is in (design "The island").
  private(set) var islandLayout: IslandLayout = .collapsed
  /// Someone is speaking on the running session (`SpeechGate`): the card is open.
  private(set) var isVoiceActive = false
  /// The card opening out of the orb or closing back into it, while it runs (design "Island
  /// open/close animations"). `islandLayout` changes on the click; this plays the motion.
  private(set) var islandTransition: IslandTransition?
  /// The user is dragging the island.
  private(set) var isDraggingIsland = false
  /// The island's window is on screen (from launch on).
  private(set) var isIslandVisible = false
  /// The user closed the last request's bubbles and chips (✕, or the island collapsed).
  /// Reset by the next request, since a stream can rewrite `state.suggestions` after ✕.
  private(set) var areSuggestionsDismissed = false
  /// Replies already copied: their bubbles fade away.
  private(set) var usedSuggestions: Set<String> = []
  /// Bumped by every request and every ✕, so a fade that was waiting for an older set of
  /// replies can't hide a bubble of the new one.
  @ObservationIgnored private var suggestionsGeneration = 0
  /// The say-it card is on the island. It stays in `state.sayIt` until the next say-it, but
  /// the island shows it only while it is fresh (until ✕ or the island collapses).
  private(set) var showsSayItCard = false
  /// The Claude models the Anthropic key can use, newest first, for the Settings pickers.
  private(set) var claudeModels: [ClaudeModelInfo] = []
  /// Where loading `claudeModels` stands.
  private(set) var claudeModelsStatus: ModelsStatus = .idle

  enum ModelsStatus: Equatable {
    case idle
    case loading
    case loaded
    case failed(String)
  }

  /// True while a `Session` object is held, including one that stopped by itself (error).
  private var hasSession = false
  @ObservationIgnored private var session: Session?
  /// The summary of the conversation on screen, kept across sessions so pause and play or
  /// Restart (`.keepTranscript`) neither lose it nor send the older lines to Anthropic again.
  /// Replaced by a `.fresh` start, or when the languages or the Anthropic key changed.
  @ObservationIgnored private var summarizer: ConversationSummarizer?
  /// The `Session.stop()` in flight, which every later release and start waits for.
  @ObservationIgnored private var releaseTask: Task<Void, Never>?
  /// Bumped by every `start` and `stop`; a `start` that finds it changed after an `await`
  /// was superseded (Stop or ✕ during start) and gives up.
  @ObservationIgnored private var startGeneration = 0
  @ObservationIgnored private let keychain: SecretStore
  @ObservationIgnored private let defaults: UserDefaults
  /// Decides when someone is speaking, from the session's levels (see `watchVoice`).
  @ObservationIgnored private var voiceGate = SpeechGate()
  /// The gate's clock starts here.
  @ObservationIgnored private let voiceEpoch = ContinuousClock.now
  /// Ends the speech when its quiet spell is over, since silence publishes no more levels.
  @ObservationIgnored private var voiceEndTask: Task<Void, Never>?
  /// When `voiceEndTask` will end it, on the gate's clock.
  @ObservationIgnored private var voiceEndsAt: Double?
  /// Collapses the island after a quiet spell (see `armIslandCollapse`).
  @ObservationIgnored private var islandCollapseTask: Task<Void, Never>?
  /// Ends `islandTransition` when its clock does.
  @ObservationIgnored private var islandTransitionEnd: Task<Void, Never>?
  /// Clears the "Nothing to answer yet" notice.
  @ObservationIgnored private var noticeClearTask: Task<Void, Never>?
  /// The pointer is over the island or its bubbles: it stays as it is.
  @ObservationIgnored private var isIslandHovered = false
  @ObservationIgnored private var islandController: IslandController?
  @ObservationIgnored private var settingsWindow: SettingsWindowController?
  /// Registered while a session exists, so the combination is free otherwise.
  @ObservationIgnored private var hotkey: HotkeyMonitor?
  /// The `beginSayIt()` of the dictation in progress; its `endSayIt()` runs after it.
  @ObservationIgnored private var sayItBegin: Task<Void, Never>?
  /// Releases the dictation in progress if its release never arrives.
  @ObservationIgnored private var dictationWatchdog: Task<Void, Never>?

  init(
    keychain: SecretStore = KeychainStore(service: keychainService),
    defaults: UserDefaults = .standard
  ) {
    self.keychain = keychain
    self.defaults = defaults
    settings = Self.loadSettings(from: defaults)
    refreshStoredKeys()
  }

  // MARK: Session

  /// Checks what Start needs before anything slow happens (no language download for a session
  /// that can't start). Opens Settings when the cloud engine has no ElevenLabs key.
  func preflight() -> Bool {
    setupMessage = nil
    let pair = settings.languagePair
    guard pair.theirs.minimalIdentifier != pair.mine.minimalIdentifier else {
      setupMessage = "Pick two different languages."
      return false
    }
    if settings.engine == .cloud {
      refreshStoredKeys()
      if unreadableKeys.contains(.elevenLabs) {
        // A locked Keychain is not a missing key: don't ask for one.
        setupMessage = Self.keychainUnavailableMessage
        return false
      }
    }
    if settings.engine == .cloud, !storedKeys.contains(.elevenLabs) {
      setupMessage = "The cloud engine needs an ElevenLabs key."
      showSettings(
        notice: "Add your ElevenLabs key to use the cloud engine, or switch the engine to "
          + "On-device.")
      return false
    }
    return true
  }

  /// The translation directions of the selected pair whose on-device model macOS can download
  /// but hasn't yet, theirs→mine first. Both directions count: the transcript translates
  /// theirs→mine and the say-it card mine→theirs, and on-device translation is used only when
  /// both are installed. Empty when both are installed, or when either direction is
  /// unsupported (a download wouldn't make the pair usable; `start` then uses Claude or
  /// explains).
  func languagePacksToDownload() async -> [Direction] {
    let pair = settings.languagePair
    var missing: [Direction] = []
    for direction in [Direction.theirsToMine, .mineToTheirs] {
      switch await Self.availability(direction, in: pair) {
      case .installed: break
      case .supported: missing.append(direction)
      case .unsupported: return []
      @unknown default: return []
      }
    }
    return missing
  }

  private nonisolated static func availability(_ direction: Direction, in pair: LanguagePair)
    async -> LanguageAvailability.Status
  {
    await LanguageAvailability().status(
      from: direction.source(in: pair), to: direction.target(in: pair))
  }

  /// A session is listening (or starting): what the menu icon, the menu and the island's
  /// pause button show. False once the session stopped by itself with an error; Start and
  /// Restart then replace it.
  var isRunning: Bool { hasSession && state.status.errorMessage == nil }

  /// Starting or stopping: Start, ▶ and Restart are disabled.
  var isBusy: Bool { isStarting || isStopping }

  /// The status to show: the session's, or why Akkad stopped a failed one.
  var displayedStatus: SessionStatus {
    if !hasSession, let stoppedError { return .error(stoppedError) }
    return state.status
  }

  /// The settings to label the island with.
  var displayedSettings: AppSettings { sessionSettings ?? settings }

  /// Builds the providers from the settings and starts a session, replacing one that stopped
  /// itself with an error. Does nothing while a session runs, starts or stops.
  func start(_ mode: StartMode = .fresh) async {
    guard !isRunning, !isBusy, preflight() else { return }
    // Read now, while the pointer is still where Start was pressed.
    islandController?.followPointer()
    startGeneration &+= 1
    let generation = startGeneration
    isStarting = true
    defer { if generation == startGeneration { isStarting = false } }

    await releaseSession()
    guard generation == startGeneration else { return }

    let current = settings
    let pair = current.languagePair
    let anthropicKey = readKey(.anthropic)

    let speech: SpeechToTextProvider
    switch current.engine {
    case .cloud:
      // `preflight` only checked that the key exists; reading it can still fail, for example
      // when Keychain access is denied.
      guard let key = readKey(.elevenLabs) else {
        setupMessage =
          "Couldn't read your ElevenLabs key from the Keychain. Allow access when macOS asks, "
          + "or paste the key again in Settings."
        return
      }
      speech = ElevenLabsRealtimeProvider(apiKey: key)
    case .onDevice:
      let supported = await AppleSpeechProvider.isSupported(pair.theirs)
      guard generation == startGeneration else { return }
      guard supported else {
        setupMessage =
          "On-device speech doesn't support \(pair.theirs.setupName) on this Mac. "
          + "Use the cloud engine."
        return
      }
      speech = AppleSpeechProvider()
    }

    let trimmedModel = current.llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
    let model = trimmedModel.isEmpty ? Self.defaultModel : trimmedModel
    // The chosen effort, moved to a level the model accepts when its capabilities are known
    // (`nil` for a model without effort). Translation always asks for the lowest level: it
    // only runs when a language pack is missing, and must keep up with the speech.
    let info = claudeModels.first { $0.id == model }
    let effort = info.map { $0.effort(for: current.effort) } ?? current.effort
    let translationEffort = info.map { $0.effort(for: .low) } ?? .low
    let client = anthropicKey.map { ClaudeClient(apiKey: $0, model: model, effort: effort) }
    let translationStatus = await AppleTranslator.status(pair)
    guard generation == startGeneration else { return }
    let translator: Translator
    let backend: TranslationBackend
    if translationStatus == .installed {
      translator = AppleTranslator()
      backend = .onDevice
    } else if let client {
      // The pair isn't installed for both directions (a download was declined, or only one
      // direction is in). The menu and the island say "Claude", so the slower path is visible.
      translator = ClaudeTranslator(client: client.with(effort: translationEffort))
      backend = .claude
    } else {
      setupMessage =
        "Translation between \(pair.theirs.setupName) and \(pair.mine.setupName) isn't "
        + "downloaded. Allow the download when asked, or add an Anthropic key in Settings."
      return
    }

    let useMic = current.micLaneEnabled
    let latency = current.debugLatencyLog ? LatencyLog() : nil
    // Each session writes only its own state object, so a released session can't touch the
    // new one; "keep transcript" copies the lines across (not the last request's results).
    let sessionState = SessionState()
    if mode == .keepTranscript { sessionState.lines = state.lines }
    // The summary of older lines is written by a small model with the same Anthropic key.
    let sessionSummarizer = client.map { client in
      mode == .keepTranscript
        ? ConversationSummarizer.continuing(summarizer, client: client, pair: pair)
        : ConversationSummarizer(client: client, pair: pair)
    }
    let newSession = Session(
      pair: pair,
      remote: ProcessTapCapture(target: current.targetApp),
      mic: useMic ? MicCapture() : nil,
      remoteSTT: speech,
      micSTT: useMic ? speech : nil,
      translator: translator,
      assistant: client.map { Assistant(client: $0, pair: pair) },
      summarizer: sessionSummarizer,
      latency: latency,
      state: sessionState)

    state = sessionState
    summarizer = sessionSummarizer
    resetIslandResults()
    voiceGate.reset()
    applyVoice()
    watchVoice(in: sessionState)
    sessionSettings = current
    sessionTranslation = backend
    session = newSession
    hasSession = true
    stoppedError = nil
    latencyLog = latency
    watchMicAvailability(of: newSession, state: sessionState)
    watchForFailure(of: newSession, state: sessionState)
    showIsland()

    do {
      try await newSession.start()
    } catch {
      // The session is idle and shows the error; release it (keeping the reason).
      if session === newSession {
        stoppedError = sessionState.status.errorMessage
        await releaseSession(only: newSession)
      } else {
        await newSession.stop()
      }
      return
    }
    // Stopped while starting: `stop` already released it; make sure it is down.
    if session !== newSession { await newSession.stop() }
  }

  /// When `session` reports an error, it is released so "not running" means nothing streams
  /// any more (a failed capture can leave STT and the mic lane running). The error stays on
  /// screen through `stoppedError`, and Restart starts a new session.
  ///
  /// Watching stops once a failure is seen or the session is no longer current, and the
  /// observation holds the session and its state weakly, so neither outlives its release.
  private func watchForFailure(of session: Session, state: SessionState) {
    guard self.session === session else { return }
    if let failure = state.status.errorMessage {
      stoppedError = failure
      Task { await releaseSession(only: session) }
      return
    }
    withObservationTracking {
      _ = state.status
    } onChange: { [weak self, weak session, weak state] in
      Task { @MainActor [weak self, weak session, weak state] in
        guard let self, let session, let state else { return }
        self.watchForFailure(of: session, state: state)
      }
    }
  }

  /// Stops the session, or abandons a start in progress. The transcript stays on screen.
  func stop() async {
    supersedeStart()
    await releaseSession()
  }

  /// Stops and starts a new session with the same settings, keeping the transcript. Offered
  /// when the session reports an error.
  func restart() async {
    await stop()
    await start(.keepTranscript)
  }

  /// Makes a `start` in progress give up at its next check.
  private func supersedeStart() {
    startGeneration &+= 1
    isStarting = false
  }

  /// Lets go of the current session (only if it is `expected`, when given) and returns once
  /// its `stop()`, and any earlier one still in flight, has returned.
  private func releaseSession(only expected: Session? = nil) async {
    if let session, expected == nil || session === expected {
      self.session = nil
      hasSession = false
      resetSayIt()
      isStopping = true
      let previous = releaseTask
      releaseTask = Task {
        await previous?.value
        await session.stop()
      }
    }
    guard let task = releaseTask else { return }
    await task.value
    if releaseTask == task {
      releaseTask = nil
      isStopping = false
    }
  }

  // MARK: Say it for me

  /// What the island's Say it button's tooltip says: how to say something for the user (type,
  /// or dictate with the hotkey), or why only typing works.
  var sayItHint: String {
    let theirs = displayedSettings.languagePair.theirs.setupName
    let hotkey = registeredHotkey ?? Self.sayItHotkeys[0]
    if state.status != .starting, !state.isMicAvailable {
      return "Say it in \(theirs): type (the microphone is off)"
    }
    if isHotkeyUnavailable {
      return "Say it in \(theirs): type (no dictation shortcut is available)"
    }
    guard registeredHotkey != nil else { return "Say it in \(theirs): type" }
    return "Say it in \(theirs): type, or hold \(hotkey.displayName) to dictate"
  }

  /// Hotkey up (or the watchdog): what was said is translated onto the card.
  func releaseSayIt() {
    guard isDictating else { return }
    isDictating = false
    dictationWatchdog?.cancel()
    dictationWatchdog = nil
    let begin = sayItBegin
    sayItBegin = nil
    guard let session else { return }
    Task {
      await begin?.value
      await session.endSayIt()
    }
  }

  /// Translates typed text onto the say-it card.
  func sayItTyped(_ text: String) {
    guard let session, isRunning else { return }
    Task { await session.sayItTyped(text) }
  }

  /// Opens the say-it text field: the island grows to Typing and the panel takes keyboard
  /// focus (Akkad stays inactive). If the panel can't become key, the field closes again.
  func beginTypingSayIt() {
    guard isRunning, !isTypingSayIt, let islandController else { return }
    isTypingSayIt = true
    islandCollapseTask?.cancel()
    if islandLayout == .collapsed { moveIsland(opening: true) }
    islandLayout = .typing
    islandController.beginTyping()
  }

  /// Closes the text field (Escape, the Say it button, session end) and gives focus back to
  /// the call app. The island goes back to Live.
  func endTypingSayIt() {
    guard isTypingSayIt else { return }
    isTypingSayIt = false
    if islandLayout == .typing {
      islandLayout = .live
      armIslandCollapse()
    }
    islandController?.endTyping()
  }

  /// The user clicked another window while typing: the field closes, focus stays there.
  func sayItFieldLostFocus() {
    endTypingSayIt()
  }

  func dismissMuteTip() {
    showsMuteTip = false
  }

  /// The say-it hotkey `hotkey` is down. A hidden island comes back to show the card.
  private func beginDictation(hotkey: KeyCombo) {
    guard let session, isRunning, !isDictating, state.isMicAvailable else { return }
    isDictating = true
    if !isIslandVisible { showIsland() }
    showMuteTipOnce()
    sayItBegin = Task { await session.beginSayIt() }
    startDictationWatchdog(hotkey: hotkey)
  }

  /// Releases the dictation if the hotkey's modifiers are no longer held (its key-up was lost,
  /// or ⌥ came up before Space), or after `DictationWatchdog.maxDuration` in any case.
  private func startDictationWatchdog(hotkey: KeyCombo) {
    dictationWatchdog?.cancel()
    let start = ContinuousClock.now
    dictationWatchdog = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: DictationWatchdog.pollInterval)
        guard !Task.isCancelled, let self else { return }
        let held = KeyCombo.Modifiers(NSEvent.modifierFlags)
        guard
          DictationWatchdog.shouldRelease(
            combo: hotkey, held: held, elapsed: ContinuousClock.now - start)
        else { continue }
        // The combination is up for sure: forget the press, so the next one counts. After
        // the cap with the keys still down, the press stays (the real key-up resets it).
        if !hotkey.isHeld(by: held) { self.hotkey?.cancelPress() }
        self.releaseSayIt()
        return
      }
    }
  }

  /// Keeps the hotkey registered only while the session's mic is available, so the
  /// combination isn't swallowed system-wide when there is nothing to dictate with.
  private func watchMicAvailability(of session: Session, state: SessionState) {
    guard self.session === session else { return }
    let isMicAvailable = withObservationTracking {
      state.isMicAvailable
    } onChange: { [weak self, weak session, weak state] in
      Task { @MainActor [weak self, weak session, weak state] in
        guard let self, let session, let state else { return }
        self.watchMicAvailability(of: session, state: state)
      }
    }
    if isMicAvailable {
      if hotkey == nil { registerHotkey() }
    } else {
      releaseSayIt()
      unregisterHotkey()
    }
  }

  /// Registers the first say-it combination macOS accepts, skipping any an enabled system
  /// shortcut uses. If none registers, the island says so (Say it's tooltip) and typing still
  /// works.
  private func registerHotkey() {
    let systemHotKeys = SymbolicHotKey.current()
    for combo in Self.sayItHotkeys where !combo.isTaken(by: systemHotKeys) {
      let monitor = HotkeyMonitor(
        key: combo,
        onPress: { [weak self] in self?.beginDictation(hotkey: combo) },
        onRelease: { [weak self] in self?.releaseSayIt() })
      if monitor.isRegistered {
        hotkey = monitor
        registeredHotkey = combo
        isHotkeyUnavailable = false
        return
      }
    }
    unregisterHotkey()
    isHotkeyUnavailable = true
  }

  private func unregisterHotkey() {
    hotkey = nil
    registeredHotkey = nil
    isHotkeyUnavailable = false
  }

  /// The session is going away: free the hotkey, forget the dictation (its session stops it)
  /// and close the text field.
  private func resetSayIt() {
    unregisterHotkey()
    isDictating = false
    sayItBegin = nil
    dictationWatchdog?.cancel()
    dictationWatchdog = nil
    endTypingSayIt()
  }

  /// The first dictation ever shows the tip to mute the call; it never comes back.
  private func showMuteTipOnce() {
    guard !defaults.bool(forKey: Self.muteTipShownKey) else { return }
    defaults.set(true, forKey: Self.muteTipShownKey)
    showsMuteTip = true
  }

  func quit() async {
    await stop()
    NSApp.terminate(nil)
  }

  // MARK: Island

  /// The orb's phase without the audio levels (they can only turn Listening into Listening
  /// (me) or Working), which is all "needs the user" depends on.
  var needsAttention: Bool {
    OrbPhase.resolve(
      status: displayedStatus, isDictating: false, isSayItWorking: false, isSuggesting: false,
      remoteLevel: 0, micLevel: 0) == .attention
  }

  /// The last request's replies, unless they were closed.
  var visibleSuggestions: [ReplySuggestion] { areSuggestionsDismissed ? [] : state.suggestions }

  /// The last request's term notes, unless they were closed.
  var visibleTerms: [TermNote] { areSuggestionsDismissed ? [] : state.terms }

  /// How many bubbles are on screen.
  private var shownSuggestionCount: Int {
    visibleSuggestions.filter { !usedSuggestions.contains($0.text) }.count
  }

  var isSayItCardShown: Bool { showsSayItCard && state.sayIt != nil }

  /// Only the orb shows: the card is closed and not on its way in or out.
  var isIslandResting: Bool { islandLayout == .collapsed && islandTransition == nil }

  /// Something is happening that the user is part of, so the island stays open: someone
  /// speaking, an error to read, the say-it field or dictation, a request in flight, a drag.
  var isIslandHeld: Bool {
    isVoiceActive || needsAttention || state.isSuggesting || isTypingSayIt || isDictating
      || state.sayIt?.isWorking == true || isDraggingIsland
  }

  /// Suggest can be pressed: a session is listening (or waiting for the call app). It is off
  /// while the session starts (the session would ignore the press), reconnects or needs a
  /// permission.
  var canSuggest: Bool { isRunning && displayedStatus.acceptsSuggestions }

  /// Asks for reply suggestions for the other person's latest turn (the Suggest button). The
  /// previous bubbles and notice are replaced. Does nothing unless `canSuggest`.
  func requestSuggestions() {
    guard canSuggest else { return }
    areSuggestionsDismissed = false
    usedSuggestions = []
    suggestionsGeneration &+= 1
    session?.requestSuggestions()
    if state.assistantNotice == Session.nothingToAnswerNotice { scheduleNoticeClear() }
    islandReveal()
  }

  /// ✕ on the bubbles: they, the term chips and any notice go until the next request.
  func dismissSuggestions() {
    areSuggestionsDismissed = true
    suggestionsGeneration &+= 1
    state.clearNotice()
  }

  /// A reply was copied: its bubble fades away after a moment.
  func useSuggestion(_ text: String) {
    let generation = suggestionsGeneration
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(1.2))
      guard let self, self.suggestionsGeneration == generation else { return }
      self.usedSuggestions.insert(text)
    }
  }

  func dismissSayItCard() {
    showsSayItCard = false
  }

  /// A click on the island: Collapsed opens to Live, Live to Expanded, Expanded back to Live.
  /// While the card opens, a click on it waits for it to finish: a layout spring would race the
  /// opening's own clock.
  func islandTapped() {
    if islandLayout != .collapsed, islandTransition != nil { return }
    switch islandLayout {
    case .collapsed:
      openIsland()
    case .live:
      islandCollapseTask?.cancel()
      islandLayout = .expanded
    case .expanded:
      collapseExpandedIsland()
    case .typing:
      break
    }
  }

  /// A click on the orb: it opens the card from the orb alone, and closes it (Live or Expanded)
  /// back to the orb, so the card can always be put away with one click. Mid-way, it turns the
  /// motion around from where it is.
  func islandOrbTapped() {
    switch islandLayout {
    case .collapsed:
      openIsland()
    case .live, .expanded:
      closeIsland()
    case .typing:
      break
    }
  }

  /// The card opens out of the orb, from the click on. `automatic`: something arrived to show
  /// (speech, text, a card), not a click.
  private func openIsland(automatic: Bool = false) {
    guard islandLayout == .collapsed else { return }
    moveIsland(opening: true, automatic: automatic)
    islandLayout = .live
    armIslandCollapse()
  }

  /// The card closes back into the orb. What was on it stays until it has gone.
  /// `automatic`: the quiet spell ended, not a click.
  private func closeIsland(automatic: Bool = false) {
    guard islandLayout != .collapsed else { return }
    islandCollapseTask?.cancel()
    moveIsland(opening: false, automatic: automatic)
    islandLayout = .collapsed
  }

  /// Whether opens and closes nobody clicked for (speech, new text, the quiet spell) play the
  /// quick variant: the same choreography, from this one place, faster (the founder's choice,
  /// so the card keeps up with the conversation).
  static let automaticIslandMotionIsQuick = true

  /// Every open and close of the card starts here, clicked or automatic: the card's motion
  /// toward open or closed, or the one running turned around from the frame it shows now, so
  /// nothing jumps.
  private func moveIsland(opening: Bool, automatic: Bool = false) {
    let now = Date().timeIntervalSinceReferenceDate
    if var transition = islandTransition, !transition.isFinished(at: now) {
      if transition.endsOpen != opening { transition.reverse(at: now) }
      islandTransition = transition
    } else {
      let style = IslandTransition.Style(
        settings.islandAnimation, animates: settings.islandAnimates,
        reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
      islandTransition = IslandTransition(
        style: style, opening: opening, at: now,
        quick: automatic && Self.automaticIslandMotionIsQuick,
        durationScale: settings.islandAnimationSpeed.durationScale)
    }
    scheduleIslandTransitionEnd()
  }

  /// Ends the transition when its clock says it is over, not on a fixed wait: a turn mid-way
  /// moves the end.
  private func scheduleIslandTransitionEnd() {
    islandTransitionEnd?.cancel()
    guard let transition = islandTransition else { return }
    let wait = transition.endTime - Date().timeIntervalSinceReferenceDate
    islandTransitionEnd = Task { [weak self] in
      if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
      guard !Task.isCancelled, let self else { return }
      self.islandTransitionEnded()
    }
  }

  private func islandTransitionEnded() {
    guard let transition = islandTransition else { return }
    islandTransition = nil
    islandTransitionEnd = nil
    guard !transition.endsOpen else { return }
    // The card has gone into the orb: what was on it goes with it.
    showsSayItCard = false
    areSuggestionsDismissed = true
    state.clearNotice()
    islandController?.islandDidRest()
  }

  /// A click in Expanded. The island never takes keyboard focus outside Typing (the call app
  /// keeps it), so a click is the only way back to Live.
  private func collapseExpandedIsland() {
    guard islandLayout == .expanded else { return }
    islandLayout = .live
    armIslandCollapse()
  }

  func setIslandHovered(_ isHovered: Bool) {
    isIslandHovered = isHovered
    if !isHovered { armIslandCollapse() }
  }

  /// New text reached the transcript: the island opens, and the quiet spell starts over. New
  /// text from the other person also retires "Nothing to answer yet".
  func islandTextArrived(isRemote: Bool) {
    if isRemote { clearNothingToAnswerNotice() }
    islandReveal()
  }

  /// The say-it card changed (dictation started, a translation landed, the session ended).
  /// A hidden island comes back to show the card.
  func islandSayItChanged() {
    showsSayItCard = state.sayIt != nil
    guard showsSayItCard else { return }
    if !isIslandVisible { showIsland() }
    islandReveal()
  }

  /// Something to show arrived (a card, suggestions, an error): open (a closing card turns
  /// back from where it is) and start the timer.
  func islandReveal() {
    openIsland(automatic: true)
    armIslandCollapse()
  }

  /// What keeps the island open changed: if it ended, the quiet spell starts.
  func islandHoldChanged() {
    armIslandCollapse()
  }

  /// How long Live waits with no new text before shrinking to the orb, and how long when
  /// there are replies, term notes or a say-it card to use.
  static let islandQuietInterval = Duration.seconds(8)
  static let islandResultInterval = Duration.seconds(30)
  /// How long "Nothing to answer yet" stays.
  static let noticeLifetime = Duration.seconds(4)

  /// Starts (again) the wait before Live collapses to the orb.
  private func armIslandCollapse() {
    islandCollapseTask?.cancel()
    guard islandLayout == .live else { return }
    let hasResults =
      shownSuggestionCount > 0 || isSayItCardShown || !visibleTerms.isEmpty
    let interval = hasResults ? Self.islandResultInterval : Self.islandQuietInterval
    islandCollapseTask = Task { [weak self] in
      try? await Task.sleep(for: interval)
      guard !Task.isCancelled else { return }
      self?.collapseIslandIfQuiet()
    }
  }

  /// Collapses unless the user is in the middle of something. Hover and holds re-arm the
  /// timer when they end, so this never has to wait by itself.
  private func collapseIslandIfQuiet() {
    guard islandLayout == .live, !isIslandHovered, !isIslandHeld else { return }
    closeIsland(automatic: true)
  }

  private func scheduleNoticeClear() {
    noticeClearTask?.cancel()
    noticeClearTask = Task { [weak self] in
      try? await Task.sleep(for: Self.noticeLifetime)
      guard !Task.isCancelled, let self else { return }
      self.clearNothingToAnswerNotice()
    }
  }

  /// "Nothing to answer yet" is only true until the other person says something; other
  /// notices (a bad key) stay until the next request.
  private func clearNothingToAnswerNotice() {
    if state.assistantNotice == Session.nothingToAnswerNotice { state.clearNotice() }
  }

  /// A new session starts with none of the last one's results (replies, term notes, say-it
  /// card), also when it keeps the transcript: they belonged to a request of the old session.
  /// A fade still waiting for an old reply can't touch the new ones.
  private func resetIslandResults() {
    areSuggestionsDismissed = false
    usedSuggestions = []
    suggestionsGeneration &+= 1
    showsSayItCard = false
  }

  // MARK: Voice

  /// Follows the session's levels to know when someone is speaking, which opens the card at
  /// once, before any text arrives. It reads what the session already published on the main
  /// actor, so nothing on the audio path waits for it. Watching stops when the state is
  /// replaced, and the observation holds it weakly.
  private func watchVoice(in state: SessionState) {
    guard self.state === state else { return }
    let level = withObservationTracking {
      OrbPhase.voiceLevel(
        status: state.status, isDictating: isDictating, remoteLevel: state.remoteLevel,
        micLevel: state.micLevel)
    } onChange: { [weak self, weak state] in
      Task { @MainActor [weak self, weak state] in
        guard let self, let state else { return }
        self.watchVoice(in: state)
      }
    }
    if let level {
      voiceGate.hear(level, at: voiceTime)
    } else {
      voiceGate.reset()
    }
    applyVoice()
  }

  private var voiceTime: Double { (ContinuousClock.now - voiceEpoch) / .seconds(1) }

  /// Takes the gate's verdict to the island, and waits out a quiet spell that has started.
  private func applyVoice() {
    if voiceGate.endsAt != voiceEndsAt {
      voiceEndTask?.cancel()
      voiceEndTask = nil
      voiceEndsAt = voiceGate.endsAt
      if let endsAt = voiceEndsAt {
        let wait = Duration.seconds(max(endsAt - voiceTime, 0))
        voiceEndTask = Task { [weak self] in
          try? await Task.sleep(for: wait)
          guard !Task.isCancelled, let self else { return }
          self.voiceGate.tick(at: max(self.voiceTime, endsAt))
          self.applyVoice()
        }
      }
    }
    guard voiceGate.isSpeaking != isVoiceActive else { return }
    isVoiceActive = voiceGate.isSpeaking
    // Speech opens a hidden-away card; its end starts the quiet spell that closes it.
    if isVoiceActive, isIslandVisible { islandReveal() } else { armIslandCollapse() }
  }

  // MARK: Windows

  /// Shows the island without activating Akkad (Meet keeps focus).
  func showIsland() {
    if islandController == nil {
      islandController = IslandController(model: self, defaults: defaults)
    }
    islandController?.show()
    isIslandVisible = true
    if isVoiceActive { islandReveal() }
  }

  /// The orb or the card is being dragged. The island keeps its shape meanwhile.
  func islandDragged(_ phase: IslandDragPhase) {
    switch phase {
    case .began:
      isDraggingIsland = true
      islandController?.beginDrag()
    case .moved:
      islandController?.continueDrag()
    case .ended:
      islandController?.endDrag()
      isDraggingIsland = false
    }
  }

  /// Opens Settings. A plain open clears any earlier notice.
  func showSettings(notice: String? = nil) {
    settingsNotice = notice
    if settingsWindow == nil { settingsWindow = SettingsWindowController(model: self) }
    settingsWindow?.show()
  }

  // MARK: Keys

  func hasKey(_ key: SecretKey) -> Bool { storedKeys.contains(key) }

  /// True when the Keychain couldn't say whether `key` is stored (locked or unavailable).
  func isKeyUnreadable(_ key: SecretKey) -> Bool { unreadableKeys.contains(key) }

  static let keychainUnavailableMessage =
    "Keychain is locked or unavailable, so Akkad can't read your ElevenLabs key. Unlock the "
    + "Keychain and try again."

  /// Saves a pasted key. Empty input is ignored (use `removeKey` to delete). Returns false
  /// when the Keychain refused it.
  @discardableResult
  func saveKey(_ value: String, for key: SecretKey) -> Bool {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return true }
    do {
      try keychain.set(trimmed, for: key)
    } catch {
      return false
    }
    refreshStoredKeys()
    if key == .elevenLabs { settingsNotice = nil }
    if key == .anthropic {
      summarizer = nil
      Task { await loadClaudeModels(force: true) }
    }
    return true
  }

  func removeKey(_ key: SecretKey) {
    try? keychain.set(nil, for: key)
    refreshStoredKeys()
    if key == .anthropic {
      summarizer = nil
      claudeModels = []
      claudeModelsStatus = .idle
    }
  }

  /// Fetches the models the Anthropic key can use. Keeps an earlier list unless `force`.
  func loadClaudeModels(force: Bool = false) async {
    guard claudeModelsStatus != .loading else { return }
    guard force || claudeModels.isEmpty else { return }
    guard let key = readKey(.anthropic) else {
      claudeModels = []
      claudeModelsStatus = .idle
      return
    }
    claudeModelsStatus = .loading
    do {
      claudeModels = try await ClaudeModels.list(apiKey: key)
      claudeModelsStatus = .loaded
    } catch {
      claudeModelsStatus = .failed(Self.modelsFailure(error))
    }
  }

  private static func modelsFailure(_ error: Error) -> String {
    switch error as? ClaudeError {
    case .http(status: 401, _, _), .http(status: 403, _, _):
      "The Anthropic key was rejected."
    case .network:
      "Couldn't reach Anthropic."
    default:
      "Couldn't load the model list."
    }
  }

  private func readKey(_ key: SecretKey) -> String? {
    guard let value = (try? keychain.get(key)) ?? nil else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  private func refreshStoredKeys() {
    let keys = [SecretKey.elevenLabs, .anthropic]
    let presence = keys.map { ($0, keyPresence($0)) }
    storedKeys = Set(presence.filter { $0.1 == .present }.map(\.0))
    unreadableKeys = Set(presence.filter { $0.1 == .unavailable }.map(\.0))
  }

  /// Whether a key is stored, without reading its value.
  ///
  /// Reading a value (`SecretStore.get`) makes macOS ask for Keychain access again after every
  /// rebuild that isn't signed with a stable team, and this runs at every launch, save and
  /// Start. `KeychainStore.presence(of:)` asks for the item's attributes only, which doesn't
  /// prompt. Only "item not found" counts as missing; a locked Keychain is `.unavailable`.
  /// Another `SecretStore` (tests) falls back to reading the value.
  private func keyPresence(_ key: SecretKey) -> SecretPresence {
    if let store = keychain as? KeychainStore { return store.presence(of: key) }
    do {
      let value = try keychain.get(key)?.trimmingCharacters(in: .whitespacesAndNewlines)
      return (value ?? "").isEmpty ? .missing : .present
    } catch {
      return .unavailable
    }
  }

  // MARK: Settings persistence

  private static func loadSettings(from defaults: UserDefaults) -> AppSettings {
    guard let data = defaults.data(forKey: settingsDefaultsKey),
      let settings = try? JSONDecoder().decode(AppSettings.self, from: data)
    else { return defaultSettings }
    return settings
  }

  private func saveSettings() {
    guard let data = try? JSONEncoder().encode(settings) else { return }
    defaults.set(data, forKey: Self.settingsDefaultsKey)
  }
}
