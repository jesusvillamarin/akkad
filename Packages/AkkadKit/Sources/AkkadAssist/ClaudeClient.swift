import AkkadCore
import Foundation

/// One block of the top-level `system` prompt.
public struct SystemBlock: Sendable, Equatable {
  public var text: String
  /// Marks the end of the cacheable prefix (`cache_control: {"type": "ephemeral"}`).
  public var cached: Bool

  public init(text: String, cached: Bool = false) {
    self.text = text
    self.cached = cached
  }
}

/// One plain-text conversation message.
public struct ChatMessage: Sendable, Equatable {
  public enum Role: String, Sendable {
    case user
    case assistant
  }

  public var role: Role
  public var text: String

  public init(role: Role, text: String) {
    self.role = role
    self.text = text
  }

  public static func user(_ text: String) -> ChatMessage { ChatMessage(role: .user, text: text) }
}

/// A JSON schema for structured output (`output_config.format`). Every object needs
/// `additionalProperties: false` and `required`.
public struct JSONSchema: Sendable, Equatable {
  public var schema: JSONValue

  public init(_ schema: JSONValue) {
    self.schema = schema
  }
}

/// Errors from `ClaudeClient`. None of them ever contains the API key.
public enum ClaudeError: Error, Equatable, Sendable {
  /// No API key was configured.
  case missingAPIKey
  /// The API answered with a non-2xx status. `type` and `message` come from the API's error
  /// body when it had one.
  case http(status: Int, type: String?, message: String?)
  /// The API sent an `error` event mid-stream (for example `overloaded_error`).
  case stream(type: String, message: String)
  /// `stop_reason == "refusal"`: the model, and any server-side fallback, declined. Text
  /// already streamed is partial and should be discarded.
  case refused
  /// `stop_reason == "max_tokens"`: the output was cut off.
  case maxTokens
  /// The request failed below HTTP (offline, DNS, TLS, timeout...). `code` is the
  /// `URLError.Code` raw value when known.
  case network(code: Int?)
  /// The response was not HTTP.
  case invalidResponse
  /// The stream ended without `message_stop`.
  case incompleteStream
}

/// Minimal streaming client for the Claude Messages API.
///
/// Every request goes to `POST https://api.anthropic.com/v1/messages` with `stream: true` and
/// the client's `output_config.effort` (`low` unless set; `nil` leaves the field out, for
/// models without effort such as Claude Haiku 4.5). Thinking is left at the model's default;
/// on `claude-opus-5-5` it cannot be turned off, so effort is the latency lever.
///
/// Server-side refusal fallbacks (`fallbacks: "default"`, beta
/// `server-side-fallback-2026-07-01`) are sent only for models that document them; see
/// `supportsServerSideFallback`. Claude Haiku 5.5 has none.
///
/// Connections: by default every client uses one shared ephemeral `URLSession`
/// (`defaultSession`: nothing cached or stored on disk, and no cookies kept or sent), so a
/// connection opened by `warmUp()` or an earlier request is reused and a turn's request skips
/// the DNS + TLS setup.
///
/// The API key travels only in the `x-api-key` header. It is never put in URLs, errors or
/// logs, and the client's description and mirror redact it.
public struct ClaudeClient: Sendable {
  public static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
  public static let apiVersion = "2026-10-21"
  public static let fallbackBeta = "server-side-fallback-2026-07-01"
  public static let defaultEffort = Effort.low
  /// Thinking counts against `max_tokens`, so leave room above the short visible output.
  public static let maxTokens = 4_096

  /// The session clients share unless given another one. Ephemeral, and cookies are off: the
  /// API needs none, and a cookie the server sets must not follow later requests.
  public static let defaultSession: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.httpCookieStorage = nil
    return URLSession(configuration: configuration)
  }()

  public let model: String
  /// `nil` sends no `effort` field.
  public let effort: Effort?
  private let apiKey: String
  let session: URLSession

  /// Model ids whose server-side refusal fallback (`fallbacks: "default"`) is documented.
  static let serverSideFallbackModels: Set<String> = [
    "claude-fable-5-2", "claude-fable-5-1", "claude-opus-5-5", "claude-opus-5",
    "claude-sonnet-5-5",
  ]

  /// True for the ids in `serverSideFallbackModels`. Other ids (Haiku, older models, unknown
  /// or proxy names) get no `fallbacks` field and no fallback beta header.
  public static func supportsServerSideFallback(_ model: String) -> Bool {
    serverSideFallbackModels.contains(model)
  }

  public init(
    apiKey: String, model: String, effort: Effort? = ClaudeClient.defaultEffort,
    session: URLSession = ClaudeClient.defaultSession
  ) {
    self.apiKey = apiKey
    self.model = model
    self.effort = effort
    self.session = session
  }

  /// The same client with another effort (`nil` sends none).
  public func with(effort: Effort?) -> ClaudeClient {
    ClaudeClient(apiKey: apiKey, model: model, effort: effort, session: session)
  }

  /// The same key and connection with another model and effort (`nil` sends none).
  public func with(model: String, effort: Effort?) -> ClaudeClient {
    ClaudeClient(apiKey: apiKey, model: model, effort: effort, session: session)
  }

  /// True when `other` sends the same API key, without exposing either key.
  public func usesSameKey(as other: ClaudeClient) -> Bool {
    apiKey == other.apiKey
  }

  /// The exact request body `streamText` sends.
  static func body(
    model: String, effort: Effort? = defaultEffort, system: [SystemBlock],
    messages: [ChatMessage], schema: JSONSchema?
  ) -> Data {
    var outputConfig: [(String, JSONValue)] = []
    if let effort { outputConfig.append(("effort", .string(effort.rawValue))) }
    if let schema {
      outputConfig.append(("format", ["type": "json_schema", "schema": schema.schema]))
    }
    let systemBlocks: [JSONValue] = system.map { block in
      var fields: [(String, JSONValue)] = [("type", "text"), ("text", .string(block.text))]
      if block.cached { fields.append(("cache_control", ["type": "ephemeral"])) }
      return .object(JSONObject(pairs: fields))
    }
    var fields: [(String, JSONValue)] = [
      ("model", .string(model)),
      ("max_tokens", .int(maxTokens)),
      ("stream", true),
      ("system", .array(systemBlocks)),
      (
        "messages",
        .array(
          messages.map { ["role": .string($0.role.rawValue), "content": .string($0.text)] })
      ),
    ]
    if !outputConfig.isEmpty {
      fields.append(("output_config", .object(JSONObject(pairs: outputConfig))))
    }
    if supportsServerSideFallback(model) { fields.append(("fallbacks", "default")) }
    return JSONValue.object(JSONObject(pairs: fields)).data
  }

  func makeRequest(body: Data) -> URLRequest {
    var request = URLRequest(url: Self.endpoint)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    request.setValue("text/event-stream", forHTTPHeaderField: "accept")
    request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
    request.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
    if Self.supportsServerSideFallback(model) {
      request.setValue(Self.fallbackBeta, forHTTPHeaderField: "anthropic-beta")
    }
    request.httpBody = body
    return request
  }

  /// Opens (or keeps warm) the HTTPS connection to the API host, so the first real request
  /// doesn't pay for DNS, TCP and TLS. Sends a bare `HEAD` with no key and no body; whatever
  /// the server answers, and any error, is ignored. Call it when a session starts.
  public func warmUp() async {
    var request = URLRequest(url: Self.endpoint)
    request.httpMethod = "HEAD"
    request.timeoutInterval = 10
    _ = try? await session.data(for: request)
  }

  /// Streams the text deltas of one response, in order.
  ///
  /// Only `text_delta`s are yielded; thinking, `fallback` blocks, `ping` and unknown events are
  /// ignored. After a mid-stream server-side fallback the text simply continues (the API keeps
  /// the partial and the fallback model continues from it). The stream throws `ClaudeError`
  /// on HTTP errors, `error` events, refusals, `max_tokens` and network failures
  /// (`.network`). Dropping or cancelling the stream cancels the HTTP request.
  public func streamText(system: [SystemBlock], messages: [ChatMessage], schema: JSONSchema?)
    -> AsyncThrowingStream<String, Error>
  {
    let request = makeRequest(
      body: Self.body(
        model: model, effort: effort, system: system, messages: messages, schema: schema))
    let apiKey = self.apiKey
    let session = self.session
    return AsyncThrowingStream { continuation in
      let task = Task {
        do {
          guard !apiKey.isEmpty else { throw ClaudeError.missingAPIKey }
          try await Self.run(request, session: session, apiKey: apiKey) {
            continuation.yield($0)
          }
          continuation.finish()
        } catch let error as URLError where !Task.isCancelled {
          continuation.finish(throwing: ClaudeError.network(code: error.code.rawValue))
        } catch {
          continuation.finish(throwing: Task.isCancelled ? CancellationError() : error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  private static func run(
    _ request: URLRequest, session: URLSession, apiKey: String,
    yield: (String) -> Void
  ) async throws {
    let (bytes, response) = try await session.bytes(for: request)
    guard let http = response as? HTTPURLResponse else { throw ClaudeError.invalidResponse }
    guard (200..<300).contains(http.statusCode) else {
      var body = Data()
      for try await byte in bytes {
        body.append(byte)
        if body.count >= 65_536 { break }
      }
      let detail = try? JSONDecoder().decode(ErrorBody.self, from: body)
      throw ClaudeError.http(
        status: http.statusCode, type: detail?.error.type,
        message: detail.map { redact($0.error.message, apiKey: apiKey) })
    }

    var parser = SSEParser()
    var line = Data()
    for try await byte in bytes {
      line.append(byte)
      guard byte == 0x0A else { continue }
      for event in parser.feed(line) {
        if try handle(event, apiKey: apiKey, yield: yield) { return }
      }
      line.removeAll(keepingCapacity: true)
    }
    throw ClaudeError.incompleteStream
  }

  /// Returns `true` at `message_stop`.
  private static func handle(_ event: SSEEvent, apiKey: String, yield: (String) -> Void) throws
    -> Bool
  {
    let data = Data(event.data.utf8)
    switch event.event {
    case "content_block_delta":
      if let delta = try? JSONDecoder().decode(BlockDelta.self, from: data),
        delta.delta.type == "text_delta", let text = delta.delta.text, !text.isEmpty
      {
        yield(text)
      }
    case "message_delta":
      let delta = try? JSONDecoder().decode(MessageDelta.self, from: data)
      switch delta?.delta.stopReason {
      case "refusal": throw ClaudeError.refused
      case "max_tokens": throw ClaudeError.maxTokens
      default: break
      }
    case "message_stop":
      return true
    case "error":
      let detail = try? JSONDecoder().decode(ErrorBody.self, from: data)
      throw ClaudeError.stream(
        type: detail?.error.type ?? "unknown",
        message: redact(detail?.error.message ?? "", apiKey: apiKey))
    default:
      break
    }
    return false
  }

  /// Removes the key in case an error message ever echoes it, and caps the length.
  static func redact(_ message: String, apiKey: String) -> String {
    let clean = apiKey.isEmpty ? message : message.replacingOccurrences(of: apiKey, with: "[key]")
    return String(clean.prefix(500))
  }

  private struct BlockDelta: Decodable {
    struct Delta: Decodable {
      let type: String
      let text: String?
    }
    let delta: Delta
  }

  private struct MessageDelta: Decodable {
    struct Delta: Decodable {
      let stopReason: String?
      enum CodingKeys: String, CodingKey { case stopReason = "stop_reason" }
    }
    let delta: Delta
  }

  private struct ErrorBody: Decodable {
    struct Detail: Decodable {
      let type: String
      let message: String
    }
    let error: Detail
  }
}

extension ClaudeClient: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var description: String {
    "ClaudeClient(model: \(model), effort: \(effort?.rawValue ?? "none"), apiKey: <redacted>)"
  }
  public var debugDescription: String { description }
  public var customMirror: Mirror {
    Mirror(self, children: ["model": model, "effort": effort as Any])
  }
}
