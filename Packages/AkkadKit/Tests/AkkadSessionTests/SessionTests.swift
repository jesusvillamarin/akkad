import AkkadAssist
import AkkadAudio
import AkkadCore
import AkkadSpeech
import AkkadTranslation
import Foundation
import Synchronization
import Testing

@testable import AkkadSession

// MARK: - Fakes

private enum FakeError: Error {
  case failed
}

/// A clock that moves only when the test says so. Each `advance` ticks every tick stream once.
private final class ManualClock: Sendable {
  private struct State {
    var now = ContinuousClock.now
    var tickers: [UUID: AsyncStream<Void>.Continuation] = [:]
  }

  private let state = Mutex(State())

  var now: ContinuousClock.Instant { state.withLock { $0.now } }

  var sessionClock: SessionClock {
    SessionClock(now: { self.now }, ticks: { _ in self.makeTicks() })
  }

  func advance(by duration: Duration) {
    let tickers = state.withLock { state in
      state.now += duration
      return Array(state.tickers.values)
    }
    for ticker in tickers { ticker.yield() }
  }

  /// Tick streams still in use.
  var tickerCount: Int { state.withLock { $0.tickers.count } }

  private func makeTicks() -> AsyncStream<Void> {
    let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
    let id = UUID()
    state.withLock { $0.tickers[id] = continuation }
    continuation.onTermination = { _ in self.state.withLock { $0.tickers[id] = nil } }
    return stream
  }
}

private final class FakeCapture: AudioCapture {
  let status: AsyncStream<CaptureStatus>
  let statusContinuation: AsyncStream<CaptureStatus>.Continuation
  private let failsToStart: Bool
  private let chunks = Mutex<AsyncStream<AudioChunk>.Continuation?>(nil)
  /// When closed, `start` waits until `openGate()`.
  private let isGateOpen: Mutex<Bool>
  private let counters = Mutex(
    (starts: 0, stops: 0, isStatusFinished: false, chunksFinished: 0))
  /// Like the microphone permission prompt: the first `start` waits until `stop()` is
  /// called, then throws `CancellationError`.
  private let promptsUntilStop: Bool

  init(failsToStart: Bool = false, gated: Bool = false, promptsUntilStop: Bool = false) {
    self.promptsUntilStop = promptsUntilStop
    let (status, continuation) = AsyncStream.makeStream(of: CaptureStatus.self)
    self.status = status
    self.statusContinuation = continuation
    self.failsToStart = failsToStart
    isGateOpen = Mutex(!gated)
    continuation.onTermination = { [weak self] _ in
      self?.counters.withLock { $0.isStatusFinished = true }
    }
  }

  func start() async throws -> AsyncStream<AudioChunk> {
    let (attempt, stopsAtStart) = counters.withLock { counters in
      counters.starts += 1
      return (counters.starts, counters.stops)
    }
    if promptsUntilStop, attempt == 1 {
      while counters.withLock({ $0.stops }) == stopsAtStart { await napIgnoringCancellation() }
      throw CancellationError()
    }
    while !isGateOpen.withLock({ $0 }) { await napIgnoringCancellation() }
    if failsToStart { throw FakeError.failed }
    let (stream, continuation) = AsyncStream.makeStream(of: AudioChunk.self)
    continuation.onTermination = { [weak self] _ in
      self?.counters.withLock { $0.chunksFinished += 1 }
    }
    chunks.withLock { $0 = continuation }
    return stream
  }

  func stop() async {
    counters.withLock { $0.stops += 1 }
    chunks.withLock {
      $0?.finish()
      $0 = nil
    }
  }

  func openGate() { isGateOpen.withLock { $0 = true } }
  var startCount: Int { counters.withLock { $0.starts } }
  var stopCount: Int { counters.withLock { $0.stops } }
  /// Whether a started capture is running (started and not stopped).
  var isRunning: Bool { chunks.withLock { $0 != nil } }
  var isStatusFinished: Bool { counters.withLock { $0.isStatusFinished } }
  /// How many chunk streams ended (stopped, or their reader went away).
  var chunkStreamsFinished: Int { counters.withLock { $0.chunksFinished } }

  func send(_ chunk: AudioChunk) {
    chunks.withLock { $0 }?.yield(chunk)
  }
}

/// Records every run (language, audio received) and lets the test send events to a run.
private final class FakeSTT: SpeechToTextProvider {
  private struct Run {
    var language: Locale.Language
    var events: AsyncStream<SpeechEvent>.Continuation
    var chunks: [AudioChunk] = []
    var audioEnded = false
    var lastPartial = ""
    var isTerminated = false
  }

  /// When true, a run commits its last partial and finishes once its audio ends (like a real
  /// provider delivering its final commit).
  private let commitsWhenAudioEnds: Bool
  /// Indexes of `start` calls that throw instead of starting a run.
  private let failingStarts: Set<Int>
  private let runs = Mutex<[Run]>([])
  private let starts = Mutex(0)
  /// When closed, `start` (a slow connect) waits until `openGate()`.
  private let isGateOpen: Mutex<Bool>
  private let prepared = Mutex<[Locale.Language]>([])
  /// `prepare` never returns (a slow model download) when true, and throws when false.
  private let preparesForever: Bool?

  init(
    commitsWhenAudioEnds: Bool = false, failingStarts: Set<Int> = [], gated: Bool = false,
    preparesForever: Bool? = nil
  ) {
    self.commitsWhenAudioEnds = commitsWhenAudioEnds
    self.failingStarts = failingStarts
    self.preparesForever = preparesForever
    isGateOpen = Mutex(!gated)
  }

  func prepare(language: Locale.Language) async throws {
    prepared.withLock { $0.append(language) }
    switch preparesForever {
    case true?:
      while true { try await Task.sleep(for: .seconds(60)) }
    case false?:
      throw FakeError.failed
    case nil:
      return
    }
  }

  var preparedLanguages: [Locale.Language] { prepared.withLock { $0 } }

  func openGate() { isGateOpen.withLock { $0 = true } }

  func start(language: Locale.Language, audio: AsyncStream<AudioChunk>) async throws
    -> AsyncStream<SpeechEvent>
  {
    let attempt = starts.withLock { count in
      defer { count += 1 }
      return count
    }
    while !isGateOpen.withLock({ $0 }) { await napIgnoringCancellation() }
    if failingStarts.contains(attempt) { throw FakeError.failed }
    let (events, continuation) = AsyncStream.makeStream(of: SpeechEvent.self)
    let index = runs.withLock { runs in
      runs.append(Run(language: language, events: continuation))
      return runs.count - 1
    }
    continuation.onTermination = { [weak self] _ in
      self?.runs.withLock { $0[index].isTerminated = true }
    }
    let commitsWhenAudioEnds = commitsWhenAudioEnds
    Task {
      for await chunk in audio { self.runs.withLock { $0[index].chunks.append(chunk) } }
      let partial = self.runs.withLock { runs in
        runs[index].audioEnded = true
        return runs[index].lastPartial
      }
      if commitsWhenAudioEnds {
        if !partial.isEmpty { continuation.yield(.committed(partial)) }
        continuation.finish()
      }
    }
    return events
  }

  func send(_ event: SpeechEvent, run: Int? = nil) {
    let continuation = runs.withLock { runs in
      let index = run ?? runs.count - 1
      switch event {
      case .partial(let text): runs[index].lastPartial = text
      case .committed: runs[index].lastPartial = ""
      default: break
      }
      return runs[index].events
    }
    continuation.yield(event)
  }

  /// Ends a run's events, as when a provider gives up.
  func finish(run: Int) { runs.withLock { $0[run].events }.finish() }

  var startCount: Int { starts.withLock { $0 } }
  func isTerminated(run: Int) -> Bool { runs.withLock { $0[run].isTerminated } }
  var runCount: Int { runs.withLock { $0.count } }
  func language(run: Int) -> Locale.Language { runs.withLock { $0[run].language } }
  func chunks(run: Int) -> [AudioChunk] { runs.withLock { $0[run].chunks } }
  func audioEnded(run: Int) -> Bool { runs.withLock { $0[run].audioEnded } }
}

/// "mine:<text>" for `.theirsToMine`, "theirs:<text>" for `.mineToTheirs`. Blocked texts wait
/// for `release`; failing texts throw.
private final class FakeTranslator: Translator {
  private let gates = Mutex<[String: (AsyncStream<Void>, AsyncStream<Void>.Continuation)]>([:])
  private let failing: Set<String>
  private let warmed = Mutex<[LanguagePair]>([])

  /// Records the pair, then never returns (a slow model load must not hold up `start`).
  func warmUp(pair: LanguagePair) async {
    warmed.withLock { $0.append(pair) }
    while !Task.isCancelled { try? await Task.sleep(for: .seconds(60)) }
  }

  var warmedPairs: [LanguagePair] { warmed.withLock { $0 } }

  init(failing: Set<String> = []) {
    self.failing = failing
  }

  func block(_ text: String) {
    let gate = AsyncStream.makeStream(of: Void.self)
    gates.withLock { $0[text] = gate }
  }

  func release(_ text: String) {
    let gate = gates.withLock { $0[text] }
    gate?.1.yield()
    gate?.1.finish()
  }

  func translate(_ text: String, pair: LanguagePair, direction: Direction) async throws -> String {
    if let gate = gates.withLock({ $0[text] }) {
      for await _ in gate.0 { break }
    }
    if failing.contains(text) { throw FakeError.failed }
    return "\(direction == .theirsToMine ? "mine" : "theirs"):\(text)"
  }
}

/// Hands out one controllable stream per call. Unlike the real `Assistant`, it never finishes
/// an older stream by itself, so the session's own turn guard is what is tested.
private final class FakeAssistant: AssistantProtocol {
  private struct Call {
    var context: ConversationContext
    var latestRemoteTurn: String
    var continuation: AsyncStream<AssistResult>.Continuation
  }

  private let calls = Mutex<[Call]>([])
  private let failure = Mutex<ClaudeError?>(nil)
  private let terminated = Mutex<Set<Int>>([])
  private let warmUps = Mutex(0)

  func suggest(context: ConversationContext, latestRemoteTurn: String) async
    -> AsyncStream<AssistResult>
  {
    let (stream, continuation) = AsyncStream.makeStream(
      of: AssistResult.self, bufferingPolicy: .bufferingNewest(1))
    let index = calls.withLock { calls in
      calls.append(
        Call(
          context: context, latestRemoteTurn: latestRemoteTurn, continuation: continuation))
      return calls.count - 1
    }
    continuation.onTermination = { [weak self] _ in
      self?.terminated.withLock { _ = $0.insert(index) }
    }
    return stream
  }

  /// Records the call, then never returns (a slow network must not hold up `start`).
  func warmUp() async {
    warmUps.withLock { $0 += 1 }
    while !Task.isCancelled { try? await Task.sleep(for: .seconds(60)) }
  }

  var warmUpCount: Int { warmUps.withLock { $0 } }
  /// Whether the session stopped reading (cancelled) or the test finished this call's stream.
  func isTerminated(call: Int) -> Bool { terminated.withLock { $0.contains(call) } }

  var lastFailure: ClaudeError? {
    get async { failure.withLock { $0 } }
  }

  func setFailure(_ value: ClaudeError?) { failure.withLock { $0 = value } }
  var callCount: Int { calls.withLock { $0.count } }
  // Out-of-range calls read as empty, so a failed count check doesn't crash the run.
  func turnText(call: Int) -> String { self.call(call)?.latestRemoteTurn ?? "" }
  func transcript(call: Int) -> [String] { self.call(call)?.context.recent.map(\.text) ?? [] }
  func context(call: Int) -> ConversationContext? { self.call(call)?.context }
  func yield(_ result: AssistResult, call: Int) { _ = self.call(call)?.continuation.yield(result) }
  func finish(call: Int) { self.call(call)?.continuation.finish() }

  private func call(_ index: Int) -> Call? {
    calls.withLock { $0.indices.contains(index) ? $0[index] : nil }
  }
}

/// A summarizer the test controls: the summary it reports, the segments it was asked to
/// absorb, and (when `hangs`) an `absorb` that never returns until cancelled.
private final class FakeSummarizer: SummarizerProtocol {
  private let absorbed = Mutex<[[Segment]]>([])
  private let current: Mutex<String?>
  private let hangs: Bool

  init(summary: String? = nil, hangs: Bool = false) {
    current = Mutex(summary)
    self.hangs = hangs
  }

  func absorb(_ older: [Segment]) async {
    absorbed.withLock { $0.append(older) }
    while hangs, !Task.isCancelled { try? await Task.sleep(for: .seconds(60)) }
  }

  var summary: String? {
    get async { current.withLock { $0 } }
  }

  var absorbCount: Int { absorbed.withLock { $0.count } }
  func absorbedTexts(call: Int) -> [String] {
    absorbed.withLock { $0.indices.contains(call) ? $0[call].map(\.text) : [] }
  }
}

// MARK: - Harness

/// Levels as an audio pump would publish them for loud speech.
private let loud = LaneLevels(level: 0.9, bands: AudioBands(low: 0.4, mid: 0.8, high: 0.6))

private let english = Locale.Language(identifier: "en")
private let spanish = Locale.Language(identifier: "es")

@MainActor
private struct Harness {
  let clock = ManualClock()
  let remote: FakeCapture
  let mic: FakeCapture
  let remoteSTT: FakeSTT
  let micSTT: FakeSTT
  let translator: FakeTranslator
  let assistant: FakeAssistant?
  let state = SessionState()
  let session: Session

  init(
    assistant: FakeAssistant? = FakeAssistant(),
    translator: FakeTranslator = FakeTranslator(),
    remote: FakeCapture = FakeCapture(),
    mic: FakeCapture = FakeCapture(),
    remoteSTT: FakeSTT = FakeSTT(),
    micSTT: FakeSTT = FakeSTT(commitsWhenAudioEnds: true),
    summarizer: SummarizerProtocol? = nil,
    latency: LatencyLog? = nil
  ) {
    self.mic = mic
    self.remoteSTT = remoteSTT
    self.micSTT = micSTT
    self.assistant = assistant
    self.translator = translator
    self.remote = remote
    session = Session(
      pair: LanguagePair(theirs: english, mine: spanish), remote: remote, mic: mic,
      remoteSTT: remoteSTT, micSTT: micSTT, translator: translator, assistant: assistant,
      summarizer: summarizer, latency: latency, state: state, clock: clock.sessionClock)
  }

  func loudChunk() -> AudioChunk {
    AudioChunk(samples: [Int16](repeating: 8000, count: 1600), sampleRate: 16_000, time: clock.now)
  }

  /// 100 ms of a loud 900 Hz tone: speech-like energy in the mid band.
  func voiceChunk() -> AudioChunk {
    let samples = (0..<1600).map { index in
      Int16((8000 * sin(2 * Double.pi * 900 * Double(index) / 16_000)).rounded())
    }
    return AudioChunk(samples: samples, sampleRate: 16_000, time: clock.now)
  }

  /// Sends one speech chunk to the remote lane and waits until its STT got it.
  func speak() async {
    let before = remoteSTT.chunks(run: 0).count
    remote.send(loudChunk())
    _ = await eventually { remoteSTT.chunks(run: 0).count > before }
  }

  /// Advances the clock 100 ms at a time; the quiet capture is padded with one silent chunk
  /// per step, which also feeds the pause detector.
  func beQuiet(steps: Int) async {
    for _ in 0..<steps {
      let before = remoteSTT.chunks(run: 0).count
      clock.advance(by: .milliseconds(100))
      _ = await eventually { remoteSTT.chunks(run: 0).count > before }
    }
  }

  /// A remote turn the provider commits and ends.
  func remoteTurn(_ text: String) {
    remoteSTT.send(.partial(text))
    remoteSTT.send(.committed(text))
    remoteSTT.send(.turnEnded)
  }

  var remoteLines: [String] { state.lines.filter { $0.speaker == .remote }.map(\.original) }

  /// Waits for the mic lane's pending transcript retry, checks it doesn't start 100 ms before
  /// `delay`, then moves the clock to `delay` and waits for the retry's start.
  func passRetryBackoff(_ delay: Duration) async -> Bool {
    guard await eventually({ session.isTranscriptRetryPending }) else { return false }
    let starts = micSTT.startCount
    clock.advance(by: delay - .milliseconds(100))
    await settle()
    guard micSTT.startCount == starts else { return false }
    clock.advance(by: .milliseconds(100))
    return await eventually { micSTT.startCount == starts + 1 }
  }
}

@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
  let deadline = ContinuousClock.now + .seconds(2)
  while !condition() {
    if ContinuousClock.now >= deadline { return false }
    try? await Task.sleep(for: .milliseconds(1))
  }
  return true
}

/// Lets in-flight tasks run, for assertions that something did NOT happen.
@MainActor
private func settle() async {
  for _ in 0..<20 { await Task.yield() }
  try? await Task.sleep(for: .milliseconds(5))
}

/// Waits a millisecond even when the calling task is cancelled, for fakes that, like a slow
/// provider, carry on after the session gave up on them. `try? await Task.sleep` would not do:
/// in a cancelled task it returns at once, so a wait loop built on it spins on a thread of the
/// shared pool for good, and with a handful of those (CI machines have three cores) every
/// other test in the process stalls. The sleep here runs in its own task, which the
/// cancellation doesn't reach.
private func napIgnoringCancellation() async {
  await Task { try? await Task.sleep(for: .milliseconds(1)) }.value
}

/// Blocks the calling thread (here the main actor) without suspending.
private func blockThisThread(for seconds: Double) {
  Thread.sleep(forTimeInterval: seconds)
}

private func line(
  _ speaker: Speaker, _ text: String, spokenAt: ContinuousClock.Instant = .now
) -> TranscriptLine {
  TranscriptLine(speaker: speaker, original: text, spokenAt: spokenAt)
}

private func suggestions(_ texts: String...) -> AssistResult {
  AssistResult(
    terms: [TermNote(term: texts[0], explanation: "term")],
    suggestions: texts.map { ReplySuggestion(text: $0, translation: "t:\($0)") })
}

// MARK: - Tests

@MainActor
@Suite struct SessionTests {
  @Test func stableSentenceBecomesTranslatedLineAndTailStaysPending() async throws {
    let h = Harness()
    try await h.session.start()
    #expect(h.state.status == .listening)

    h.remoteSTT.send(.partial("Hello there. How"))
    #expect(await eventually { h.state.pendingRemoteText == "Hello there. How" })
    h.clock.advance(by: .milliseconds(300))

    #expect(await eventually { h.state.lines.first?.translation != nil })
    let line = try #require(h.state.lines.first)
    #expect(h.state.lines.count == 1)
    #expect(line.speaker == .remote)
    #expect(line.original == "Hello there.")
    #expect(line.translation == "mine:Hello there.")
    #expect(h.state.pendingRemoteText == "How")
  }

  @Test func commitClearsThePendingPartial() async throws {
    let h = Harness()
    try await h.session.start()
    h.remoteSTT.send(.partial("Good morning"))
    #expect(await eventually { h.state.pendingRemoteText == "Good morning" })
    h.remoteSTT.send(.committed("Good morning."))
    #expect(await eventually { h.remoteLines == ["Good morning."] })
    #expect(h.state.pendingRemoteText.isEmpty)
  }

  @Test func explicitEmptyPartialClearsAndTheNextUtteranceStartsFresh() async throws {
    let h = Harness()
    try await h.session.start()
    h.remoteSTT.send(.partial("Okay. Uh"))
    #expect(await eventually { h.state.pendingRemoteText == "Okay. Uh" })
    h.clock.advance(by: .milliseconds(300))
    #expect(await eventually { h.remoteLines == ["Okay."] })

    h.remoteSTT.send(.partial(""))
    #expect(await eventually { h.state.pendingRemoteText.isEmpty })
    h.remoteSTT.send(.partial("Hi."))
    #expect(await eventually { h.state.pendingRemoteText == "Hi." })
  }

  @Test func silenceEndsTheTurnWhenTheProviderDoesNot() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    await h.speak()
    h.remoteSTT.send(.partial("Where do we start"))
    #expect(await eventually { h.state.pendingRemoteText == "Where do we start" })

    // The capture goes quiet; padding feeds the detector: pause at 700 ms, turn end at 1.5 s.
    await h.beQuiet(steps: 15)
    #expect(await eventually { h.remoteLines == ["Where do we start"] })

    // The provider's late commit (punctuated, a word longer) and turn end belong to the
    // turn that already ended: the extra word is shown.
    h.remoteSTT.send(.committed("Where do we start now?"))
    h.remoteSTT.send(.turnEnded)
    #expect(await eventually { h.remoteLines == ["Where do we start", "now?"] })
    await settle()
    #expect(assistant.callCount == 0)
  }

  @Test func speechAfterASilentTurnEndStartsTheNextTurn() async throws {
    let h = Harness()
    try await h.session.start()
    await h.speak()
    h.remoteSTT.send(.partial("Where do we start"))
    #expect(await eventually { h.state.pendingRemoteText == "Where do we start" })
    await h.beQuiet(steps: 15)
    #expect(await eventually { h.remoteLines == ["Where do we start"] })

    // The speaker goes on with the same (still uncommitted) utterance.
    await h.speak()
    h.remoteSTT.send(.committed("Where do we start and when?"))
    h.remoteSTT.send(.turnEnded)
    #expect(await eventually { h.remoteLines == ["Where do we start", "and when?"] })
  }

  @Test func aLateCommitAfterASilentTurnEndIsAnotherLine() async throws {
    let h = Harness()
    try await h.session.start()
    // A provider with no partials and no turn signal (like Apple's) commits after the
    // detector already saw the end of the turn.
    await h.speak()
    await h.beQuiet(steps: 15)
    await settle()
    #expect(h.remoteLines.isEmpty)

    h.remoteSTT.send(.committed("Where are you?"))
    #expect(await eventually { h.remoteLines == ["Where are you?"] })
  }

  @Test func aStoppedSessionCanStartAgain() async throws {
    let h = Harness()
    try await h.session.start()
    #expect(await eventually { h.micSTT.runCount == 1 })
    await h.session.stop()
    #expect(h.state.status == .idle)
    #expect(!h.state.isMicAvailable)

    try await h.session.start()
    #expect(h.state.status == .listening)
    #expect(h.state.isMicAvailable)
    #expect(h.remoteSTT.runCount == 2)
    #expect(await eventually { h.micSTT.runCount == 2 })

    h.remoteSTT.send(.committed("Back again."), run: 1)
    #expect(await eventually { h.remoteLines == ["Back again."] })
    h.micSTT.send(.committed("Me too"), run: 1)
    #expect(await eventually { h.state.lines.last?.original == "Me too" })

    // The new mic lane keeps receiving audio after the old lane's cleanup.
    h.clock.advance(by: .milliseconds(400))  // Past the mic lane's 300 ms padding delay.
    #expect(await eventually { !h.micSTT.chunks(run: 1).isEmpty })
    #expect(!h.micSTT.audioEnded(run: 1))
    // The capture's status stream ended with the first run (one capture per session), so a
    // restarted session no longer hears capture status.
    #expect(h.remote.isStatusFinished)
  }

  @Test func levelsFollowEachLaneAndResetOnStop() async throws {
    let h = Harness()
    try await h.session.start()
    #expect(await eventually { h.micSTT.runCount == 1 })
    #expect(h.state.remoteLevel == 0)
    #expect(h.state.micLevel == 0)

    h.remote.send(h.loudChunk())
    #expect(await eventually { h.state.remoteLevel > 0.9 })
    #expect(h.state.micLevel == 0)
    h.mic.send(h.loudChunk())
    #expect(await eventually { h.state.micLevel > 0.9 })

    // Silence (padding) pulls the remote level down again.
    h.clock.advance(by: .milliseconds(200))
    #expect(await eventually { h.state.remoteLevel < 0.9 })

    await h.session.stop()
    #expect(h.state.remoteLevel == 0)
    #expect(h.state.micLevel == 0)
    await settle()
    #expect(h.state.remoteLevel == 0)
    #expect(h.state.micLevel == 0)
  }

  @Test func bandsFollowEachLaneAndResetOnStop() async throws {
    let h = Harness()
    try await h.session.start()
    #expect(await eventually { h.micSTT.runCount == 1 })
    #expect(h.state.remoteBands == .zero)
    #expect(h.state.micBands == .zero)

    h.remote.send(h.voiceChunk())
    #expect(await eventually { h.state.remoteBands.mid > 0.9 })
    #expect(h.state.micBands == .zero)
    h.mic.send(h.voiceChunk())
    #expect(await eventually { h.state.micBands.mid > 0.9 })

    await h.session.stop()
    #expect(h.state.remoteBands == .zero)
    #expect(h.state.micBands == .zero)
    await settle()
    #expect(h.state.remoteBands == .zero)
    #expect(h.state.micBands == .zero)
  }

  @Test func noLevelIsWrittenForAStaleRunOrAfterStop() async throws {
    let h = Harness()
    try await h.session.start()
    // A level of an older run (a start before this one) is ignored while running...
    h.session.publishLevels(loud, lane: .remote, run: 0)
    h.session.publishLevels(loud, lane: .mic, run: 0)
    #expect(h.state.remoteLevel == 0)
    #expect(h.state.micLevel == 0)
    #expect(h.state.remoteBands == .zero)

    // ...and one still in flight when the session stops never lands.
    h.remote.send(h.voiceChunk())
    h.mic.send(h.voiceChunk())
    await h.session.stop()
    await settle()
    #expect(h.state.remoteLevel == 0)
    #expect(h.state.micLevel == 0)
    for run in 0...3 {
      h.session.publishLevels(loud, lane: .remote, run: run)
      h.session.publishLevels(loud, lane: .mic, run: run)
    }
    #expect(h.state.remoteLevel == 0)
    #expect(h.state.micLevel == 0)
    #expect(h.state.remoteBands == .zero)
    #expect(h.state.micBands == .zero)
  }

  @Test func noMicLevelIsWrittenAfterTheMicCaptureEnded() async throws {
    let h = Harness()
    try await h.session.start()
    #expect(await eventually { h.micSTT.runCount == 1 })
    h.mic.send(h.voiceChunk())
    #expect(await eventually { h.state.micBands.mid > 0.9 })
    await h.mic.stop()
    #expect(await eventually { !h.state.isMicAvailable })
    // The capture's end resets the mic lane's levels and bands...
    #expect(h.state.micLevel == 0)
    #expect(h.state.micBands == .zero)
    // ...and a level still buffered for the mic lane lands after that reset: it is dropped,
    // while the remote lane of the same run keeps publishing.
    for run in 0...3 {
      h.session.publishLevels(loud, lane: .mic, run: run)
      h.session.publishLevels(loud, lane: .remote, run: run)
    }
    #expect(h.state.micLevel == 0)
    #expect(h.state.micBands == .zero)
    #expect(h.state.remoteLevel == 0.9)
    #expect(h.state.remoteBands == loud.bands)
  }

  @Test func audioReachesTheSTTWhileTheMainActorIsBusy() async throws {
    // The pumps never wait for the main actor (a stalled UI must not delay the audio).
    let h = Harness()
    try await h.session.start()
    for _ in 0..<50 { h.remote.send(h.loudChunk()) }
    // Block the main actor, without suspending, for much longer than the pump needs.
    blockThisThread(for: 0.5)
    #expect(h.remoteSTT.chunks(run: 0).count >= 50)
  }

  @Test func audioReachesTheSTTAcrossPausesWhileTheMainActorIsBusy() async throws {
    // Pause events are handed to the main actor without the pump waiting for it.
    let h = Harness()
    try await h.session.start()
    func quietChunk() -> AudioChunk {
      AudioChunk(samples: [Int16](repeating: 0, count: 1600), sampleRate: 16_000, time: h.clock.now)
    }
    // Three rounds of speech, a pause (700 ms), a turn end (1.5 s), then speech again.
    var sent = 0
    for _ in 0..<3 {
      h.remote.send(h.loudChunk())
      for _ in 0..<16 { h.remote.send(quietChunk()) }
      sent += 17
    }
    h.remote.send(h.loudChunk())
    sent += 1
    // Block the main actor, without suspending, for much longer than the pump needs.
    blockThisThread(for: 0.5)
    #expect(h.remoteSTT.chunks(run: 0).count >= sent)

    // The session keeps working once the main actor is free.
    h.remoteSTT.send(.committed("Still talking."))
    #expect(await eventually { h.remoteLines == ["Still talking."] })
  }

  @Test func paddingFollowsElapsedTimeDespiteTickJitter() async throws {
    let clock = ManualClock()
    let (capture, input) = AsyncStream.makeStream(of: AudioChunk.self)
    let padded = Lane.padded(capture, clock: clock.sessionClock, padding: .remote)
    let samples = Mutex(0)
    let reader = Task {
      for await chunk in padded { samples.withLock { $0 += chunk.samples.count } }
    }

    // Ticks alternate 99 ms and 101 ms apart: 2 s in all, ending on a padded tick.
    for step in 0..<20 {
      clock.advance(by: .milliseconds(step.isMultiple(of: 2) ? 99 : 101))
      await Task.yield()
    }
    #expect(await eventually { samples.withLock { $0 } == 32_000 })
    await settle()
    #expect(samples.withLock { $0 } == 32_000)
    input.finish()
    await reader.value
  }

  // Real wall-clock timing: shared CI runners are too loaded for a 10% bound, so it runs locally.
  @Test(
    .disabled(
      if: ProcessInfo.processInfo.environment["CI"] != nil, "wall-clock timing is unreliable on CI")
  )
  func paddingMatchesWallClockTimeOnTheLiveClock() async throws {
    let (capture, input) = AsyncStream.makeStream(of: AudioChunk.self)
    let started = ContinuousClock.now
    let padded = Lane.padded(capture, clock: .live, padding: .remote)
    let collected = Mutex((seconds: 0.0, end: started))
    let reader = Task {
      for await chunk in padded {
        collected.withLock {
          $0.seconds += chunk.durationSeconds
          $0.end = chunk.time + .seconds(chunk.durationSeconds)
        }
      }
    }
    try await Task.sleep(for: .milliseconds(1500))
    input.finish()
    await reader.value

    let (padding, end) = collected.withLock { ($0.seconds, $0.end) }
    let elapsed = Lane.seconds(end - started)
    #expect(elapsed > 1.2)
    #expect(abs(padding - elapsed) <= elapsed * 0.1)
  }

  @Test func oneMicSTTFailureIsRetriedAfterABackoff() async throws {
    let h = Harness(micSTT: FakeSTT(commitsWhenAudioEnds: true, failingStarts: [0]))
    try await h.session.start()
    // Not at once: a short network drop must not use up the retries in a second.
    #expect(await h.passRetryBackoff(.milliseconds(500)))
    #expect(await eventually { h.micSTT.runCount == 1 })
    #expect(h.micSTT.startCount == 2)
    #expect(h.state.isMicAvailable)
    h.micSTT.send(.committed("Hello"), run: 0)
    #expect(await eventually { h.state.lines.last?.original == "Hello" })
    #expect(h.mic.stopCount == 0)
  }

  @Test func repeatedMicSTTFailuresTurnTheMicLaneOff() async throws {
    let h = Harness(micSTT: FakeSTT(commitsWhenAudioEnds: true, failingStarts: [0, 1, 2, 3]))
    try await h.session.start()
    // Retried after 0.5 s, 1 s and 2 s; the fourth failure in a row turns the lane off.
    #expect(await h.passRetryBackoff(.milliseconds(500)))
    #expect(await h.passRetryBackoff(.seconds(1)))
    #expect(await h.passRetryBackoff(.seconds(2)))
    #expect(await eventually { !h.state.isMicAvailable })
    #expect(h.micSTT.startCount == 4)
    #expect(!h.session.isTranscriptRetryPending)
    #expect(h.state.status == .listening)
    await h.session.beginSayIt()
    #expect(h.state.sayIt == nil)

    // The remote lane is unaffected.
    h.remoteSTT.send(.committed("Still here."))
    #expect(await eventually { h.remoteLines == ["Still here."] })
    #expect(await eventually { h.mic.stopCount >= 1 })  // The microphone is turned off.
  }

  @Test func reconnectEventsDoNotResetTheFailureCount() async throws {
    // Starts 0 and 1 fail; run 0 (start 2) only reconnects before its provider gives up;
    // start 3 fails: the fourth failure in a row.
    let h = Harness(micSTT: FakeSTT(commitsWhenAudioEnds: true, failingStarts: [0, 1, 3]))
    try await h.session.start()
    #expect(await h.passRetryBackoff(.milliseconds(500)))
    #expect(await h.passRetryBackoff(.seconds(1)))
    #expect(await eventually { h.micSTT.runCount == 1 })
    h.micSTT.send(.connectionLost, run: 0)
    h.micSTT.send(.reconnected, run: 0)
    h.micSTT.finish(run: 0)
    #expect(await h.passRetryBackoff(.seconds(2)))
    #expect(await eventually { !h.state.isMicAvailable })
  }

  @Test func aTranscriptResetsTheFailureCount() async throws {
    let h = Harness(micSTT: FakeSTT(commitsWhenAudioEnds: true, failingStarts: [0, 1, 3]))
    try await h.session.start()
    #expect(await h.passRetryBackoff(.milliseconds(500)))
    #expect(await h.passRetryBackoff(.seconds(1)))
    #expect(await eventually { h.micSTT.runCount == 1 })
    // The run heard the user, so its end is a first failure again: back to 0.5 s.
    h.micSTT.send(.partial("Hi"), run: 0)
    h.micSTT.finish(run: 0)
    #expect(await h.passRetryBackoff(.milliseconds(500)))
    #expect(await h.passRetryBackoff(.seconds(1)))
    #expect(await eventually { h.micSTT.runCount == 2 })
    #expect(h.state.isMicAvailable)
  }

  @Test func aPendingRetryIsDroppedWhenSayItTakesTheMic() async throws {
    let h = Harness(micSTT: FakeSTT(commitsWhenAudioEnds: true, failingStarts: [0]))
    try await h.session.start()
    #expect(await eventually { h.session.isTranscriptRetryPending })
    await h.session.beginSayIt()
    #expect(!h.session.isTranscriptRetryPending)
    #expect(await eventually { h.micSTT.runCount == 1 })
    h.micSTT.send(.partial("Hola"), run: 0)
    #expect(await eventually { h.state.sayIt?.source == "Hola" })
    await h.session.endSayIt()
    #expect(await eventually { h.micSTT.runCount == 2 })
    #expect(h.micSTT.language(run: 1) == english)

    // The old retry's deadline passes: no extra run.
    h.clock.advance(by: .seconds(1))
    await settle()
    #expect(h.micSTT.startCount == 3)
  }

  @Test func stopCancelsAPendingRetry() async throws {
    let h = Harness(micSTT: FakeSTT(commitsWhenAudioEnds: true, failingStarts: [0]))
    try await h.session.start()
    #expect(await eventually { h.session.isTranscriptRetryPending })
    await h.session.stop()
    #expect(!h.session.isTranscriptRetryPending)
    #expect(await eventually { h.clock.tickerCount == 0 })
    h.clock.advance(by: .seconds(1))
    await settle()
    #expect(h.micSTT.startCount == 1)
  }

  @Test func aFailedSayItShowsANoticeAndKeepsTheMicLane() async throws {
    let h = Harness(micSTT: FakeSTT(commitsWhenAudioEnds: true, failingStarts: [1]))
    try await h.session.start()
    #expect(await eventually { h.micSTT.runCount == 1 })
    await h.session.beginSayIt()
    #expect(await eventually { h.micSTT.startCount == 2 })
    let failed = SayItCard(source: "", isWorking: false, notice: Session.sayItFailedNotice)
    #expect(await eventually { h.state.sayIt == failed })
    #expect(h.state.isMicAvailable)

    // Letting go restores the transcript run; the notice stays.
    await h.session.endSayIt()
    #expect(h.state.sayIt == failed)
    #expect(await eventually { h.micSTT.runCount == 2 })
    #expect(h.micSTT.language(run: 1) == english)
    h.micSTT.send(.committed("See you"), run: 1)
    #expect(await eventually { h.state.lines.last?.original == "See you" })
    #expect(h.mic.stopCount == 0)

    // The next press works.
    await h.session.beginSayIt()
    #expect(await eventually { h.micSTT.runCount == 3 })
    #expect(h.state.sayIt == SayItCard(source: "", isWorking: true))
    h.micSTT.send(.partial("Hola"), run: 2)
    #expect(await eventually { h.state.sayIt?.source == "Hola" })
    await h.session.endSayIt()
    #expect(h.state.sayIt?.translation == "theirs:Hola")
  }

  @Test func aSayItFailingAfterTheKeyIsReleasedStillShowsTheNotice() async throws {
    // A slow connect: the say-it start fails only after the user let go.
    let h = Harness(micSTT: FakeSTT(commitsWhenAudioEnds: true, failingStarts: [1], gated: true))
    try await h.session.start()
    #expect(await eventually { h.micSTT.startCount == 1 })
    await h.session.beginSayIt()
    #expect(await eventually { h.micSTT.startCount == 2 })
    let end = Task { await h.session.endSayIt() }
    #expect(await eventually { h.micSTT.startCount == 3 })
    h.micSTT.openGate()
    await end.value
    #expect(
      h.state.sayIt == SayItCard(source: "", isWorking: false, notice: Session.sayItFailedNotice))
    #expect(h.state.isMicAvailable)
    #expect(await eventually { h.micSTT.runCount == 2 })
  }

  @Test func startWarmsUpWithoutWaiting() async throws {
    // Every warm-up here never finishes: `start` must not wait for any of them.
    let h = Harness(micSTT: FakeSTT(commitsWhenAudioEnds: true, preparesForever: true))
    try await h.session.start()
    #expect(h.state.status == .listening)
    let assistant = try #require(h.assistant)
    #expect(await eventually { assistant.warmUpCount == 1 })
    #expect(
      await eventually {
        h.translator.warmedPairs == [LanguagePair(theirs: english, mine: spanish)]
      })
    // The say-it language's speech model is fetched now, not on the first press.
    #expect(await eventually { h.micSTT.preparedLanguages == [spanish] })
    #expect(h.remoteSTT.preparedLanguages.isEmpty)
  }

  @Test func aFailedSpeechModelPreparationDoesNotStopTheSession() async throws {
    let h = Harness(micSTT: FakeSTT(commitsWhenAudioEnds: true, preparesForever: false))
    try await h.session.start()
    #expect(await eventually { h.micSTT.preparedLanguages == [spanish] })
    await settle()
    #expect(h.state.status == .listening)
    #expect(h.state.isMicAvailable)
  }

  // MARK: Suggestions on demand

  @Test func turnEndSendsNoSuggestionRequest() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    await h.speak()
    h.remoteSTT.send(.partial("We need to refactor the onboarding. Can you"))
    h.remoteSTT.send(.committed("We need to refactor the onboarding. Can you help?"))
    h.remoteSTT.send(.turnEnded)
    #expect(
      await eventually {
        h.remoteLines.joined(separator: " ")
          == "We need to refactor the onboarding. Can you help?"
      })
    // A pause and the detector's own turn end (1.5 s of padded silence) ask nothing either.
    await h.beQuiet(steps: 16)
    await settle()
    #expect(assistant.callCount == 0)
    #expect(h.state.suggestions.isEmpty)
    #expect(!h.state.isSuggesting)
  }

  @Test func aPauseSendsNoSuggestionRequest() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    await h.speak()
    h.remoteSTT.send(.partial("Where do we start"))
    #expect(await eventually { h.state.pendingRemoteText == "Where do we start" })
    await h.beQuiet(steps: 7)
    #expect(await eventually { h.remoteLines == ["Where do we start"] })
    await settle()
    #expect(assistant.callCount == 0)
  }

  @Test func requestSuggestionsAnswersLatestRemoteTurn() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.state.lines = [
      line(.remote, "A."), line(.me, "B."), line(.remote, "C."), line(.remote, "D."),
    ]
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    #expect(assistant.turnText(call: 0) == "C. D.")
    #expect(assistant.transcript(call: 0) == ["A.", "B."])
  }

  // MARK: Conversation context

  @Test func suggestionUsesSummaryAndRecentWindow() async throws {
    let summarizer = FakeSummarizer(summary: "They plan a trip.")
    let h = Harness(summarizer: summarizer)
    let assistant = try #require(h.assistant)
    try await h.session.start()
    let now = h.clock.now
    h.state.lines = [
      line(.remote, "Ancient.", spokenAt: now - .seconds(900)),
      line(.me, "Old.", spokenAt: now - .seconds(301)),
      line(.remote, "Edge.", spokenAt: now - .seconds(299)),
      line(.me, "Recent.", spokenAt: now - .seconds(60)),
      line(.remote, "Question?", spokenAt: now - .seconds(5)),
    ]
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    let context = try #require(assistant.context(call: 0))
    #expect(context.recent.map(\.text) == ["Edge.", "Recent."])
    #expect(context.recent.map(\.speaker) == [.remote, .me])
    #expect(context.recent.first?.startedAt == now - .seconds(299))
    #expect(context.summary == "They plan a trip.")
    #expect(assistant.turnText(call: 0) == "Question?")
  }

  @Test func suggestionWithoutASummarizerHasNoSummary() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.state.lines = [line(.remote, "Hello?")]
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    #expect(assistant.context(call: 0)?.summary == nil)
  }

  @Test func suggestionDoesNotWaitForSlowSummarizer() async throws {
    let summarizer = FakeSummarizer(hangs: true)
    let h = Harness(summarizer: summarizer)
    let assistant = try #require(h.assistant)
    try await h.session.start()
    let now = h.clock.now
    h.state.lines = [
      line(.me, "Long ago.", spokenAt: now - .seconds(600)),
      line(.remote, "Now?", spokenAt: now),
    ]
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    #expect(assistant.context(call: 0)?.summary == nil)
    #expect(assistant.context(call: 0)?.recent.map(\.text) == [])
    // The request still started the absorb of the older line, in the background.
    #expect(await eventually { summarizer.absorbCount == 1 })
    #expect(summarizer.absorbedTexts(call: 0) == ["Long ago."])
  }

  @Test func aSuggestionRequestAbsorbsOnlyWhenNothingIsInFlight() async throws {
    let summarizer = FakeSummarizer(hangs: true)
    let h = Harness(summarizer: summarizer)
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.state.lines = [
      line(.me, "Long ago.", spokenAt: h.clock.now - .seconds(600)),
      line(.remote, "Now?"),
    ]
    h.session.requestSuggestions()
    #expect(await eventually { summarizer.absorbCount == 1 && assistant.callCount == 1 })
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 2 })
    await settle()
    #expect(summarizer.absorbCount == 1)
  }

  @Test func aRequestWithNothingOlderDoesNotCallTheSummarizer() async throws {
    let summarizer = FakeSummarizer()
    let h = Harness(summarizer: summarizer)
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.state.lines = [line(.remote, "Hi."), line(.me, "Hello."), line(.remote, "Ready?")]
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    await settle()
    #expect(summarizer.absorbCount == 0)
  }

  @Test func backgroundSummaryRunsEveryTwoMinutes() async throws {
    let summarizer = FakeSummarizer(summary: "S")
    let h = Harness(summarizer: summarizer)
    try await h.session.start()
    #expect(await eventually { h.micSTT.runCount == 1 })
    #expect(h.clock.tickerCount == 4)  // Remote padding, mic padding, segmenter, summary.
    h.state.lines = [
      line(.remote, "Old one.", spokenAt: h.clock.now - .seconds(200)),
      line(.me, "Old two.", spokenAt: h.clock.now - .seconds(190)),
    ]
    h.clock.advance(by: .seconds(120))
    #expect(await eventually { summarizer.absorbCount == 1 })
    // The lines were 320 and 310 s old at the tick, so both are older than the window.
    #expect(summarizer.absorbedTexts(call: 0) == ["Old one.", "Old two."])
    h.state.lines.append(line(.remote, "Fresh.", spokenAt: h.clock.now))
    h.clock.advance(by: .seconds(120))
    #expect(await eventually { summarizer.absorbCount == 2 })
    #expect(summarizer.absorbedTexts(call: 1) == ["Old one.", "Old two."])
  }

  @Test func aTickAfterStopOrFromAnotherRunAbsorbsNothing() async throws {
    let summarizer = FakeSummarizer(summary: "S")
    let h = Harness(summarizer: summarizer)
    try await h.session.start()
    h.state.lines = [line(.remote, "Old.", spokenAt: h.clock.now - .seconds(1000))]
    // A tick of another run (a buffered tick of an earlier run) is ignored.
    h.session.absorbOlderLines(run: 99)
    await settle()
    #expect(summarizer.absorbCount == 0)

    await h.session.stop()
    // The tick stream keeps its newest tick, so one can still arrive after the stop.
    for run in 0...3 { h.session.absorbOlderLines(run: run) }
    await settle()
    #expect(summarizer.absorbCount == 0)
  }

  @Test func aLineAgingOutOfTheWindowIsInTheSummaryFirst() async throws {
    let summarizer = FakeSummarizer(summary: "S")
    let h = Harness(summarizer: summarizer)
    let assistant = try #require(h.assistant)
    try await h.session.start()
    #expect(await eventually { h.micSTT.runCount == 1 })
    h.state.lines = [
      line(.remote, "Aged.", spokenAt: h.clock.now - .seconds(80)),
      line(.me, "Reply.", spokenAt: h.clock.now - .seconds(70)),
    ]
    h.clock.advance(by: .seconds(120))  // The tick: both lines are 200 and 190 s old.
    #expect(await eventually { summarizer.absorbCount == 1 })
    #expect(summarizer.absorbedTexts(call: 0) == ["Aged.", "Reply."])

    h.state.lines.append(line(.remote, "Question?", spokenAt: h.clock.now))
    h.clock.advance(by: .seconds(120))  // The next tick; the press follows: 320 s old.
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    let context = try #require(assistant.context(call: 0))
    #expect(context.recent.isEmpty)  // Out of the window...
    #expect(context.summary == "S")  // ...and already in the summary.
  }

  @Test func theBackgroundSummarySkipsATickWhileOneIsInFlight() async throws {
    let summarizer = FakeSummarizer(hangs: true)
    let h = Harness(summarizer: summarizer)
    try await h.session.start()
    h.state.lines = [line(.remote, "Old.", spokenAt: h.clock.now - .seconds(1000))]
    h.clock.advance(by: .seconds(120))
    #expect(await eventually { summarizer.absorbCount == 1 })
    h.clock.advance(by: .seconds(120))
    await settle()
    #expect(summarizer.absorbCount == 1)
  }

  @Test func stopEndsTheSummaryTimerAndFreesAStuckAbsorb() async throws {
    let summarizer = FakeSummarizer(hangs: true)
    let h = Harness(summarizer: summarizer)
    try await h.session.start()
    h.state.lines = [line(.remote, "Old.", spokenAt: h.clock.now - .seconds(1000))]
    h.clock.advance(by: .seconds(120))
    #expect(await eventually { summarizer.absorbCount == 1 })

    await h.session.stop()
    #expect(await eventually { h.clock.tickerCount == 0 })
    h.clock.advance(by: .seconds(240))
    await settle()
    #expect(summarizer.absorbCount == 1)
  }

  @Test func theSummaryNeverTouchesTheSessionState() async throws {
    let summarizer = FakeSummarizer(summary: "S")
    let h = Harness(summarizer: summarizer)
    try await h.session.start()
    h.state.lines = [line(.remote, "Old.", spokenAt: h.clock.now - .seconds(1000))]
    let before = h.state.lines
    h.clock.advance(by: .seconds(120))
    #expect(await eventually { summarizer.absorbCount == 1 })
    await settle()
    #expect(h.state.lines == before)
    #expect(h.state.assistantNotice == nil)
    #expect(!h.state.isSuggesting)
  }

  @Test func theTurnIncludesPendingRemoteText() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.state.lines = [line(.remote, "A."), line(.me, "B."), line(.remote, "C.")]
    await h.speak()
    h.remoteSTT.send(.partial("And then"))
    #expect(await eventually { h.state.pendingRemoteText == "And then" })
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    #expect(assistant.turnText(call: 0) == "C. And then")
    #expect(assistant.transcript(call: 0) == ["A.", "B."])
  }

  @Test func pendingTextAfterTheUsersLineIsTheTurn() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.state.lines = [line(.remote, "A."), line(.me, "B.")]
    await h.speak()
    h.remoteSTT.send(.partial("And you"))
    #expect(await eventually { h.state.pendingRemoteText == "And you" })
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    #expect(assistant.turnText(call: 0) == "And you")
    #expect(assistant.transcript(call: 0) == ["A.", "B."])
  }

  @Test func theLastRemoteLineIsTheTurnWhenTheUserSpokeLast() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.state.lines = [line(.remote, "A."), line(.me, "B."), line(.remote, "C."), line(.me, "D.")]
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    #expect(assistant.turnText(call: 0) == "C.")
    #expect(assistant.transcript(call: 0) == ["A.", "B."])
  }

  @Test func isSuggestingTrueUntilStreamEnds() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.state.lines = [line(.remote, "Where do we start?")]
    #expect(!h.state.isSuggesting)
    h.session.requestSuggestions()
    #expect(h.state.isSuggesting)
    #expect(await eventually { assistant.callCount == 1 })

    assistant.yield(suggestions("Here"), call: 0)
    #expect(await eventually { h.state.suggestions.map(\.text) == ["Here"] })
    #expect(h.state.isSuggesting)

    assistant.finish(call: 0)
    #expect(await eventually { !h.state.isSuggesting })
    #expect(h.state.suggestions.map(\.text) == ["Here"])
  }

  @Test func requestWithNoRemoteLinesShowsNotice() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.state.lines = [line(.me, "Hello?")]
    h.session.requestSuggestions()
    await settle()
    #expect(assistant.callCount == 0)
    #expect(h.state.assistantNotice == "Nothing to answer yet")
    #expect(!h.state.isSuggesting)

    // A real request takes the notice away.
    h.state.lines.append(line(.remote, "Hi."))
    h.session.requestSuggestions()
    #expect(h.state.assistantNotice == nil)
    #expect(await eventually { assistant.callCount == 1 })
  }

  @Test func secondRequestSupersedesFirst() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.state.lines = [line(.remote, "Where do we start?")]
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    assistant.yield(suggestions("First"), call: 0)
    #expect(await eventually { h.state.suggestions.map(\.text) == ["First"] })

    // The first stream stays open. The second request clears what the first showed.
    h.session.requestSuggestions()
    #expect(h.state.suggestions.isEmpty && h.state.terms.isEmpty)
    #expect(await eventually { assistant.callCount == 2 })
    #expect(await eventually { assistant.isTerminated(call: 0) })

    assistant.yield(suggestions("Stale one", "Stale two"), call: 0)
    await settle()
    #expect(h.state.suggestions.isEmpty)
    assistant.yield(suggestions("Second"), call: 1)
    #expect(await eventually { h.state.suggestions.map(\.text) == ["Second"] })

    // The first stream ending late doesn't end the second request.
    assistant.finish(call: 0)
    await settle()
    #expect(h.state.isSuggesting)
    assistant.finish(call: 1)
    #expect(await eventually { !h.state.isSuggesting })
    #expect(h.state.suggestions.map(\.text) == ["Second"])
  }

  @Test func stopDuringSuggestionWritesNothing() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.state.lines = [line(.remote, "Where do we start?")]
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    assistant.yield(suggestions("Before"), call: 0)
    #expect(await eventually { h.state.suggestions.map(\.text) == ["Before"] })

    await h.session.stop()
    #expect(!h.state.isSuggesting)
    assistant.yield(suggestions("After"), call: 0)
    assistant.finish(call: 0)
    await settle()
    #expect(h.state.suggestions.map(\.text) == ["Before"])
    #expect(!h.state.isSuggesting)
  }

  @Test func aRequestWhileStoppedDoesNothing() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    h.state.lines = [line(.remote, "Where do we start?")]
    h.session.requestSuggestions()
    await settle()
    #expect(assistant.callCount == 0)
    #expect(!h.state.isSuggesting)
    #expect(h.state.assistantNotice == nil)
  }

  @Test func newSpeechLeavesShownSuggestionsAlone() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.remoteTurn("How long will it take?")
    #expect(await eventually { h.remoteLines == ["How long will it take?"] })
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    assistant.yield(suggestions("A week"), call: 0)
    #expect(await eventually { !h.state.suggestions.isEmpty })

    // They talk on: new words, a pause and a turn end don't touch the shown replies.
    await h.speak()
    h.remoteSTT.send(.partial("And the budget"))
    #expect(await eventually { h.state.pendingRemoteText == "And the budget" })
    await h.beQuiet(steps: 16)
    await settle()
    #expect(assistant.callCount == 1)
    #expect(!assistant.isTerminated(call: 0))
    #expect(h.state.suggestions.map(\.text) == ["A week"])
    #expect(h.state.terms.map(\.term) == ["A week"])
  }

  @Test func typedSayItWinsOverDictationInProgress() async throws {
    let translator = FakeTranslator()
    translator.block("Hola")
    let h = Harness(translator: translator)
    try await h.session.start()
    await h.session.beginSayIt()
    #expect(await eventually { h.micSTT.runCount == 2 })

    let typed = Task { await h.session.sayItTyped("Hola") }
    #expect(await eventually { h.state.sayIt?.source == "Hola" })
    h.micSTT.send(.partial("Quiero decir"), run: 1)
    await settle()
    #expect(h.state.sayIt == SayItCard(source: "Hola", isWorking: true))

    translator.release("Hola")
    await typed.value
    #expect(
      h.state.sayIt == SayItCard(source: "Hola", translation: "theirs:Hola", isWorking: false))
    await h.session.endSayIt()
    #expect(
      h.state.sayIt == SayItCard(source: "Hola", translation: "theirs:Hola", isWorking: false))
  }

  @Test func overlappingStartAndStopNeverStopANewerRunsCapture() async throws {
    let remote = FakeCapture(gated: true)
    let h = Harness(remote: remote)
    let first = Task { try await h.session.start() }
    #expect(await eventually { remote.startCount == 1 })

    // Stop doesn't wait for the slow capture start: it interrupts it.
    await h.session.stop()
    #expect(h.state.status == .idle)
    try await first.value
    let second = Task { try await h.session.start() }
    #expect(await eventually { remote.startCount == 2 })

    // Both capture starts finish now. The abandoned one's late result must not stop the
    // capture the second run uses.
    remote.openGate()
    try await second.value
    await settle()
    #expect(remote.isRunning)
    #expect(h.state.status == .listening)
    #expect(h.remoteSTT.runCount == 1)
  }

  @Test func aProviderFailureShowsItsReason() async throws {
    let h = Harness()
    try await h.session.start()
    h.remoteSTT.send(.failed("ElevenLabs quota_exceeded"))
    h.remoteSTT.finish(run: 0)
    #expect(
      await eventually {
        h.state.status == .error("Transcription stopped: ElevenLabs quota_exceeded")
      })
  }

  @Test func transcriptionEndingStopsTheSessionAndAllowsARestart() async throws {
    let h = Harness()
    try await h.session.start()
    h.remoteSTT.send(.partial("Last words"))
    #expect(await eventually { h.state.pendingRemoteText == "Last words" })
    h.remoteSTT.finish(run: 0)
    #expect(await eventually { h.state.status == .error("Transcription stopped") })
    #expect(h.remoteLines == ["Last words"])
    // The error shows first; the capture stops right after (the stop is awaited later).
    #expect(await eventually { !h.remote.isRunning })

    try await h.session.start()
    #expect(h.state.status == .listening)
    #expect(h.remoteSTT.runCount == 2)
  }

  @Test func stopEndsPaddingTickersAndReaders() async throws {
    let h = Harness()
    try await h.session.start()
    #expect(await eventually { h.micSTT.runCount == 1 })
    #expect(h.clock.tickerCount == 3)  // Remote padding, mic padding, segmenter.

    await h.session.stop()
    #expect(await eventually { h.clock.tickerCount == 0 })
    #expect(await eventually { h.remoteSTT.audioEnded(run: 0) && h.micSTT.audioEnded(run: 0) })
    #expect(await eventually { h.remote.chunkStreamsFinished == 1 })
    #expect(await eventually { h.mic.chunkStreamsFinished == 1 })
    #expect(await eventually { h.remote.isStatusFinished })
    #expect(!h.state.isMicAvailable)
  }

  @Test func speechEndedIsMarkedWhenTheSpeechStopped() async throws {
    let latency = LatencyLog()
    let h = Harness(latency: latency)
    try await h.session.start()
    await h.speak()  // 100 ms of speech starting at t0: speech ends at t0 + 100 ms.
    h.remoteSTT.send(.partial("Ready when you are"))
    await h.beQuiet(steps: 7)  // The pause is noticed at t0 + 700 ms.
    #expect(await eventually { h.remoteLines == ["Ready when you are"] })
    h.remoteSTT.send(.committed("Ready when you are"))  // Committed at t0 + 700 ms.

    var committed: Duration?
    let deadline = ContinuousClock.now + .seconds(2)
    while committed == nil, ContinuousClock.now < deadline {
      committed = await latency.summary()[.committed]?.p50
      try? await Task.sleep(for: .milliseconds(1))
    }
    #expect(committed == .milliseconds(600))
  }

  @Test func stopDuringTheMicPermissionPromptReturnsPromptly() async throws {
    let mic = FakeCapture(promptsUntilStop: true)
    let h = Harness(mic: mic)
    let start = Task { try await h.session.start() }
    #expect(await eventually { mic.startCount == 1 })

    let isStopped = Mutex(false)
    let stop = Task {
      await h.session.stop()
      isStopped.withLock { $0 = true }
    }
    try #require(await eventually { isStopped.withLock { $0 } })
    #expect(h.state.status == .idle)
    #expect(mic.stopCount >= 1)  // The prompt's capture is told to stop: no mic after Allow.
    #expect(!h.remote.isRunning)
    try await start.value
    await stop.value

    try await h.session.start()
    #expect(h.state.status == .listening)
    #expect(h.state.isMicAvailable)
  }

  @Test func stopDuringASlowSTTConnectReturnsPromptly() async throws {
    let stt = FakeSTT(gated: true)
    let h = Harness(remoteSTT: stt)
    let start = Task { try await h.session.start() }
    #expect(await eventually { stt.startCount == 1 })

    let isStopped = Mutex(false)
    let stop = Task {
      await h.session.stop()
      isStopped.withLock { $0 = true }
    }
    try #require(await eventually { isStopped.withLock { $0 } })
    #expect(h.state.status == .idle)
    #expect(h.remote.stopCount >= 1)
    #expect(!h.remote.isRunning)
    try await start.value
    await stop.value

    // The connect finishes later: its stream is dropped, so the provider stops.
    stt.openGate()
    #expect(await eventually { stt.runCount == 1 && stt.isTerminated(run: 0) })

    try await h.session.start()
    #expect(h.state.status == .listening)
    #expect(stt.runCount == 2)
  }

  @Test func paddingKeepsA100msCadence() async throws {
    let clock = ManualClock()
    let (capture, input) = AsyncStream.makeStream(of: AudioChunk.self)
    let padded = Lane.padded(capture, clock: clock.sessionClock, padding: .remote)
    let sizes = Mutex<[Int]>([])
    let reader = Task {
      for await chunk in padded { sizes.withLock { $0.append(chunk.samples.count) } }
    }
    for step in 1...10 {
      clock.advance(by: .milliseconds(100))
      #expect(await eventually { sizes.withLock { $0.count } == step })
    }
    #expect(sizes.withLock { $0 } == [Int](repeating: 1600, count: 10))

    // Ticks 95 ms apart still pad on every tick (more than 90 ms, though under 100 ms).
    for step in 11...14 {
      clock.advance(by: .milliseconds(95))
      #expect(await eventually { sizes.withLock { $0.count } == step })
    }
    #expect(sizes.withLock { Array($0.suffix(4)) } == [1520, 1520, 1520, 1520])
    input.finish()
    await reader.value
  }

  @Test func paddingIsCappedAt250ms() async throws {
    let clock = ManualClock()
    let (capture, input) = AsyncStream.makeStream(of: AudioChunk.self)
    let padded = Lane.padded(capture, clock: clock.sessionClock, padding: .remote)
    let sizes = Mutex<[Int]>([])
    let reader = Task {
      for await chunk in padded { sizes.withLock { $0.append(chunk.samples.count) } }
    }
    clock.advance(by: .milliseconds(400))  // A stalled tick.
    #expect(await eventually { sizes.withLock { $0.count } == 1 })
    clock.advance(by: .milliseconds(100))
    #expect(await eventually { sizes.withLock { $0.count } == 2 })
    #expect(sizes.withLock { $0 } == [4000, 1600])
    input.finish()
    await reader.value
  }

  @Test func noPaddingWhileAudioArrivesEvery90ms() async throws {
    let clock = ManualClock()
    let (capture, input) = AsyncStream.makeStream(of: AudioChunk.self)
    let padded = Lane.padded(capture, clock: clock.sessionClock, padding: .remote)
    let chunks = Mutex<[AudioChunk]>([])
    let reader = Task {
      for await chunk in padded { chunks.withLock { $0.append(chunk) } }
    }
    for step in 1...10 {
      input.yield(
        AudioChunk(
          samples: [Int16](repeating: 8000, count: 160), sampleRate: 16_000, time: clock.now))
      #expect(await eventually { chunks.withLock { $0.count } == step })
      clock.advance(by: .milliseconds(90))
      await settle()
    }
    #expect(chunks.withLock { $0.count } == 10)
    #expect(chunks.withLock { $0.allSatisfy { $0.samples.count == 160 } })

    clock.advance(by: .milliseconds(1))  // Now 91 ms without audio.
    try #require(await eventually { chunks.withLock { $0.count } == 11 })
    #expect(chunks.withLock { $0[10].samples.count } == 1456)
    input.finish()
    await reader.value
  }

  @Test func micLaneDoesNotPadBetweenTapBursts() async throws {
    // A mic tap firing every 100 ms, each buffer cut into five 20 ms slices.
    let clock = ManualClock()
    let (capture, input) = AsyncStream.makeStream(of: AudioChunk.self)
    let padded = Lane.padded(capture, clock: clock.sessionClock, padding: .mic)
    let chunks = Mutex<[AudioChunk]>([])
    let reader = Task {
      for await chunk in padded { chunks.withLock { $0.append(chunk) } }
    }
    for burst in 1...10 {
      for _ in 0..<5 {
        input.yield(
          AudioChunk(
            samples: [Int16](repeating: 8000, count: 320), sampleRate: 16_000, time: clock.now))
      }
      #expect(await eventually { chunks.withLock { $0.count } == burst * 5 })
      clock.advance(by: .milliseconds(100))
      await settle()
    }
    #expect(chunks.withLock { $0.count } == 50)
    #expect(chunks.withLock { $0.allSatisfy { $0.samples.count == 320 } })

    // A real gap (the user stopped talking) is still padded, past 300 ms.
    clock.advance(by: .milliseconds(100))
    await settle()
    clock.advance(by: .milliseconds(101))
    try #require(await eventually { chunks.withLock { $0.count } == 51 })
    #expect(chunks.withLock { $0[50].samples.allSatisfy { $0 == 0 } })
    #expect(chunks.withLock { $0[50].samples.count } == 4816)  // 301 ms.
    input.finish()
    await reader.value
  }

  @Test func theSessionPadsTheMicLaneOnlyAfter300ms() async throws {
    let h = Harness()
    try await h.session.start()
    #expect(await eventually { h.micSTT.runCount == 1 })
    for _ in 0..<3 {
      h.clock.advance(by: .milliseconds(100))
      await settle()
    }
    #expect(h.micSTT.chunks(run: 0).isEmpty)
    #expect(h.remoteSTT.chunks(run: 0).count == 3)
    h.clock.advance(by: .milliseconds(100))
    #expect(await eventually { h.micSTT.chunks(run: 0).count == 1 })
    #expect(h.micSTT.chunks(run: 0).first?.samples.count == 6400)  // 400 ms.
  }

  @Test func aStopIssuedWhileAStartWaitsForItsTurnWins() async throws {
    let remote = FakeCapture(gated: true)
    let h = Harness(remote: remote)
    let first = Task { try await h.session.start() }
    #expect(await eventually { remote.startCount == 1 })
    let second = Task { try await h.session.start() }  // Waits for the first.
    await settle()

    let isStopped = Mutex(false)
    let stop = Task {
      await h.session.stop()
      isStopped.withLock { $0 = true }
    }
    try #require(await eventually { isStopped.withLock { $0 } })
    try await first.value
    try await second.value
    await stop.value
    #expect(h.state.status == .idle)
    #expect(remote.startCount == 1)  // The waiting start started nothing.
    #expect(!remote.isRunning)
    remote.openGate()
  }

  @Test func punctuationAddedByACommitIsNotALine() async throws {
    let h = Harness()
    try await h.session.start()
    await h.speak()
    h.remoteSTT.send(.partial("Where do we start"))
    #expect(await eventually { h.state.pendingRemoteText == "Where do we start" })
    await h.beQuiet(steps: 7)
    #expect(await eventually { h.remoteLines == ["Where do we start"] })

    h.remoteSTT.send(.committed("Where do we start?"))
    h.remoteSTT.send(.partial("Next."))
    #expect(await eventually { h.state.pendingRemoteText == "Next." })
    #expect(h.remoteLines == ["Where do we start"])
  }

  @Test func assistantFailureShowsANotice() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.state.lines = [line(.remote, "Hello?")]

    assistant.setFailure(.http(status: 401, type: "authentication_error", message: nil))
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    assistant.finish(call: 0)
    #expect(await eventually { h.state.assistantNotice == "Check your Anthropic key" })
    #expect(!h.state.isSuggesting)

    assistant.setFailure(nil)
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 2 })
    #expect(h.state.assistantNotice == nil)
    assistant.setFailure(.network(code: nil))
    assistant.finish(call: 1)
    #expect(await eventually { h.state.assistantNotice == "Assistant busy, try again" })
    #expect(!h.state.isSuggesting)
  }

  @Test func refusalClearsSuggestions() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.state.lines = [line(.remote, "Tell me something.")]
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    assistant.yield(suggestions("Sure"), call: 0)
    #expect(await eventually { !h.state.suggestions.isEmpty })

    assistant.setFailure(.refused)
    assistant.yield(AssistResult(), call: 0)
    assistant.finish(call: 0)
    #expect(await eventually { h.state.suggestions.isEmpty && h.state.terms.isEmpty })
    #expect(await eventually { !h.state.isSuggesting })
    #expect(h.state.assistantNotice == nil)
  }

  @Test func withoutAnAssistantTheTranscriptStillWorks() async throws {
    let h = Harness(assistant: nil)
    try await h.session.start()
    h.remoteTurn("Nice to meet you.")
    #expect(await eventually { h.state.lines.first?.translation == "mine:Nice to meet you." })
    await settle()
    #expect(h.state.suggestions.isEmpty)
    #expect(h.state.terms.isEmpty)
    #expect(h.state.assistantNotice == nil)
  }

  @Test func translationsLandInTheirOwnLinesOutOfOrder() async throws {
    let translator = FakeTranslator()
    translator.block("One.")
    let h = Harness(translator: translator)
    try await h.session.start()

    h.remoteSTT.send(.committed("One. Two."))
    #expect(await eventually { h.state.lines.count == 2 && h.state.lines[1].translation != nil })
    #expect(h.remoteLines == ["One.", "Two."])
    #expect(h.state.lines[0].translation == nil)
    #expect(h.state.lines[1].translation == "mine:Two.")

    translator.release("One.")
    #expect(await eventually { h.state.lines[0].translation == "mine:One." })
    #expect(h.state.lines[1].translation == "mine:Two.")
  }

  @Test func aFailedTranslationKeepsTheLine() async throws {
    let h = Harness(translator: FakeTranslator(failing: ["Bad one."]))
    try await h.session.start()
    h.remoteSTT.send(.committed("Bad one. Good one."))
    #expect(await eventually { h.state.lines.count == 2 && h.state.lines[1].translation != nil })
    await settle()
    #expect(h.remoteLines == ["Bad one.", "Good one."])
    #expect(h.state.lines[0].translation == nil)
  }

  @Test func connectionLossFlushesThePartialAndReconnects() async throws {
    let h = Harness()
    try await h.session.start()
    h.remoteSTT.send(.partial("Hello there. How"))
    #expect(await eventually { h.state.pendingRemoteText == "Hello there. How" })

    h.remoteSTT.send(.connectionLost)
    #expect(await eventually { h.state.status == .reconnecting })
    #expect(h.remoteLines == ["Hello there.", "How"])
    #expect(h.state.pendingRemoteText.isEmpty)
    #expect(await eventually { h.state.lines.allSatisfy { $0.translation != nil } })

    h.remoteSTT.send(.reconnected)
    #expect(await eventually { h.state.status == .listening })

    // The next utterance after the reconnect is not swallowed by the old one.
    h.remoteSTT.send(.partial("Hi."))
    #expect(await eventually { h.state.pendingRemoteText == "Hi." })
    h.clock.advance(by: .milliseconds(300))
    #expect(await eventually { h.remoteLines == ["Hello there.", "How", "Hi."] })
  }

  @Test func captureStatusMapsToSessionStatus() async throws {
    let h = Harness()
    try await h.session.start()
    let capture = h.remote.statusContinuation

    capture.yield(.permissionLikelyDenied)
    #expect(await eventually { h.state.status == .permissionNeeded })
    capture.yield(.running)
    #expect(await eventually { h.state.status == .listening })
    capture.yield(.rebuilding)
    await settle()
    #expect(h.state.status == .listening)
    capture.yield(.waitingForApp)
    #expect(await eventually { h.state.status == .waitingForCallApp })
    capture.yield(.failed("The tap stopped"))
    #expect(await eventually { h.state.status == .error("The tap stopped") })

    await h.session.stop()
    #expect(h.state.status == .idle)
  }

  @Test func startFailureShowsAnError() async throws {
    let h = Harness(remote: FakeCapture(failsToStart: true))
    await #expect(throws: FakeError.self) { try await h.session.start() }
    if case .error = h.state.status {
    } else {
      Issue.record("expected an error status, got \(h.state.status)")
    }
  }

  @Test func quietCaptureIsPaddedWithSilence() async throws {
    let clock = ManualClock()
    let (capture, input) = AsyncStream.makeStream(of: AudioChunk.self)
    let padded = Lane.padded(capture, clock: clock.sessionClock, padding: .remote)
    let received = Mutex<[AudioChunk]>([])
    let reader = Task {
      for await chunk in padded { received.withLock { $0.append(chunk) } }
    }
    func count() -> Int { received.withLock { $0.count } }

    // Nothing captured yet (waiting for the call app): still padded.
    clock.advance(by: .milliseconds(100))
    #expect(await eventually { count() == 1 })

    let speech = AudioChunk(
      samples: [Int16](repeating: 8000, count: 160), sampleRate: 16_000, time: clock.now)
    input.yield(speech)
    #expect(await eventually { count() == 2 })

    // The capture goes quiet: one 100 ms all-zero 16 kHz chunk per 100 ms without audio.
    clock.advance(by: .milliseconds(50))
    await settle()
    #expect(count() == 2)
    clock.advance(by: .milliseconds(50))
    #expect(await eventually { count() == 3 })
    let silence = received.withLock { $0[2] }
    #expect(silence.samples.count == 1600)
    #expect(silence.sampleRate == 16_000)
    #expect(silence.samples.allSatisfy { $0 == 0 })
    clock.advance(by: .milliseconds(100))
    #expect(await eventually { count() == 4 })

    // Audio again: no padding while it flows.
    input.yield(speech)
    #expect(await eventually { count() == 5 })
    clock.advance(by: .milliseconds(50))
    await settle()
    #expect(count() == 5)
    #expect(received.withLock { $0[4].samples.count } == 160)

    input.finish()
    await reader.value
    #expect(count() == 5)
  }

  @Test func remoteSTTKeepsReceivingAudioWhileTheCallIsQuiet() async throws {
    let h = Harness()
    try await h.session.start()
    await h.beQuiet(steps: 3)
    let chunks = h.remoteSTT.chunks(run: 0)
    #expect(chunks.count == 3)
    #expect(chunks.allSatisfy { $0.samples.count == 1600 && $0.samples.allSatisfy { $0 == 0 } })
  }

  @Test func typedSayItIsTranslatedIntoTheirLanguage() async {
    let h = Harness()
    await h.session.sayItTyped("¿Cuándo empezamos?")
    #expect(
      h.state.sayIt
        == SayItCard(
          source: "¿Cuándo empezamos?", translation: "theirs:¿Cuándo empezamos?",
          isWorking: false))
  }

  @Test func sayItRoutesMicSpeechIntoTheCard() async throws {
    let h = Harness()
    try await h.session.start()
    #expect(h.state.isMicAvailable)
    #expect(await eventually { h.micSTT.runCount == 1 })
    #expect(h.micSTT.language(run: 0) == english)

    // Outside say-it, the user's speech goes to the transcript as `.me`, untranslated.
    h.micSTT.send(.committed("Sounds good"), run: 0)
    #expect(await eventually { h.state.lines.contains { $0.speaker == .me } })
    #expect(
      h.state.lines.last
        == TranscriptLine(
          id: h.state.lines.last!.id, speaker: .me, original: "Sounds good", translation: nil,
          spokenAt: h.state.lines.last!.spokenAt))

    await h.session.beginSayIt()
    #expect(await eventually { h.micSTT.runCount == 2 })
    #expect(h.micSTT.language(run: 1) == spanish)
    #expect(await eventually { h.micSTT.audioEnded(run: 0) })
    #expect(h.state.sayIt == SayItCard(source: "", isWorking: true))

    h.micSTT.send(.partial("Hola, ¿qué tal?"), run: 1)
    #expect(await eventually { h.state.sayIt?.source == "Hola, ¿qué tal?" })
    #expect(h.state.sayIt?.isWorking == true)

    // The provider delivers its final commit only once the say-it audio ends.
    await h.session.endSayIt()
    #expect(
      h.state.sayIt
        == SayItCard(
          source: "Hola, ¿qué tal?", translation: "theirs:Hola, ¿qué tal?", isWorking: false))
    #expect(!h.state.lines.contains { $0.original.contains("Hola") })

    // Back to the transcript, in their language.
    #expect(await eventually { h.micSTT.runCount == 3 })
    #expect(h.micSTT.language(run: 2) == english)
    h.micSTT.send(.committed("See you"), run: 2)
    #expect(await eventually { h.state.lines.last?.original == "See you" })
    #expect(h.state.lines.last?.speaker == .me)
  }

  @Test func linesAreBounded() async throws {
    let h = Harness(assistant: nil)
    try await h.session.start()
    for index in 1...(SessionState.maxLines + 5) {
      h.remoteSTT.send(.committed("Sentence \(index)."))
    }
    #expect(await eventually { h.state.lines.last?.original == "Sentence 205." })
    #expect(h.state.lines.count == SessionState.maxLines)
    #expect(h.state.lines.first?.original == "Sentence 6.")
  }

  @Test func latencyMarksAreRecordedPerTurn() async throws {
    let latency = LatencyLog()
    let h = Harness(latency: latency)
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.remoteTurn("How long will it take?")
    #expect(await eventually { h.state.lines.first?.translation != nil })
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    assistant.yield(suggestions("A week"), call: 0)
    #expect(await eventually { !h.state.suggestions.isEmpty })

    let expected: Set<LatencyEvent> = [.committed, .translated, .firstSuggestionToken]
    var keys: Set<LatencyEvent> = []
    let deadline = ContinuousClock.now + .seconds(2)
    while !expected.isSubset(of: keys), ContinuousClock.now < deadline {
      keys = Set(await latency.summary().keys)
      try? await Task.sleep(for: .milliseconds(1))
    }
    #expect(expected.isSubset(of: keys))
  }

  @Test func translationLatencyIsMeasuredPerSentence() async throws {
    let latency = LatencyLog()
    let h = Harness(assistant: nil, latency: latency)
    try await h.session.start()
    // "Hello there." is complete at t0 and stable at t0 + 300 ms, when it is translated.
    h.remoteSTT.send(.partial("Hello there. How are you"))
    #expect(await eventually { h.state.pendingRemoteText == "Hello there. How are you" })
    h.clock.advance(by: .milliseconds(300))
    #expect(await eventually { h.state.lines.first?.translation != nil })
    // The commit flushes the rest. It adds no words, so its last word arrived with the
    // partial (t0), and it is translated at t0 + 300 ms too.
    h.remoteSTT.send(.committed("Hello there. How are you?"))
    #expect(await eventually { h.state.lines.count == 2 && h.state.lines[1].translation != nil })

    var stat: LatencyStat?
    let deadline = ContinuousClock.now + .seconds(2)
    while stat?.count != 2, ContinuousClock.now < deadline {
      stat = await latency.summary()[.translated]
      try? await Task.sleep(for: .milliseconds(1))
    }
    #expect(stat == LatencyStat(p50: .milliseconds(300), p90: .milliseconds(300), count: 2))
  }

  @Test func pauseFlushedTextIsTimedFromItsLastWord() async throws {
    let latency = LatencyLog()
    let h = Harness(assistant: nil, latency: latency)
    try await h.session.start()
    // The words arrive at t0; the pause flushes them at t0 + 700 ms, when they are translated.
    await h.speak()
    h.remoteSTT.send(.partial("How are you"))
    #expect(await eventually { h.state.pendingRemoteText == "How are you" })
    await h.beQuiet(steps: 7)
    #expect(await eventually { h.state.lines.first?.translation != nil })
    let stat = await waitForStat(.translated, count: 1, in: latency)
    #expect(stat == LatencyStat(p50: .milliseconds(700), p90: .milliseconds(700), count: 1))
  }

  @Test func wordsACommitAddsAreTimedFromTheCommit() async throws {
    let latency = LatencyLog()
    let h = Harness(assistant: nil, latency: latency)
    try await h.session.start()
    h.remoteSTT.send(.partial("Hello there"))
    #expect(await eventually { h.state.pendingRemoteText == "Hello there" })
    h.clock.advance(by: .milliseconds(300))
    h.remoteSTT.send(.committed("Hello there, my friend."))
    #expect(await eventually { h.state.lines.first?.translation != nil })
    let stat = await waitForStat(.translated, count: 1, in: latency)
    #expect(stat == LatencyStat(p50: .zero, p90: .zero, count: 1))
  }

  @Test func suggestionLatencyIsTimedFromTheRequest() async throws {
    let latency = LatencyLog()
    let h = Harness(latency: latency)
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.state.lines = [line(.remote, "Where do we start?")]
    // The press is the start; the first result comes 400 ms later.
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    h.clock.advance(by: .milliseconds(400))
    assistant.yield(suggestions("Here"), call: 0)
    #expect(await eventually { !h.state.suggestions.isEmpty })
    // Later results of the same request don't add samples.
    h.clock.advance(by: .milliseconds(300))
    assistant.yield(suggestions("Here", "There"), call: 0)
    #expect(await eventually { h.state.suggestions.count == 2 })
    let stat = await waitForStat(.firstSuggestionToken, count: 1, in: latency)
    #expect(stat == LatencyStat(p50: .milliseconds(400), p90: .milliseconds(400), count: 1))
  }

  @Test func aSupersededRequestIsNotTimed() async throws {
    let latency = LatencyLog()
    let h = Harness(latency: latency)
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.state.lines = [line(.remote, "Where do we start?")]
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 1 })
    h.session.requestSuggestions()
    #expect(await eventually { assistant.callCount == 2 })
    // The first request's late result is dropped and not timed.
    assistant.yield(suggestions("Stale"), call: 0)
    await settle()
    #expect(await latency.summary()[.firstSuggestionToken] == nil)
    assistant.yield(suggestions("Soon"), call: 1)
    #expect(await waitForStat(.firstSuggestionToken, count: 1, in: latency) != nil)
  }

  @Test func aCoughAfterTheTurnEndedDoesNotMoveThatTurnsSpeechEnd() async throws {
    let latency = LatencyLog()
    let h = Harness(latency: latency)
    try await h.session.start()
    await h.speak()
    h.remoteSTT.send(.partial("Where do we start"))
    #expect(await eventually { h.state.pendingRemoteText == "Where do we start" })
    await h.beQuiet(steps: 15)
    #expect(await eventually { h.remoteLines == ["Where do we start"] })
    // The provider's late commit belongs to the turn that ended. Speech ended at t0 + 100 ms;
    // the commit came at the turn end, t0 + 1.5 s.
    h.remoteSTT.send(.committed("Where do we start?"))
    let first = LatencyStat(p50: .milliseconds(1400), p90: .milliseconds(1400), count: 1)
    #expect(await waitForStat(.committed, toBe: first, in: latency) == first)
    // A cough and a pause after the turn ended, with no words.
    await h.speak()
    await h.beQuiet(steps: 7)
    await settle()
    #expect(await latency.summary()[.committed] == first)
  }

  @Test func providerTurnEndsBeforeThePauseAreTimedFromTheAudio() async throws {
    let latency = LatencyLog()
    let h = Harness(latency: latency)
    try await h.session.start()
    // Turn 1: speech ends at t0 + 100 ms; the provider commits and ends the turn at t0 +
    // 300 ms, before the audio pause (t0 + 700 ms), which still belongs to turn 1.
    await h.speak()
    await h.beQuiet(steps: 3)
    h.remoteTurn("Hello there.")
    #expect(await eventually { h.remoteLines == ["Hello there."] })
    await h.beQuiet(steps: 4)
    let first = LatencyStat(p50: .milliseconds(200), p90: .milliseconds(200), count: 1)
    #expect(await waitForStat(.committed, toBe: first, in: latency) == first)

    // Long quiet, then turn 2 the same way: speech ends at t1 + 100 ms, commit at t1 + 200 ms.
    // It is timed from its own speech end, never from turn 1's.
    await h.beQuiet(steps: 20)
    await h.speak()
    await h.beQuiet(steps: 2)
    h.remoteTurn("Second one.")
    #expect(await eventually { h.remoteLines.count == 2 })
    await h.beQuiet(steps: 5)
    let both = LatencyStat(p50: .milliseconds(150), p90: .milliseconds(200), count: 2)
    #expect(await waitForStat(.committed, toBe: both, in: latency) == both)
  }

  @Test func aBreathBeforeAProviderTurnEndDoesNotMoveItsSpeechEnd() async throws {
    let latency = LatencyLog()
    let h = Harness(latency: latency)
    try await h.session.start()
    // Speech ends at t0 + 100 ms; the pause at t0 + 700 ms flushes the words.
    await h.speak()
    h.remoteSTT.send(.partial("Where do we start"))
    #expect(await eventually { h.state.pendingRemoteText == "Where do we start" })
    await h.beQuiet(steps: 7)
    #expect(await eventually { h.remoteLines == ["Where do we start"] })
    // A breath, then the provider commits and ends the turn (same words) before the breath's
    // pause: the commit is timed from the speech end, not from the breath.
    await h.speak()
    await h.beQuiet(steps: 2)
    h.remoteSTT.send(.committed("Where do we start?"))
    h.remoteSTT.send(.turnEnded)
    let committed = LatencyStat(p50: .milliseconds(800), p90: .milliseconds(800), count: 1)
    #expect(await waitForStat(.committed, toBe: committed, in: latency) == committed)
    // The breath's own pause comes after the turn ended and moves nothing.
    await h.beQuiet(steps: 5)
    await settle()
    #expect(await latency.summary()[.committed] == committed)
  }

  @Test func aLateCommitAfterATurnIsTimedFromItsOwnPause() async throws {
    // A provider with no partials (like Apple's) commits after the detector's turn end.
    let latency = LatencyLog()
    let h = Harness(latency: latency)
    try await h.session.start()
    for (index, text) in ["Where are you?", "And you?"].enumerated() {
      // Speech ends 100 ms after it starts; the commit comes at the turn end, 1.5 s later.
      await h.speak()
      await h.beQuiet(steps: 15)
      h.remoteSTT.send(.committed(text))
      #expect(await eventually { h.remoteLines.count == index + 1 })
    }
    let both = LatencyStat(p50: .milliseconds(1400), p90: .milliseconds(1400), count: 2)
    #expect(await waitForStat(.committed, toBe: both, in: latency) == both)
  }
}

/// Polls the latency summary until `event` is `expected` (or 2 s pass), for marks that a later
/// pause may still move.
private func waitForStat(_ event: LatencyEvent, toBe expected: LatencyStat, in latency: LatencyLog)
  async -> LatencyStat?
{
  var stat: LatencyStat?
  let deadline = ContinuousClock.now + .seconds(2)
  while stat != expected, ContinuousClock.now < deadline {
    stat = await latency.summary()[event]
    try? await Task.sleep(for: .milliseconds(1))
  }
  return stat
}

/// Polls the latency summary until `event` has `count` samples (or 2 s pass).
private func waitForStat(_ event: LatencyEvent, count: Int, in latency: LatencyLog) async
  -> LatencyStat?
{
  var stat: LatencyStat?
  let deadline = ContinuousClock.now + .seconds(2)
  while stat?.count != count, ContinuousClock.now < deadline {
    stat = await latency.summary()[event]
    try? await Task.sleep(for: .milliseconds(1))
  }
  return stat
}
