import AkkadAudio
import Foundation

public enum ElevenLabsRealtimeError: Error, Equatable {
  /// No API key was configured.
  case missingAPIKey
}

/// Cloud speech-to-text with ElevenLabs Scribe realtime (`scribe_v3_live`, turn prediction).
/// Wire format: see `ElevenLabsMessages.swift`.
///
/// Events: `.partial` (trimmed, duplicates dropped), `.committed(text)` followed by `.turnEnded`
/// for each server commit (an empty commit yields only `.turnEnded`, plus `.partial("")` when
/// a partial was showing), `.connectionLost` / `.reconnected` around a reconnect.
///
/// Latency choices:
/// - Audio goes out in 50 ms batches (800 samples at 16 kHz): five ~10 ms tap chunks per
///   WebSocket message. That adds at most 50 ms before the server hears a sample, while
///   avoiding 100 tiny frames a second.
/// - `start` waits for the WebSocket handshake once, so a dead network or a rejected upgrade
///   throws there (the caller can fall back to on-device speech). If the server accepts the
///   upgrade and reports a bad key as an `auth_error` message instead, `start` succeeds and
///   the stream finishes without events (verify which one ElevenLabs does).
///
/// Audio must be 16 kHz mono (`audio_format=pcm_16000`); chunks at any other rate are dropped.
///
/// Reconnect: when a send or receive fails, or the server reports a recoverable error, the
/// provider emits `.connectionLost` once, then reconnects with exponential backoff 0.5 s, 1 s,
/// 2 s, 4 s, 8 s, 8 s ... and emits `.reconnected`. Audio that arrives while disconnected is
/// dropped (replaying a stale backlog would only add delay), and a partial the dropped session
/// never committed is not committed by the provider: the next session starts fresh.
/// A "consecutive failure" is a reconnect attempt made since the last healthy server message
/// (`session_started` or a transcript). After `maxReconnects` such attempts without a healthy
/// message, or on a fatal server error (`auth_error`, `quota_exceeded`, `unaccepted_terms`,
/// `invalid_request`, `input_error`, `chunk_size_exceeded`), the event stream finishes.
/// `SpeechEvent` has no error case; a finished stream tells the session the lane stopped.
///
/// End of audio: if a partial is showing, the provider sends a final `commit: true` and waits
/// up to `finalCommitTimeout` (2 s) for the commit before finishing; otherwise it finishes at
/// once. Dropping the returned stream closes the socket.
///
/// The API key travels only in the `xi-api-key` header; it is never logged or put in errors.
public final class ElevenLabsRealtimeProvider: SpeechToTextProvider {
  /// Samples per outgoing audio message: 50 ms at 16 kHz.
  static let batchSamples = 800

  private let apiKey: String
  private let makeTransport: @Sendable () -> any WebSocketTransport
  private let maxReconnects: Int
  private let sleep: @Sendable (Duration) async throws -> Void
  private let finalCommitTimeout: Duration

  public convenience init(
    apiKey: String,
    transport: @escaping @Sendable () -> any WebSocketTransport = URLSessionWebSocketTransport.init,
    maxReconnects: Int = 5
  ) {
    self.init(
      apiKey: apiKey, transport: transport, maxReconnects: maxReconnects,
      sleep: { try await Task.sleep(for: $0) }, finalCommitTimeout: .seconds(2))
  }

  /// `sleep` paces reconnect backoff (tests pass one that returns at once and records the
  /// delays). `finalCommitTimeout` bounds the wait for the last commit when the audio ends.
  init(
    apiKey: String,
    transport: @escaping @Sendable () -> any WebSocketTransport,
    maxReconnects: Int,
    sleep: @escaping @Sendable (Duration) async throws -> Void,
    finalCommitTimeout: Duration
  ) {
    self.apiKey = apiKey
    self.makeTransport = transport
    self.maxReconnects = max(0, maxReconnects)
    self.sleep = sleep
    self.finalCommitTimeout = finalCommitTimeout
  }

  /// Reconnect delay for the `attempt`-th consecutive attempt (1-based): 0.5 s doubling to 8 s.
  static func backoff(attempt: Int) -> Duration {
    min(.milliseconds(500) * (1 << min(max(attempt - 1, 0), 5)), .seconds(8))
  }

  public func start(language: Locale.Language, audio: AsyncStream<AudioChunk>) async throws
    -> AsyncStream<SpeechEvent>
  {
    guard !apiKey.isEmpty else { throw ElevenLabsRealtimeError.missingAPIKey }
    let request = ElevenLabsRealtimeConfig.request(apiKey: apiKey, language: language)

    let first = makeTransport()
    do {
      try await first.connect(request)
    } catch {
      await first.close()
      throw error
    }

    let (events, continuation) = AsyncStream<SpeechEvent>.makeStream()
    let lane = ElevenLabsLane(
      request: request, transport: first, makeTransport: makeTransport,
      maxReconnects: maxReconnects, sleep: sleep, finalCommitTimeout: finalCommitTimeout,
      continuation: continuation)

    let receiveTask = Task { await Self.receiveLoop(lane) }
    let sendTask = Task { await Self.sendLoop(lane, audio: audio) }

    continuation.onTermination = { _ in
      // Normal end, fatal error, give-up, or the consumer leaving: stop both loops and close
      // the socket (closing is what ends a pending receive).
      receiveTask.cancel()
      sendTask.cancel()
      Task { await lane.finish() }
    }
    return events
  }

  /// Owns reconnection: the only place that calls `lane.reconnect()`. Runs until the lane
  /// finishes. A connection the send loop lost (state `.disconnected`) is reconnected here
  /// too, even when no receive was pending at the moment the send failed.
  private static func receiveLoop(_ lane: ElevenLabsLane) async {
    while true {
      switch await lane.receiveState() {
      case .finished:
        return
      case .disconnected:
        guard await lane.reconnect() else { return }
      case .connected(let transport, let generation):
        let outcome: ElevenLabsLane.ReceiveOutcome
        do {
          let text = try await transport.receive()
          outcome = await lane.handle(text, generation: generation)
        } catch {
          outcome = .reconnect
        }
        switch outcome {
        case .proceed:
          continue
        case .stop:
          return
        case .reconnect:
          await lane.connectionLost(generation: generation)
          guard await lane.reconnect() else { return }
        }
      }
    }
  }

  /// Batches audio into 50 ms messages. Never waits on a reconnect: while disconnected it
  /// keeps draining the stream and drops the audio, including any half-built batch.
  private static func sendLoop(_ lane: ElevenLabsLane, audio: AsyncStream<AudioChunk>) async {
    var batch: [Int16] = []
    batch.reserveCapacity(batchSamples * 2)
    var batchGeneration: Int?
    for await chunk in audio {
      guard chunk.sampleRate == Double(ElevenLabsRealtimeConfig.sampleRate) else { continue }
      let generation = await lane.connectedGeneration()
      guard let generation else {
        batch.removeAll(keepingCapacity: true)
        batchGeneration = nil
        if await lane.isFinished { return }
        continue
      }
      if batchGeneration != generation {
        batch.removeAll(keepingCapacity: true)
        batchGeneration = generation
      }
      batch.append(contentsOf: chunk.samples)
      if batch.count >= batchSamples {
        let message = ElevenLabsMessages.audioMessage(batch)
        batch.removeAll(keepingCapacity: true)
        await lane.send(message, generation: generation)
      }
    }
    guard !Task.isCancelled else { return }
    await lane.audioDidEnd(remainder: batch)
  }
}

/// Connection state for one `start` call. All event emission goes through here, so a send
/// failure and a receive failure on the same socket produce one `.connectionLost`.
actor ElevenLabsLane {
  enum ReceiveOutcome {
    case proceed
    case reconnect
    case stop
  }

  private enum State {
    case connected
    case disconnected
    case finished
  }

  private let request: URLRequest
  private let makeTransport: @Sendable () -> any WebSocketTransport
  private let maxReconnects: Int
  private let sleep: @Sendable (Duration) async throws -> Void
  private let finalCommitTimeout: Duration
  private let continuation: AsyncStream<SpeechEvent>.Continuation

  private var transport: any WebSocketTransport
  private var generation = 0
  private var state = State.connected
  /// Reconnect attempts since the last healthy server message.
  private var attempts = 0
  /// The partial currently showing; nil or empty when nothing is uncommitted.
  private var lastPartial: String?
  private var audioEnded = false

  init(
    request: URLRequest,
    transport: any WebSocketTransport,
    makeTransport: @escaping @Sendable () -> any WebSocketTransport,
    maxReconnects: Int,
    sleep: @escaping @Sendable (Duration) async throws -> Void,
    finalCommitTimeout: Duration,
    continuation: AsyncStream<SpeechEvent>.Continuation
  ) {
    self.request = request
    self.transport = transport
    self.makeTransport = makeTransport
    self.maxReconnects = maxReconnects
    self.sleep = sleep
    self.finalCommitTimeout = finalCommitTimeout
    self.continuation = continuation
  }

  var isFinished: Bool { state == .finished }

  private var hasPendingPartial: Bool { !(lastPartial ?? "").isEmpty }

  enum ReceiveState {
    case connected(any WebSocketTransport, generation: Int)
    case disconnected
    case finished
  }

  /// What the receive loop should do next: read from the live transport, reconnect, or stop.
  func receiveState() -> ReceiveState {
    switch state {
    case .connected: .connected(transport, generation: generation)
    case .disconnected: .disconnected
    case .finished: .finished
    }
  }

  func connectedGeneration() -> Int? {
    state == .connected ? generation : nil
  }

  /// Sends on the connection `generation`; dropped if that connection is gone.
  func send(_ text: String, generation sendGeneration: Int) async {
    guard state == .connected, sendGeneration == generation else { return }
    let transport = transport
    do {
      try await transport.send(text)
    } catch {
      await connectionLost(generation: sendGeneration)
    }
  }

  func handle(_ text: String, generation receiveGeneration: Int) async -> ReceiveOutcome {
    guard state == .connected, receiveGeneration == generation else {
      return state == .finished ? .stop : .proceed
    }
    let message = ElevenLabsMessages.decode(text)
    if message.isHealthy { attempts = 0 }
    switch message {
    case .partialTranscript(let partial):
      if partial != (lastPartial ?? "") {
        lastPartial = partial
        continuation.yield(.partial(partial))
      }
      return .proceed
    case .committedTranscript(let committed):
      if committed.isEmpty && hasPendingPartial { continuation.yield(.partial("")) }
      lastPartial = nil
      for event in message.speechEvents { continuation.yield(event) }
      if audioEnded {
        await finish()
        return .stop
      }
      return .proceed
    case .fatalError:
      await finish()
      return .stop
    case .recoverableError:
      return .reconnect
    case .sessionStarted, .ignored:
      return .proceed
    }
  }

  /// Marks the connection `lostGeneration` as lost (once) and closes it, which also fails a
  /// pending receive so the receive loop starts reconnecting.
  func connectionLost(generation lostGeneration: Int) async {
    guard state == .connected, lostGeneration == generation else { return }
    state = .disconnected
    lastPartial = nil
    continuation.yield(.connectionLost)
    await transport.close()
  }

  /// Reconnects with backoff. Returns true once connected; false after finishing (budget
  /// exhausted, audio ended, cancelled).
  func reconnect() async -> Bool {
    while state == .disconnected {
      guard !audioEnded, attempts < maxReconnects else {
        await finish()
        return false
      }
      attempts += 1
      do {
        try await sleep(ElevenLabsRealtimeProvider.backoff(attempt: attempts))
      } catch {
        await finish()
        return false
      }
      guard state == .disconnected else { break }

      let candidate = makeTransport()
      do {
        try await candidate.connect(request)
      } catch {
        await candidate.close()
        continue
      }
      guard state == .disconnected else {
        await candidate.close()
        break
      }
      transport = candidate
      generation += 1
      state = .connected
      continuation.yield(.reconnected)
      return true
    }
    return state == .connected
  }

  /// The audio stream finished. Flushes the last segment when a partial is showing and waits
  /// (bounded) for its commit; otherwise finishes now.
  func audioDidEnd(remainder: [Int16]) async {
    audioEnded = true
    guard state == .connected, hasPendingPartial else {
      await finish()
      return
    }
    await send(
      ElevenLabsMessages.audioMessage(remainder, commit: true), generation: generation)
    let timeout = finalCommitTimeout
    Task { [weak self] in
      try? await Task.sleep(for: timeout)
      await self?.finish()
    }
  }

  /// Finishes the event stream and closes the socket. Idempotent.
  func finish() async {
    guard state != .finished else { return }
    state = .finished
    continuation.finish()
    await transport.close()
  }
}
