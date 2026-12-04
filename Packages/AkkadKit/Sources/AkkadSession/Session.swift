import AkkadAssist
import AkkadAudio
import AkkadCore
import AkkadSpeech
import AkkadTranslation
import Foundation

/// Suggests replies for the other person's latest turn. `Assistant` conforms.
public protocol AssistantProtocol: Sendable {
  /// A stream of cumulative results for this turn. A newer call supersedes the previous one.
  func suggest(transcript: [Segment], latestRemoteTurn: String) async -> AsyncStream<AssistResult>
  /// Why the latest `suggest` failed, or `nil`. Read after its stream finished without results.
  var lastFailure: ClaudeError? { get async }
}

extension Assistant: AssistantProtocol {}

/// Runs one live conversation: the remote lane (call audio → STT → sentences → translation →
/// suggestions at end of turn) and the optional mic lane (the user's lines, and "say it for
/// me"). All decisions and all writes to `state` happen on the main actor, so a turn's token
/// check and the write it guards are atomic; audio work (silence padding, pause detection)
/// runs off the main actor. Nothing is written to disk.
@MainActor
public final class Session {
  public let state: SessionState

  private let pair: LanguagePair
  private let remote: AudioCapture
  private let mic: AudioCapture?
  private let remoteSTT: SpeechToTextProvider
  private let micSTT: SpeechToTextProvider?
  private let translator: Translator
  private let assistant: AssistantProtocol?
  private let latency: LatencyLog?
  private let clock: SessionClock

  /// Upper bound for the say-it STT to deliver its last commit after the user lets go.
  private let sayItDrainTimeout: Duration = .seconds(3)
  private static let keyNotice = "Check your Anthropic key"
  private static let busyNotice = "Assistant busy, try again"

  // MARK: Lifecycle

  private var model = StatusModel() {
    didSet { publishStatus() }
  }
  /// Bumped by every `start` and `stop`, so a `start` interrupted by `stop` gives up.
  private var generation = 0
  /// Lane tasks of the current run, cancelled by `stop`.
  private var laneTasks: [Task<Void, Never>] = []
  /// Reads `remote.status` while the session runs; cancelled by `stop`. Cancelling it finishes
  /// that stream for good (it has one reader), hence one capture per session.
  private var captureStatusTask: Task<Void, Never>?
  /// `start` and `stop` run one at a time, in call order.
  private var isLifecycleBusy = false
  private var lifecycleWaiters: [CheckedContinuation<Void, Never>] = []
  /// Interrupts the slow steps (capture start, permission prompt, STT connect) of the
  /// `start` in progress, so `stop` never waits on them.
  private var startInterrupts: [@Sendable () -> Void] = []
  /// The run that last asked each capture to start, so a late result of an abandoned start
  /// is stopped only if no newer run uses that capture.
  private var remoteStartRun = 0
  private var micStartRun = 0
  /// Counts `stop` calls, so a `start` that waited for the lifecycle sees a stop issued
  /// meanwhile.
  private var stopRequests = 0

  // MARK: Remote lane

  private var segmenter = SentenceSegmenter()
  /// Latest uncommitted partial of the remote lane (full text, as the provider sent it).
  private var remotePartial = ""
  private var lastPartialAt: ContinuousClock.Instant?
  /// Sentences emitted since the last turn end; the assistant gets their text.
  private var turnUnits: [SentenceUnit] = []
  /// Latency-log id of the turn in progress (or of the turn that just ended, until new speech).
  private var turnID = UUID()
  private var turnEnded = false
  private var isSpeechEndMarked = false
  /// Set when a turn ended before the provider committed the utterance in progress. The
  /// commit that follows belongs to that ended turn and must not start a new one. Cleared
  /// when the speaker talks again.
  private var commitBelongsToEndedTurn = false
  /// The pause detector reported the end of the turn and no one has spoken since. A commit
  /// arriving now (a provider that commits late) ends its turn at once.
  private var isQuietAfterTurnEnd = false

  // MARK: Assistant

  private var assistToken = 0
  private var assistTask: Task<Void, Never>?

  // MARK: Mic lane

  private enum MicMode {
    case transcript, sayIt
  }

  private struct MicRun {
    let id: Int
    let mode: MicMode
    let task: Task<Void, Never>
  }

  /// Where the mic audio goes; a fresh one per mic lane, so a stopped lane can't touch the
  /// next one.
  private var micSink = AudioSink()
  private var isMicRunning = false
  private var micRunCount = 0
  private var micRun: MicRun?
  private var micPartials: [Int: String] = [:]
  private var sayItRun: MicRun?
  private var isDictating = false
  private var sayItToken = 0
  /// `sayItToken` of the dictation in progress: dictated text updates the card only while
  /// no newer say-it (a typed one) took it over.
  private var dictationToken = -1
  private var sayItCommitted: [String] = []
  private var sayItPartial = ""

  // MARK: Init

  /// The captures belong to this session only: create fresh `AudioCapture`s for each
  /// `Session`, because the session is the single reader of their `status` stream and
  /// finishes it in `stop`.
  public convenience init(
    pair: LanguagePair,
    remote: AudioCapture,
    mic: AudioCapture?,
    remoteSTT: SpeechToTextProvider,
    micSTT: SpeechToTextProvider?,
    translator: Translator,
    assistant: AssistantProtocol?,
    latency: LatencyLog?,
    state: SessionState
  ) {
    self.init(
      pair: pair, remote: remote, mic: mic, remoteSTT: remoteSTT, micSTT: micSTT,
      translator: translator, assistant: assistant, latency: latency, state: state,
      clock: .live)
  }

  init(
    pair: LanguagePair,
    remote: AudioCapture,
    mic: AudioCapture?,
    remoteSTT: SpeechToTextProvider,
    micSTT: SpeechToTextProvider?,
    translator: Translator,
    assistant: AssistantProtocol?,
    latency: LatencyLog?,
    state: SessionState,
    clock: SessionClock
  ) {
    self.pair = pair
    self.remote = remote
    self.mic = mic
    self.remoteSTT = remoteSTT
    self.micSTT = micSTT
    self.translator = translator
    self.assistant = assistant
    self.latency = latency
    self.state = state
    self.clock = clock
  }

  // MARK: Start and stop

  /// Starts capture and transcription. Throws when the remote capture or its STT can't start
  /// (the status then shows the error). A mic lane that can't start is left off.
  public func start() async throws {
    let stopsBefore = stopRequests
    await acquireLifecycle()
    defer {
      startInterrupts = []
      releaseLifecycle()
    }
    // A stop issued while this start waited for its turn wins: start nothing.
    guard stopRequests == stopsBefore, model.phase == .idle else { return }
    generation &+= 1
    let run = generation
    resetRemoteLane()
    model = StatusModel(phase: .starting)
    observeCaptureStatus()

    let remoteAudio: AsyncStream<AudioChunk>
    let remoteEvents: AsyncStream<SpeechEvent>
    let (sttInput, sttContinuation) = AsyncStream.makeStream(of: AudioChunk.self)
    let remote = remote
    let remoteSTT = remoteSTT
    let language = pair.theirs
    do {
      remoteStartRun = run
      remoteAudio = try await interruptible(
        { try await remote.start() },
        // The late stream itself is just dropped: a deinitialized `AsyncStream` cancels
        // itself (`onTermination`), and the capture is stopped unless a newer run uses it.
        orphan: { [weak self] _ in await self?.stopOrphanedRemote(run: run) })
      guard run == generation else {
        sttContinuation.finish()
        return await abandonStart()
      }
      do {
        remoteEvents = try await interruptible(
          { try await remoteSTT.start(language: language, audio: sttInput) },
          orphan: { Lane.discard($0) })
      } catch {
        await remote.stop()
        throw error
      }
    } catch {
      sttContinuation.finish()
      // Superseded by `stop` (interrupted, or failed after it): undo quietly.
      guard run == generation else { return await abandonStart() }
      model = StatusModel(failure: Self.message(for: error))
      throw error
    }
    guard run == generation else {
      sttContinuation.finish()
      Lane.discard(remoteEvents)
      return await abandonStart()
    }

    let padded = Lane.padded(remoteAudio, clock: clock, padding: .remote)
    let onPause: @Sendable (PauseEvent, ContinuousClock.Instant?) async -> Void = {
      [weak self] event, speechEnd in
      await self?.handlePause(event, speechEnd: speechEnd, run: run)
    }
    laneTasks.append(
      Task.detached {
        await Lane.pumpRemote(padded, into: sttContinuation, onPause: onPause)
      })
    laneTasks.append(
      Task { [weak self] in
        for await event in remoteEvents { self?.handleRemote(event, run: run) }
        self?.remoteEventsEnded(run: run)
      })
    let ticks = clock.ticks(Lane.silenceGap)
    laneTasks.append(
      Task { [weak self] in
        for await _ in ticks { self?.tick(run: run) }
      })
    model.phase = .running

    // Superseded here, the run is already running: the waiting `stop` tears it down.
    await startMicLane(run: run)
  }

  /// Stops both lanes. Text still pending is flushed into the transcript (and translated);
  /// the transcript, suggestions and say-it card stay on screen.
  public func stop() async {
    await stop(failure: nil)
  }

  /// `failure`, when set, stays on screen as the status after stopping.
  private func stop(failure: String?) async {
    // Supersede a `start` in progress at once, and interrupt what it waits on (a capture
    // start, the microphone permission prompt, an STT connect): it unwinds right away and
    // stops its captures, so a capture can't come on after the user answers a prompt.
    generation &+= 1
    stopRequests &+= 1
    let interrupts = startInterrupts
    startInterrupts = []
    for interrupt in interrupts { interrupt() }
    await acquireLifecycle()
    defer { releaseLifecycle() }
    guard model.phase != .idle else { return }
    generation &+= 1
    emitRemote(segmenter.onCommitted(remotePartial), fromCommit: false)
    remotePartial = ""
    updatePending()
    for task in laneTasks { task.cancel() }
    laneTasks = []
    assistTask?.cancel()
    assistTask = nil
    if isDictating {
      sayItToken &+= 1
      state.sayIt = nil
    }
    stopMicLane()
    captureStatusTask?.cancel()
    captureStatusTask = nil
    model = StatusModel(failure: failure)
    await remote.stop()
    await mic?.stop()
  }

  /// A `start` superseded by `stop`: undo what it started. It still holds the lifecycle, so no
  /// newer run is using the captures yet. Slow steps it abandoned may still finish later;
  /// `interruptible` hands their late results to the orphan cleanup.
  private func abandonStart() async {
    model = StatusModel()
    captureStatusTask?.cancel()
    captureStatusTask = nil
    await remote.stop()
    await mic?.stop()
  }

  /// Runs one slow step of `start` in its own task and returns its result, unless `stop`
  /// interrupts the start first: then it throws `CancellationError` at once and the step is
  /// cancelled; a result that still arrives later goes to `orphan` for cleanup.
  private func interruptible<Value: Sendable>(
    _ operation: @escaping @Sendable () async throws -> Value,
    orphan: @escaping @Sendable (Value) async -> Void
  ) async throws -> Value {
    let outcome = OneShot<Value>()
    let work = Task { try await operation() }
    startInterrupts.append {
      outcome.resolve(.failure(CancellationError()))
      work.cancel()
    }
    Task {
      do {
        let value = try await work.value
        if !outcome.resolve(.success(value)) { await orphan(value) }
      } catch {
        outcome.resolve(.failure(error))
      }
    }
    return try await outcome.value()
  }

  private func stopOrphanedRemote(run: Int) async {
    guard remoteStartRun == run else { return }
    await remote.stop()
  }

  private func stopOrphanedMic(run: Int) async {
    guard micStartRun == run else { return }
    await mic?.stop()
  }

  private func acquireLifecycle() async {
    guard isLifecycleBusy else {
      isLifecycleBusy = true
      return
    }
    await withCheckedContinuation { lifecycleWaiters.append($0) }
  }

  private func releaseLifecycle() {
    if lifecycleWaiters.isEmpty {
      isLifecycleBusy = false
    } else {
      lifecycleWaiters.removeFirst().resume()
    }
  }

  private func observeCaptureStatus() {
    guard captureStatusTask == nil else { return }
    let statuses = remote.status
    captureStatusTask = Task { [weak self] in
      for await status in statuses { self?.handleCapture(status) }
    }
  }

  private func handleCapture(_ status: CaptureStatus) {
    guard model.phase != .idle, status != .rebuilding else { return }
    model.capture = status
  }

  /// The remote STT ended on its own (it gave up reconnecting, or failed): stop the session,
  /// keep the error on screen, and let `start` work again.
  private func remoteEventsEnded(run: Int) {
    guard run == generation, model.phase == .running else { return }
    Task {
      // A newer stop or start since then owns the session: leave it alone.
      guard run == generation, model.phase == .running else { return }
      await stop(failure: "Transcription stopped")
    }
  }

  // MARK: Remote lane

  private func resetRemoteLane() {
    segmenter = SentenceSegmenter()
    remotePartial = ""
    lastPartialAt = nil
    turnUnits = []
    turnID = UUID()
    turnEnded = false
    isSpeechEndMarked = false
    commitBelongsToEndedTurn = false
    isQuietAfterTurnEnd = false
    updatePending()
  }

  private func handleRemote(_ event: SpeechEvent, run: Int) {
    guard run == generation, model.phase == .running else { return }
    let now = clock.now()
    switch event {
    case .partial(let text) where text.isEmpty:
      // The provider dropped the uncommitted text: start a fresh utterance.
      _ = segmenter.onCommitted("")
      remotePartial = ""
    case .partial(let text):
      beginTurnIfNeeded()
      remotePartial = text
      lastPartialAt = now
      emitRemote(segmenter.onPartial(text, at: now), fromCommit: false)
    case .committed(let text):
      // A commit clears the pending partial (providers send no `.partial("")` after it).
      remotePartial = ""
      if !text.isEmpty {
        if !commitBelongsToEndedTurn { beginTurnIfNeeded() }
        mark(.committed, turn: turnID, at: now)
      }
      emitRemote(segmenter.onCommitted(text), fromCommit: true)
      if isQuietAfterTurnEnd, !turnUnits.isEmpty { endTurn() }
    case .turnEnded:
      endTurn()
    case .connectionLost:
      // The provider won't commit the uncommitted partial: flush it so it is still
      // translated. A reconnect starts a fresh server session, so the segmenter resets too.
      emitRemote(segmenter.onCommitted(remotePartial), fromCommit: false)
      remotePartial = ""
      model.isRemoteReconnecting = true
    case .reconnected:
      model.isRemoteReconnecting = false
    }
    updatePending()
  }

  private func handlePause(_ event: PauseEvent, speechEnd: ContinuousClock.Instant?, run: Int) {
    guard run == generation, model.phase == .running else { return }
    switch event {
    case .pause:
      if let speechEnd {
        mark(.speechEnded, turn: turnID, at: speechEnd)
        isSpeechEndMarked = true
      }
      emitRemote(segmenter.onPause(), fromCommit: false)
    case .turnEnd:
      endTurn()
      isQuietAfterTurnEnd = true
    case .speechResumed:
      // New speech: whatever the provider commits next is (also) a new turn.
      commitBelongsToEndedTurn = false
      isQuietAfterTurnEnd = false
    }
    updatePending()
  }

  private func tick(run: Int) {
    guard run == generation, model.phase == .running else { return }
    emitRemote(segmenter.onTick(at: clock.now()), fromCommit: false)
    updatePending()
  }

  /// New speech after a turn ended starts the next turn (for the latency log).
  private func beginTurnIfNeeded() {
    guard turnEnded else { return }
    turnEnded = false
    turnID = UUID()
    isSpeechEndMarked = false
    lastPartialAt = nil
  }

  /// Adds each sentence as a remote line and translates it right away. Sentences count toward
  /// the current turn, except those of a commit that completes an already ended turn.
  private func emitRemote(_ units: [SentenceUnit], fromCommit: Bool) {
    // A commit often only adds punctuation to text a pause already flushed ("?"): not a line.
    let units = units.filter { $0.text.contains { $0.isLetter || $0.isNumber } }
    guard !units.isEmpty || fromCommit else { return }
    let countsTowardTurn: Bool
    if fromCommit {
      countsTowardTurn = !commitBelongsToEndedTurn
      commitBelongsToEndedTurn = false
    } else {
      countsTowardTurn = true
      commitBelongsToEndedTurn = false
    }
    for unit in units {
      if countsTowardTurn {
        beginTurnIfNeeded()
        turnUnits.append(unit)
      }
      appendLine(TranscriptLine(id: unit.id, speaker: .remote, original: unit.text))
      translate(unit, turn: turnID)
    }
  }

  private func translate(_ unit: SentenceUnit, turn: UUID) {
    let translator = translator
    let pair = pair
    Task { [weak self] in
      let translation = try? await translator.translate(
        unit.text, pair: pair, direction: .theirsToMine)
      self?.applyTranslation(translation, to: unit.id, turn: turn)
    }
  }

  private func applyTranslation(_ translation: String?, to lineID: UUID, turn: UUID) {
    // A failed translation leaves the line untranslated; a trimmed line is ignored.
    guard let translation,
      let index = state.lines.firstIndex(where: { $0.id == lineID })
    else { return }
    state.lines[index].translation = translation
    mark(.translated, turn: turn, at: clock.now())
  }

  /// End of turn (provider or 1.5 s of silence, whichever comes first): flush what is still
  /// pending and ask for suggestions once, with the text of the whole turn.
  private func endTurn() {
    if !remotePartial.isEmpty {
      emitRemote(segmenter.onPause(), fromCommit: false)
      commitBelongsToEndedTurn = true
    }
    guard !turnUnits.isEmpty else { return }
    let text = turnUnits.map(\.text).joined(separator: " ")
    let turnLineIDs = Set(turnUnits.map(\.id))
    turnUnits = []
    turnEnded = true
    if !isSpeechEndMarked {
      mark(.speechEnded, turn: turnID, at: lastPartialAt ?? clock.now())
      isSpeechEndMarked = true
    }
    let now = clock.now()
    let transcript = state.lines
      .filter { !turnLineIDs.contains($0.id) }
      .map {
        Segment(id: $0.id, speaker: $0.speaker, text: $0.original, isFinal: true, startedAt: now)
      }
    requestSuggestions(transcript: transcript, latestRemoteTurn: text, turn: turnID)
  }

  // MARK: Assistant

  private func requestSuggestions(transcript: [Segment], latestRemoteTurn: String, turn: UUID) {
    // Replies to the previous turn would answer the wrong question.
    if !state.suggestions.isEmpty { state.suggestions = [] }
    if !state.terms.isEmpty { state.terms = [] }
    if state.assistantNotice != nil { state.assistantNotice = nil }
    guard let assistant else { return }

    assistTask?.cancel()
    assistToken &+= 1
    let token = assistToken
    assistTask = Task { [weak self] in
      // A newer turn may have come in before this task ran: send no request for this one.
      guard !Task.isCancelled, self?.assistToken == token else { return }
      let results = await assistant.suggest(
        transcript: transcript, latestRemoteTurn: latestRemoteTurn)
      var hasResult = false
      for await result in results {
        guard let self, self.assistToken == token, !Task.isCancelled else { return }
        if !hasResult {
          hasResult = true
          self.mark(.firstSuggestionToken, turn: turn, at: self.clock.now())
        }
        if self.state.suggestions != result.suggestions {
          self.state.suggestions = result.suggestions
        }
        if self.state.terms != result.terms { self.state.terms = result.terms }
      }
      guard !hasResult, !Task.isCancelled else { return }
      let failure = await assistant.lastFailure
      guard let self, self.assistToken == token, !Task.isCancelled, let failure else { return }
      self.state.assistantNotice = Self.notice(for: failure)
    }
  }

  static func notice(for failure: ClaudeError) -> String? {
    switch failure {
    case .missingAPIKey, .http(status: 401, _, _), .http(status: 403, _, _):
      return keyNotice
    case .refused:
      return nil
    default:
      return busyNotice
    }
  }

  // MARK: Mic lane

  private func startMicLane(run: Int) async {
    guard let mic, micSTT != nil else { return }
    let audio: AsyncStream<AudioChunk>
    do {
      // The first start waits on the microphone permission prompt.
      micStartRun = run
      audio = try await interruptible(
        { try await mic.start() },
        // As for the remote capture: the dropped stream cancels itself on deinit.
        orphan: { [weak self] _ in await self?.stopOrphanedMic(run: run) })
    } catch {
      // Not allowed or failed: the session goes on without the mic lane. Interrupted by
      // `stop`: that stop is waiting and stops the mic.
      return
    }
    guard run == generation else { return }
    isMicRunning = true
    state.isMicAvailable = true
    micSink = AudioSink()
    startMicRun(.transcript)
    let padded = Lane.padded(audio, clock: clock, padding: .mic)
    let sink = micSink
    laneTasks.append(
      Task.detached { [weak self] in
        for await chunk in padded { sink.yield(chunk) }
        sink.replace(with: nil)?.finish()
        await self?.micAudioEnded(run: run)
      })
  }

  private func micAudioEnded(run: Int) {
    guard run == generation else { return }
    isMicRunning = false
    state.isMicAvailable = false
  }

  private func stopMicLane() {
    micRun?.task.cancel()
    sayItRun?.task.cancel()
    micRun = nil
    sayItRun = nil
    micSink.replace(with: nil)?.finish()
    micPartials = [:]
    isDictating = false
    isMicRunning = false
    state.isMicAvailable = false
  }

  /// Starts a new mic STT run and points the mic audio at it. The previous run's audio
  /// finishes, so it delivers its last commit and ends on its own.
  private func startMicRun(_ mode: MicMode) {
    guard let micSTT, isMicRunning else { return }
    let (input, continuation) = AsyncStream.makeStream(of: AudioChunk.self)
    micSink.replace(with: continuation)?.finish()
    micRunCount += 1
    let id = micRunCount
    // While not dictating, the user speaks the other person's language in the call.
    let language = mode == .sayIt ? pair.mine : pair.theirs
    let task = Task { [weak self] in
      do {
        let events = try await micSTT.start(language: language, audio: input)
        for await event in events { self?.handleMic(event, run: id, mode: mode) }
      } catch {
        self?.micRunFailed(id, mode: mode)
      }
      self?.micRunEnded(id, mode: mode)
    }
    micRun = MicRun(id: id, mode: mode, task: task)
    if mode == .sayIt { sayItRun = micRun }
  }

  private func handleMic(_ event: SpeechEvent, run: Int, mode: MicMode) {
    switch mode {
    case .transcript:
      switch event {
      case .partial(let text):
        micPartials[run] = text
      case .committed(let text):
        micPartials[run] = nil
        appendMine(text)
      case .turnEnded:
        break
      case .connectionLost:
        appendMine(micPartials.removeValue(forKey: run) ?? "")
        model.reconnectingMicRun = run
      case .reconnected:
        if model.reconnectingMicRun == run { model.reconnectingMicRun = nil }
      }
    case .sayIt:
      guard run == sayItRun?.id else { return }
      switch event {
      case .partial(let text):
        sayItPartial = text
      case .committed(let text):
        sayItPartial = ""
        if !text.trimmed.isEmpty { sayItCommitted.append(text.trimmed) }
      case .connectionLost:
        if !sayItPartial.trimmed.isEmpty { sayItCommitted.append(sayItPartial.trimmed) }
        sayItPartial = ""
      case .turnEnded, .reconnected:
        break
      }
      let source = sayItText
      if sayItToken == dictationToken, state.sayIt?.isWorking == true,
        state.sayIt?.source != source
      {
        state.sayIt?.source = source
      }
    }
  }

  /// The mic STT could not start: the mic lane is off for the rest of the run, and a
  /// dictation in progress ends without a card.
  private func micRunFailed(_ run: Int, mode: MicMode) {
    guard run == micRun?.id else { return }
    isMicRunning = false
    state.isMicAvailable = false
    micSink.replace(with: nil)?.finish()
    // Turn the microphone (and its indicator) off, unless a newer session run owns it.
    let sessionRun = generation
    Task {
      guard sessionRun == generation, let mic else { return }
      await mic.stop()
    }
    if mode == .sayIt, isDictating {
      isDictating = false
      if sayItToken == dictationToken { state.sayIt = nil }
    }
  }

  private func micRunEnded(_ run: Int, mode: MicMode) {
    if mode == .transcript { appendMine(micPartials.removeValue(forKey: run) ?? "") }
    if model.reconnectingMicRun == run { model.reconnectingMicRun = nil }
  }

  private func appendMine(_ text: String) {
    let text = text.trimmed
    guard !text.isEmpty else { return }
    appendLine(TranscriptLine(speaker: .me, original: text))
  }

  // MARK: Say it for me

  /// Starts dictation: the mic STT restarts in the user's language and its text goes to the
  /// say-it card instead of the transcript.
  public func beginSayIt() async {
    guard model.phase == .running, isMicRunning, !isDictating else { return }
    isDictating = true
    sayItToken &+= 1
    dictationToken = sayItToken
    sayItCommitted = []
    sayItPartial = ""
    state.sayIt = SayItCard(source: "", isWorking: true)
    startMicRun(.sayIt)
  }

  /// Ends dictation: waits for the last commit, translates what was said into the other
  /// person's language and puts the mic lane back on the transcript.
  public func endSayIt() async {
    guard isDictating, let run = sayItRun else { return }
    isDictating = false
    // A typed say-it during the dictation took the card over: then this result is dropped.
    let token = dictationToken
    startMicRun(.transcript)  // Finishes the say-it run's audio.
    await Self.wait(for: run.task, upTo: sayItDrainTimeout)
    run.task.cancel()
    guard token == sayItToken else { return }
    let text = sayItText
    guard !text.isEmpty else {
      state.sayIt = nil
      return
    }
    await translateSayIt(text, token: token)
  }

  /// Translates typed text for the say-it card.
  public func sayItTyped(_ text: String) async {
    let text = text.trimmed
    guard !text.isEmpty else { return }
    sayItToken &+= 1
    await translateSayIt(text, token: sayItToken)
  }

  private var sayItText: String {
    (sayItCommitted + [sayItPartial.trimmed]).filter { !$0.isEmpty }.joined(separator: " ")
  }

  private func translateSayIt(_ text: String, token: Int) async {
    state.sayIt = SayItCard(source: text, isWorking: true)
    let translation = try? await translator.translate(text, pair: pair, direction: .mineToTheirs)
    guard token == sayItToken else { return }
    state.sayIt = SayItCard(source: text, translation: translation, isWorking: false)
  }

  private static func wait(for task: Task<Void, Never>, upTo timeout: Duration) async {
    await withTaskGroup(of: Void.self) { group in
      group.addTask { await task.value }
      group.addTask { try? await Task.sleep(for: timeout) }
      await group.next()
      group.cancelAll()
    }
  }

  // MARK: Helpers

  private func appendLine(_ line: TranscriptLine) {
    state.lines.append(line)
    let excess = state.lines.count - SessionState.maxLines
    if excess > 0 { state.lines.removeFirst(excess) }
  }

  private func updatePending() {
    let pending = segmenter.pendingText
    if state.pendingRemoteText != pending { state.pendingRemoteText = pending }
  }

  private func publishStatus() {
    let status = model.status
    if state.status != status { state.status = status }
  }

  private func mark(_ event: LatencyEvent, turn: UUID, at instant: ContinuousClock.Instant) {
    guard let latency else { return }
    Task { await latency.mark(event, turn: turn, at: instant) }
  }

  private static func message(for error: Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? String(describing: error)
  }
}

extension String {
  fileprivate var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
