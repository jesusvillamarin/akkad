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
/// settings; a `Session` and its captures are never reused. API keys are read from the
/// Keychain only while building a session and are never kept here.
@MainActor @Observable
final class AppModel {
  /// How `start` treats the transcript already on screen.
  enum StartMode {
    /// A new conversation: empty panel.
    case fresh
    /// Resume or restart from the panel: the transcript stays.
    case keepTranscript
  }

  /// Which translator a session uses. Shown in the panel's status bar, so a slower cloud
  /// fallback is never silent.
  enum TranslationBackend {
    /// Apple's on-device models, for both directions of the pair.
    case onDevice
    /// Claude, because the pair isn't installed for on-device translation.
    case claude

    /// One quiet word for the status bar.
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
    didSet { if settings != oldValue { saveSettings() } }
  }
  /// What the panel shows. A new one per conversation.
  private(set) var state = SessionState()
  /// The settings the panel's transcript belongs to (the running or last session), so the
  /// status bar doesn't follow picker changes made in the menu meanwhile.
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
  /// Why the last Start did nothing, shown in the setup view and the panel.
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
  /// True from press to release of the say-it hotkey or the panel's mic button.
  private(set) var isDictating = false
  /// True while the panel's say-it text field is open (and has keyboard focus).
  private(set) var isTypingSayIt = false
  /// The one-time "mute the call while you dictate" tip.
  private(set) var showsMuteTip = false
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
  /// The `Session.stop()` in flight, which every later release and start waits for.
  @ObservationIgnored private var releaseTask: Task<Void, Never>?
  /// Bumped by every `start` and `stop`; a `start` that finds it changed after an `await`
  /// was superseded (Stop or ✕ during start) and gives up.
  @ObservationIgnored private var startGeneration = 0
  @ObservationIgnored private let keychain: SecretStore
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private var panelController: PanelController?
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

  /// A session is listening (or starting): what the menu icon, the menu and the panel's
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

  /// The settings to label the panel with.
  var displayedSettings: AppSettings { sessionSettings ?? settings }

  /// Builds the providers from the settings and starts a session, replacing one that stopped
  /// itself with an error. Does nothing while a session runs, starts or stops.
  func start(_ mode: StartMode = .fresh) async {
    guard !isRunning, !isBusy, preflight() else { return }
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
      // direction is in). The status bar says "Claude", so the slower path is visible.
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
    // new one; "keep transcript" copies the lines and term notes across.
    let sessionState = SessionState()
    if mode == .keepTranscript {
      sessionState.lines = state.lines
      sessionState.terms = state.terms
    }
    let newSession = Session(
      pair: pair,
      remote: ProcessTapCapture(target: current.targetApp),
      mic: useMic ? MicCapture() : nil,
      remoteSTT: speech,
      micSTT: useMic ? speech : nil,
      translator: translator,
      assistant: client.map { Assistant(client: $0, pair: pair) },
      latency: latency,
      state: sessionState)

    state = sessionState
    sessionSettings = current
    sessionTranslation = backend
    session = newSession
    hasSession = true
    stoppedError = nil
    latencyLog = latency
    watchMicAvailability(of: newSession, state: sessionState)
    watchForFailure(of: newSession, state: sessionState)
    showPanel()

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

  /// The footer line under the say-it card: how to dictate, or why only typing works.
  var sayItHint: String {
    let theirs = displayedSettings.languagePair.theirs.setupName
    let hotkey = registeredHotkey ?? Self.sayItHotkeys[0]
    if state.status != .starting, !state.isMicAvailable {
      return "Microphone off · type to say it in \(theirs)"
    }
    if isHotkeyUnavailable {
      return "No shortcut available · hold the mic to say it in \(theirs)"
    }
    guard registeredHotkey != nil else { return "Hold the mic to say it in \(theirs)" }
    return "Hold \(hotkey.displayName) to say it in \(theirs)"
  }

  /// Mic button down: dictation in the user's language starts.
  func pressSayIt() {
    beginDictation(hotkey: nil)
  }

  /// Hotkey or mic button up (or the watchdog): what was said is translated onto the card.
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

  /// Opens the say-it text field: the panel takes keyboard focus (Akkad stays inactive). If
  /// the panel can't become key, the field closes again.
  func beginTypingSayIt() {
    guard isRunning, !isTypingSayIt, let panelController else { return }
    isTypingSayIt = true
    panelController.beginTyping()
  }

  /// Closes the text field (submit, Escape, ✕) and gives focus back to the call app.
  func endTypingSayIt() {
    guard isTypingSayIt else { return }
    isTypingSayIt = false
    panelController?.endTyping()
  }

  /// The user clicked another window while typing: the field closes, focus stays there.
  func sayItFieldLostFocus() {
    endTypingSayIt()
  }

  func dismissMuteTip() {
    showsMuteTip = false
  }

  /// Hotkey (`hotkey`) or mic button (`nil`) down.
  private func beginDictation(hotkey: KeyCombo?) {
    guard let session, isRunning, !isDictating, state.isMicAvailable else { return }
    isDictating = true
    showMuteTipOnce()
    sayItBegin = Task { await session.beginSayIt() }
    startDictationWatchdog(hotkey: hotkey)
  }

  /// Releases the dictation if the hotkey's modifiers are no longer held (its key-up was lost,
  /// or ⌥ came up before Space), or after `DictationWatchdog.maxDuration` in any case.
  private func startDictationWatchdog(hotkey: KeyCombo?) {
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
        if let hotkey, !hotkey.isHeld(by: held) { self.hotkey?.cancelPress() }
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
  /// shortcut uses. If none registers, the panel says so and the mic button still works.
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

  // MARK: Windows

  /// Shows the floating panel without activating Akkad (Meet keeps focus).
  func showPanel() {
    if panelController == nil { panelController = PanelController(model: self) }
    panelController?.show()
  }

  /// The panel's close button: stops listening and hides the panel.
  func closePanel() {
    panelController?.hide()
    supersedeStart()  // now, so a start in progress can't show the panel again
    Task { await stop() }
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
    if key == .anthropic { Task { await loadClaudeModels(force: true) } }
    return true
  }

  func removeKey(_ key: SecretKey) {
    try? keychain.set(nil, for: key)
    refreshStoredKeys()
    if key == .anthropic {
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
