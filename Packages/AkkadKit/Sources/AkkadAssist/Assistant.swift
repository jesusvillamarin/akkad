import AkkadCore
import Foundation

/// Suggests replies (and explains hard terms) for the other person's latest turn.
///
/// `suggest` returns a stream of cumulative `AssistResult`s: a new value each time another
/// suggestion's text, a suggestion or a term finishes streaming, so the first reply shows
/// before the whole answer is done. The last suggestion of a value may still lack its
/// translation (`""`); a later value completes it. The stream buffers only the newest value (each value contains all earlier ones), so a
/// slow reader never falls behind.
///
/// Each call cancels the previous one: its HTTP request is cancelled and its stream finishes.
/// The old stream may still hand out the one value it had buffered but unread when the new
/// call came in; nothing produced after the new call reaches it.
///
/// Endings:
/// - Success: the stream finishes after the last value.
/// - Refusal: one empty `AssistResult()` is yielded, so the UI clears anything shown from the
///   refused answer, then the stream finishes. `lastFailure` is `.refused`.
/// - Any other failure (HTTP, API error, network, cut-off): the stream finishes without a
///   further value and `lastFailure` tells why. Suggestions already yielded stay valid (the
///   last one may lack its translation).
/// - Cancellation (a newer `suggest`, or the consumer leaving) is not a failure.
public actor Assistant {
  typealias TextStream =
    @Sendable ([SystemBlock], [ChatMessage], JSONSchema?) -> AsyncThrowingStream<String, Error>

  /// Why the latest `suggest` failed, or `nil`. Reset at each `suggest`; set before that
  /// call's stream finishes. `.http(status: 401 or 403, ...)` means a bad or unauthorized key;
  /// `.http(status: 429/529, ...)`, `.stream(type: "overloaded_error", ...)` and `.network`
  /// are transient.
  public private(set) var lastFailure: ClaudeError?

  private let pair: LanguagePair
  private let textStream: TextStream
  private let warm: @Sendable () async -> Void
  private var current:
    (task: Task<Void, Never>, continuation: AsyncStream<AssistResult>.Continuation)?
  /// Identifies the latest `suggest`, so a superseded task can't set `lastFailure`.
  private var generation = 0

  public init(client: ClaudeClient, pair: LanguagePair) {
    self.init(
      pair: pair, warm: { await client.warmUp() },
      textStream: { client.streamText(system: $0, messages: $1, schema: $2) })
  }

  /// Tests inject the text stream.
  init(
    pair: LanguagePair, warm: @escaping @Sendable () async -> Void = {},
    textStream: @escaping TextStream
  ) {
    self.pair = pair
    self.warm = warm
    self.textStream = textStream
  }

  /// Warms the connection to the API (no transcript is sent; never fails), so the first
  /// suggestion request of a session starts faster.
  public func warmUp() async {
    await warm()
  }

  public func suggest(context: ConversationContext, latestRemoteTurn: String)
    -> AsyncStream<AssistResult>
  {
    if let current {
      current.task.cancel()
      current.continuation.finish()
    }
    generation += 1
    lastFailure = nil

    let (results, continuation) = AsyncStream<AssistResult>.makeStream(
      bufferingPolicy: .bufferingNewest(1))
    let text = textStream(
      AssistRequestBuilder.system,
      AssistRequestBuilder.messages(
        pair: pair, context: context, latestRemoteTurn: latestRemoteTurn),
      AssistRequestBuilder.schema)

    let generation = self.generation
    let task = Task.detached { [self] in
      var parser = PartialAssistParser()
      do {
        for try await chunk in text {
          try Task.checkCancellation()
          if let result = parser.append(chunk) { continuation.yield(result) }
        }
        try Task.checkCancellation()
        if let result = parser.finish() { continuation.yield(result) }
      } catch {
        if !Task.isCancelled, !(error is CancellationError) {
          let failure =
            (error as? ClaudeError) ?? .network(code: (error as? URLError)?.code.rawValue)
          await record(failure, generation: generation)
          if failure == .refused { continuation.yield(AssistResult()) }
        }
      }
      continuation.finish()
    }
    continuation.onTermination = { _ in task.cancel() }
    current = (task, continuation)
    return results
  }

  private func record(_ failure: ClaudeError, generation: Int) {
    guard generation == self.generation else { return }
    lastFailure = failure
  }
}
