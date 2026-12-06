import AkkadAudio
import AkkadSpeech
import Foundation
import Synchronization

/// The session's time source: the current instant and periodic ticks. Tests inject a manual
/// clock so nothing depends on real time.
struct SessionClock: Sendable {
  var now: @Sendable () -> ContinuousClock.Instant
  /// A new stream that ticks every `interval`, for one consumer. It stops when the consumer
  /// goes away.
  var ticks: @Sendable (_ interval: Duration) -> AsyncStream<Void>

  static let live = SessionClock(
    now: { ContinuousClock.now },
    ticks: { interval in
      let (stream, continuation) = AsyncStream.makeStream(
        of: Void.self, bufferingPolicy: .bufferingNewest(1))
      let task = Task {
        let clock = ContinuousClock()
        var deadline = clock.now + interval
        while !Task.isCancelled {
          do { try await clock.sleep(until: deadline) } catch { break }
          continuation.yield()
          // Never schedule bursts to catch up after a late wake-up.
          deadline += interval
          if deadline < clock.now { deadline = clock.now + interval }
        }
        continuation.finish()
      }
      continuation.onTermination = { _ in task.cancel() }
      return stream
    })
}

/// A value shared between tasks.
final class Locked<Value: Sendable>: Sendable {
  private let mutex: Mutex<Value>

  init(_ value: Value) { mutex = Mutex(value) }

  func withLock<Result: Sendable>(_ body: (inout Value) -> Result) -> Result {
    mutex.withLock { body(&$0) }
  }
}

/// Where a lane's audio currently goes. The mic lane swaps it to restart its STT (say-it)
/// without stopping the capture or losing audio.
final class AudioSink: Sendable {
  private let target = Locked<AsyncStream<AudioChunk>.Continuation?>(nil)

  func yield(_ chunk: AudioChunk) {
    target.withLock { $0 }?.yield(chunk)
  }

  /// Sends the audio to `continuation` from now on and returns the previous target, which the
  /// caller finishes.
  @discardableResult
  func replace(with continuation: AsyncStream<AudioChunk>.Continuation?)
    -> AsyncStream<AudioChunk>.Continuation?
  {
    target.withLock { current in
      let previous = current
      current = continuation
      return previous
    }
  }
}

enum Lane {
  /// Tick interval of the padding (and of the session).
  static let silenceGap: Duration = .milliseconds(100)
  /// When a lane pads: after the capture has been quiet for MORE than `after`, with silence
  /// chunks of at most `maxChunk` (no huge chunk after a long stall).
  struct Padding: Sendable {
    var after: Duration
    var maxChunk: Duration

    /// The remote lane feeds the pause detector: pad a bit under the tick interval, so a
    /// tick that comes slightly early still pads and the 700 ms / 1.5 s marks land on time.
    /// A tap delivers about every 10 ms, so live audio is never padded.
    static let remote = Padding(after: .milliseconds(90), maxChunk: .milliseconds(250))
    /// The mic tap may deliver one ~100 ms burst at a time, and nothing needs its silence
    /// measured: pad only real gaps, well under ElevenLabs' 15 s idle limit, so zeros are
    /// never spliced between bursts of the user's speech.
    static let mic = Padding(after: .milliseconds(300), maxChunk: .milliseconds(500))
  }
  static let sampleRate = 16_000.0
  /// Same threshold as `PauseDetector`'s default: quieter chunks are silence.
  static let speechThresholdDBFS: Float = -45

  /// Makes a lane's audio continuous. A process tap sends nothing while the call is quiet or
  /// the tap is rebuilding, but the STT provider must keep receiving audio (ElevenLabs closes
  /// the session after 15 s without client messages) and the pause detector needs silence to
  /// measure. So, on each clock tick, when no capture chunk (or padding) came for more than
  /// `padding.after`, one all-zero 16 kHz chunk covering exactly that gap (at most
  /// `padding.maxChunk`) is injected. Padding follows the real elapsed time, so tick jitter
  /// neither shortens nor stretches the silence the detector and the STT see. The gap is
  /// measured from the start, so a capture that never sends audio is padded too. The stream
  /// finishes when the capture stream finishes.
  static func padded(
    _ capture: AsyncStream<AudioChunk>, clock: SessionClock, padding: Padding
  ) -> AsyncStream<AudioChunk> {
    let (output, continuation) = AsyncStream.makeStream(of: AudioChunk.self)
    let lastAudio = Locked(clock.now())
    let ticks = clock.ticks(silenceGap)
    let ticker = Task {
      for await _ in ticks {
        let now = clock.now()
        let gap: Duration? = lastAudio.withLock { last in
          let gap = now - last
          guard gap > padding.after else { return nil }
          last = now
          return min(gap, padding.maxChunk)
        }
        if let gap {
          let count = Int((seconds(gap) * sampleRate).rounded())
          continuation.yield(
            AudioChunk(
              samples: [Int16](repeating: 0, count: count), sampleRate: sampleRate,
              time: now - gap))
        }
      }
    }
    let forwarder = Task {
      for await chunk in capture {
        lastAudio.withLock { $0 = clock.now() }
        continuation.yield(chunk)
      }
      ticker.cancel()
      continuation.finish()
    }
    continuation.onTermination = { _ in
      forwarder.cancel()
      ticker.cancel()
    }
    return output
  }

  /// Feeds the remote lane's (padded) audio to its STT input and to a pause detector. Each
  /// pause event is reported with the instant the last speech chunk ended, so latency is
  /// measured from the real end of speech, not from when the silence was noticed. Finishes
  /// the STT input when the audio ends. Also meters the audio for the orb: `onLevels` gets the
  /// smoothed level and bands when they changed, at most every 50 ms (by `now`). It runs after the audio
  /// went to the STT and the detector, and must not block (the audio never waits on the UI).
  /// `onPause` must not block either: the session hands the events to the main actor through
  /// a stream, so a busy UI delays their handling but never the audio.
  static func pumpRemote(
    _ audio: AsyncStream<AudioChunk>,
    into stt: AsyncStream<AudioChunk>.Continuation,
    now: @Sendable () -> ContinuousClock.Instant,
    onLevels: @Sendable (LaneLevels) -> Void,
    onPause: @Sendable (PauseEvent, ContinuousClock.Instant?) -> Void
  ) async {
    var detector = PauseDetector()
    var levels = LevelPublisher()
    var speechEnd: ContinuousClock.Instant?
    for await chunk in audio {
      stt.yield(chunk)
      if isSpeech(chunk) {
        speechEnd = chunk.time + .nanoseconds(Int64((chunk.durationSeconds * 1e9).rounded()))
      }
      let event = detector.feed(chunk)
      if let value = levels.feed(chunk, now: now()) { onLevels(value) }
      if let event { onPause(event, speechEnd) }
    }
    stt.finish()
  }

  /// Drops a speech stream nobody will read: its provider stops (the stream terminates).
  /// Merely dropping the stream would also end it (an `AsyncStream` that is deinitialized
  /// cancels itself and calls `onTermination`); the cancelled reader makes it explicit.
  static func discard(_ events: AsyncStream<SpeechEvent>) {
    let reader = Task { for await _ in events {} }
    reader.cancel()
  }

  static func isSpeech(_ chunk: AudioChunk) -> Bool {
    guard !chunk.samples.isEmpty else { return false }
    var sum: Double = 0
    for sample in chunk.samples {
      let value = Double(sample) / 32768
      sum += value * value
    }
    let rms = (sum / Double(chunk.samples.count)).squareRoot()
    return rms > 0 && Float(20 * log10(rms)) >= speechThresholdDBFS
  }

  static func seconds(_ duration: Duration) -> Double {
    let parts = duration.components
    return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
  }
}

/// A value produced once, by whichever comes first: the work or an interruption. Later
/// attempts are refused (`resolve` returns false), so their result can be cleaned up.
final class OneShot<Value: Sendable>: Sendable {
  private enum State {
    case pending(CheckedContinuation<Value, Error>?)
    case resolved(Result<Value, Error>)
    case delivered
  }

  private let state = Mutex<State>(.pending(nil))

  func value() async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
      let ready: Result<Value, Error>? = state.withLock { state in
        if case .resolved(let result) = state {
          state = .delivered
          return result
        }
        state = .pending(continuation)
        return nil
      }
      if let ready { continuation.resume(with: ready) }
    }
  }

  @discardableResult
  func resolve(_ result: Result<Value, Error>) -> Bool {
    let (isAccepted, waiter) = state.withLock {
      state -> (Bool, CheckedContinuation<Value, Error>?) in
      guard case .pending(let waiter) = state else { return (false, nil) }
      state = waiter == nil ? .resolved(result) : .delivered
      return (true, waiter)
    }
    waiter?.resume(with: result)
    return isAccepted
  }
}
