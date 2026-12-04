import Foundation

/// A text-frame WebSocket. Abstracted so the realtime provider can be tested without a network.
///
/// Contract:
/// - `connect` returns only once the handshake succeeded (and throws if it failed).
/// - `send` and `receive` may run concurrently with each other.
/// - `close` makes a pending and every later `receive()` / `send(_:)` throw. The provider relies
///   on this to tear a connection down, because an async `receive()` doesn't end on Task
///   cancellation.
public protocol WebSocketTransport: Sendable {
  func connect(_ request: URLRequest) async throws
  func send(_ text: String) async throws
  func receive() async throws -> String
  func close() async
}

public enum WebSocketTransportError: Error, Equatable {
  /// `send`/`receive` before `connect` or after `close`.
  case notConnected
  /// The WebSocket handshake didn't complete in time.
  case handshakeTimedOut
  /// The server refused the upgrade with this HTTP status (for example 401 or 403 for a bad key).
  case handshakeRejected(status: Int)
}

/// `URLSessionWebSocketTask` behind `WebSocketTransport`. One instance per connection.
/// Uses an ephemeral session, so nothing (cookies, cache) is written to disk.
///
/// Silence is normal on a call, so the socket may receive nothing for minutes. URLSession's
/// default 60 s request timeout would then fail `receive()` and force a reconnect that loses
/// speech onsets. So the session and request timeouts are set to `idleTimeout` (24 h), and a
/// keepalive ping goes out every `keepaliveInterval` (20 s); a failed ping cancels the socket so
/// `receive()` fails and the provider reconnects. The handshake is raced against
/// `handshakeTimeout` (10 s) so a hung connect can't block `start` or a reconnect.
public actor URLSessionWebSocketTransport: WebSocketTransport {
  static let idleTimeout: TimeInterval = 24 * 60 * 60

  private let handshakeTimeout: Duration
  private let keepaliveInterval: Duration
  private var session: URLSession?
  private var task: URLSessionWebSocketTask?
  private var keepalive: Task<Void, Never>?
  /// The first server frame, read during `connect` to prove the upgrade worked.
  private var firstMessage: String?

  public init() {
    self.init(handshakeTimeout: .seconds(10), keepaliveInterval: .seconds(20))
  }

  init(handshakeTimeout: Duration, keepaliveInterval: Duration) {
    self.handshakeTimeout = handshakeTimeout
    self.keepaliveInterval = keepaliveInterval
  }

  /// The ephemeral configuration with the idle timeouts raised.
  static func makeConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = idleTimeout
    configuration.timeoutIntervalForResource = idleTimeout
    return configuration
  }

  /// `request` with its own timeout raised to match the session's.
  static func prepare(_ request: URLRequest) -> URLRequest {
    var request = request
    request.timeoutInterval = idleTimeout
    return request
  }

  public func connect(_ request: URLRequest) async throws {
    let session = URLSession(configuration: Self.makeConfiguration())
    let task = session.webSocketTask(with: Self.prepare(request))
    self.session = session
    self.task = task
    task.resume()
    // `resume()` returns before the handshake. The first server frame proves the upgrade worked,
    // so a dead network or a rejected upgrade fails here instead of on the first receive.
    // (A ping round trip can't be used: the ElevenLabs server doesn't answer pings.)
    do {
      firstMessage = try await Self.firstMessage(task, timeout: handshakeTimeout)
    } catch {
      let status = (task.response as? HTTPURLResponse)?.statusCode
      close()
      if let status, status != 101 {
        throw WebSocketTransportError.handshakeRejected(status: status)
      }
      throw error
    }
    startKeepalive()
  }

  public func send(_ text: String) async throws {
    guard let task else { throw WebSocketTransportError.notConnected }
    try await task.send(.string(text))
  }

  public func receive() async throws -> String {
    guard let task else { throw WebSocketTransportError.notConnected }
    if let message = firstMessage {
      firstMessage = nil
      return message
    }
    switch try await task.receive() {
    case .string(let text): return text
    case .data(let data): return String(decoding: data, as: UTF8.self)
    @unknown default: return ""
    }
  }

  public func close() {
    keepalive?.cancel()
    keepalive = nil
    task?.cancel(with: .normalClosure, reason: nil)
    task = nil
    firstMessage = nil
    session?.invalidateAndCancel()
    session = nil
  }

  /// Waits for the first server frame, failing after `timeout`. On failure the task is
  /// cancelled, which also completes the pending receive so nothing leaks.
  static func firstMessage(_ task: URLSessionWebSocketTask, timeout: Duration) async throws
    -> String
  {
    try await withThrowingTaskGroup(of: String?.self) { group in
      group.addTask {
        switch try await task.receive() {
        case .string(let text): return text
        case .data(let data): return String(decoding: data, as: UTF8.self)
        @unknown default: return ""
        }
      }
      group.addTask {
        try await Task.sleep(for: timeout)
        throw WebSocketTransportError.handshakeTimedOut
      }
      do {
        let message = try await group.next() ?? nil
        group.cancelAll()
        return message ?? ""
      } catch {
        task.cancel(with: .goingAway, reason: nil)
        group.cancelAll()
        throw error
      }
    }
  }

  private func startKeepalive() {
    keepalive?.cancel()
    let interval = keepaliveInterval
    keepalive = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: interval)
        guard !Task.isCancelled, let self else { return }
        await self.sendKeepalivePing()
      }
    }
  }

  private func sendKeepalivePing() {
    guard let task else { return }
    task.sendPing { error in
      // A dead socket: cancelling fails the pending receive, so the provider reconnects.
      if error != nil { task.cancel(with: .goingAway, reason: nil) }
    }
  }
}
