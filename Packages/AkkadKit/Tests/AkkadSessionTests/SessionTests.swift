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
      while counters.withLock({ $0.stops }) == stopsAtStart {
        try? await Task.sleep(for: .milliseconds(1))
      }
      throw CancellationError()
    }
    while !isGateOpen.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(1)) }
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

  init(commitsWhenAudioEnds: Bool = false, failingStarts: Set<Int> = [], gated: Bool = false) {
    self.commitsWhenAudioEnds = commitsWhenAudioEnds
    self.failingStarts = failingStarts
    isGateOpen = Mutex(!gated)
  }

  func openGate() { isGateOpen.withLock { $0 = true } }

  func start(language: Locale.Language, audio: AsyncStream<AudioChunk>) async throws
    -> AsyncStream<SpeechEvent>
  {
    let attempt = starts.withLock { count in
      defer { count += 1 }
      return count
    }
    while !isGateOpen.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(1)) }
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
    var transcript: [Segment]
    var latestRemoteTurn: String
    var continuation: AsyncStream<AssistResult>.Continuation
  }

  private let calls = Mutex<[Call]>([])
  private let failure = Mutex<ClaudeError?>(nil)

  func suggest(transcript: [Segment], latestRemoteTurn: String) async -> AsyncStream<AssistResult> {
    let (stream, continuation) = AsyncStream.makeStream(
      of: AssistResult.self, bufferingPolicy: .bufferingNewest(1))
    calls.withLock {
      $0.append(
        Call(
          transcript: transcript, latestRemoteTurn: latestRemoteTurn, continuation: continuation))
    }
    return stream
  }

  var lastFailure: ClaudeError? {
    get async { failure.withLock { $0 } }
  }

  func setFailure(_ value: ClaudeError?) { failure.withLock { $0 = value } }
  var callCount: Int { calls.withLock { $0.count } }
  // Out-of-range calls read as empty, so a failed count check doesn't crash the run.
  func turnText(call: Int) -> String { self.call(call)?.latestRemoteTurn ?? "" }
  func transcript(call: Int) -> [String] { self.call(call)?.transcript.map(\.text) ?? [] }
  func yield(_ result: AssistResult, call: Int) { _ = self.call(call)?.continuation.yield(result) }
  func finish(call: Int) { self.call(call)?.continuation.finish() }

  private func call(_ index: Int) -> Call? {
    calls.withLock { $0.indices.contains(index) ? $0[index] : nil }
  }
}

// MARK: - Harness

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
      latency: latency, state: state, clock: clock.sessionClock)
  }

  func loudChunk() -> AudioChunk {
    AudioChunk(samples: [Int16](repeating: 8000, count: 1600), sampleRate: 16_000, time: clock.now)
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

  @Test func providerTurnEndAsksTheAssistantOnceWithTheTurnText() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    await h.speak()

    h.remoteSTT.send(.partial("We need to refactor the onboarding. Can you"))
    h.remoteSTT.send(.committed("We need to refactor the onboarding. Can you help?"))
    h.remoteSTT.send(.turnEnded)
    #expect(await eventually { assistant.callCount == 1 })
    #expect(
      assistant.turnText(call: 0) == "We need to refactor the onboarding. Can you help?")

    // The pause detector's own end of turn (1.5 s of padded silence) comes later: no 2nd call.
    await h.beQuiet(steps: 16)
    await settle()
    #expect(assistant.callCount == 1)
  }

  @Test func silenceEndsTheTurnWhenTheProviderDoesNot() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    await h.speak()
    h.remoteSTT.send(.partial("Where do we start"))
    #expect(await eventually { h.state.pendingRemoteText == "Where do we start" })

    // The capture goes quiet; padding feeds the detector: pause at 700 ms, turn end at 1.5 s.
    await h.beQuiet(steps: 7)
    #expect(await eventually { h.remoteLines == ["Where do we start"] })
    #expect(assistant.callCount == 0)
    await h.beQuiet(steps: 8)
    #expect(await eventually { assistant.callCount == 1 })
    #expect(assistant.turnText(call: 0) == "Where do we start")

    // The provider's late commit (punctuated, a word longer) and turn end belong to the
    // turn that already ended: the extra word is shown, but no second suggestion request.
    h.remoteSTT.send(.committed("Where do we start now?"))
    h.remoteSTT.send(.turnEnded)
    #expect(await eventually { h.remoteLines == ["Where do we start", "now?"] })
    await settle()
    #expect(assistant.callCount == 1)
  }

  @Test func speechAfterASilentTurnEndStartsTheNextTurn() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    await h.speak()
    h.remoteSTT.send(.partial("Where do we start"))
    #expect(await eventually { h.state.pendingRemoteText == "Where do we start" })
    await h.beQuiet(steps: 15)
    #expect(await eventually { assistant.callCount == 1 })

    // The speaker goes on with the same (still uncommitted) utterance.
    await h.speak()
    h.remoteSTT.send(.committed("Where do we start and when?"))
    h.remoteSTT.send(.turnEnded)
    #expect(await eventually { assistant.callCount == 2 })
    #expect(assistant.turnText(call: 1) == "and when?")
  }

  @Test func aLateCommitAfterASilentTurnEndAsksAtOnce() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    // A provider with no partials and no turn signal (like Apple's) commits after the
    // detector already saw the end of the turn.
    await h.speak()
    await h.beQuiet(steps: 15)
    await settle()
    #expect(assistant.callCount == 0)

    h.remoteSTT.send(.committed("Where are you?"))
    #expect(await eventually { assistant.callCount == 1 })
    #expect(assistant.turnText(call: 0) == "Where are you?")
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

  @Test func paddingMatchesWallClockTimeOnTheLiveClock() async throws {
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

  @Test func micSTTFailureTurnsTheMicLaneOff() async throws {
    let h = Harness(micSTT: FakeSTT(commitsWhenAudioEnds: true, failingStarts: [0]))
    try await h.session.start()
    #expect(await eventually { !h.state.isMicAvailable })
    #expect(h.state.status == .listening)
    await h.session.beginSayIt()
    #expect(h.state.sayIt == nil)

    // The remote lane is unaffected.
    h.remoteSTT.send(.committed("Still here."))
    #expect(await eventually { h.remoteLines == ["Still here."] })
    #expect(await eventually { h.mic.stopCount >= 1 })  // The microphone is turned off.
  }

  @Test func sayItSTTFailureEndsTheCardCleanly() async throws {
    let h = Harness(micSTT: FakeSTT(commitsWhenAudioEnds: true, failingStarts: [1]))
    try await h.session.start()
    #expect(await eventually { h.micSTT.runCount == 1 })
    await h.session.beginSayIt()
    #expect(await eventually { h.micSTT.startCount == 2 })
    #expect(await eventually { h.state.sayIt == nil && !h.state.isMicAvailable })
    await h.session.endSayIt()
    #expect(h.state.sayIt == nil)
    #expect(h.micSTT.startCount == 2)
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

  @Test func transcriptionEndingStopsTheSessionAndAllowsARestart() async throws {
    let h = Harness()
    try await h.session.start()
    h.remoteSTT.send(.partial("Last words"))
    #expect(await eventually { h.state.pendingRemoteText == "Last words" })
    h.remoteSTT.finish(run: 0)
    #expect(await eventually { h.state.status == .error("Transcription stopped") })
    #expect(h.remoteLines == ["Last words"])
    #expect(!h.remote.isRunning)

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
      committed = await latency.summary()[.committed]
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

  @Test func onlyTheLatestTurnsSuggestionsAreShown() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()

    h.remoteTurn("First question?")
    #expect(await eventually { assistant.callCount == 1 })
    assistant.yield(suggestions("Answer one"), call: 0)
    #expect(await eventually { h.state.suggestions.map(\.text) == ["Answer one"] })

    h.remoteTurn("Second question?")
    #expect(await eventually { assistant.callCount == 2 })
    #expect(await eventually { h.state.suggestions.isEmpty && h.state.terms.isEmpty })
    #expect(assistant.turnText(call: 1) == "Second question?")
    #expect(assistant.transcript(call: 1) == ["First question?"])

    assistant.yield(suggestions("Stale one", "Stale two"), call: 0)
    await settle()
    #expect(h.state.suggestions.isEmpty)

    assistant.yield(suggestions("Answer two"), call: 1)
    #expect(await eventually { h.state.suggestions.map(\.text) == ["Answer two"] })
    #expect(h.state.terms.map(\.term) == ["Answer two"])

    assistant.yield(suggestions("Stale three"), call: 0)
    assistant.finish(call: 0)
    await settle()
    #expect(h.state.suggestions.map(\.text) == ["Answer two"])
  }

  @Test func assistantFailureShowsANotice() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()

    assistant.setFailure(.http(status: 401, type: "authentication_error", message: nil))
    h.remoteTurn("Hello?")
    #expect(await eventually { assistant.callCount == 1 })
    assistant.finish(call: 0)
    #expect(await eventually { h.state.assistantNotice == "Check your Anthropic key" })

    assistant.setFailure(nil)
    h.remoteTurn("Are you there?")
    #expect(await eventually { assistant.callCount == 2 })
    #expect(await eventually { h.state.assistantNotice == nil })
    assistant.setFailure(.network(code: nil))
    assistant.finish(call: 1)
    #expect(await eventually { h.state.assistantNotice == "Assistant busy, try again" })
  }

  @Test func refusalClearsSuggestions() async throws {
    let h = Harness()
    let assistant = try #require(h.assistant)
    try await h.session.start()
    h.remoteTurn("Tell me something.")
    #expect(await eventually { assistant.callCount == 1 })
    assistant.yield(suggestions("Sure"), call: 0)
    #expect(await eventually { !h.state.suggestions.isEmpty })

    assistant.setFailure(.refused)
    assistant.yield(AssistResult(), call: 0)
    assistant.finish(call: 0)
    #expect(await eventually { h.state.suggestions.isEmpty && h.state.terms.isEmpty })
    await settle()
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
          id: h.state.lines.last!.id, speaker: .me, original: "Sounds good", translation: nil))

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
}
