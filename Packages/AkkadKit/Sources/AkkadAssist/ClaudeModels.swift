import AkkadCore
import Foundation

/// One model the account can use, from `GET /v1/models`.
public struct ClaudeModelInfo: Sendable, Equatable, Identifiable {
  public var id: String
  public var displayName: String
  /// The effort levels the model accepts, lowest first. Empty when it takes no `effort`.
  public var efforts: [Effort]
  /// Whether the model supports `output_config.format` (JSON schema output), which reply
  /// suggestions need.
  public var structuredOutputs: Bool

  public init(
    id: String, displayName: String, efforts: [Effort] = Effort.allCases,
    structuredOutputs: Bool = true
  ) {
    self.id = id
    self.displayName = displayName
    self.efforts = efforts
    self.structuredOutputs = structuredOutputs
  }

  /// The effort to send for `wanted`: itself when supported, else the highest supported level
  /// below it, else the lowest supported level; `nil` when the model takes no effort.
  public func effort(for wanted: Effort) -> Effort? {
    if efforts.contains(wanted) { return wanted }
    return efforts.last(where: { $0 < wanted }) ?? efforts.first
  }
}

/// Lists the models the API key can use.
public enum ClaudeModels {
  public static let endpoint = URL(string: "https://api.anthropic.com/v1/models")!
  /// Stops paging after this many pages, whatever `has_more` says.
  static let maxPages = 10

  /// Every model, newest first (the API's order), keeping only those that support structured
  /// outputs. Throws `ClaudeError` like `ClaudeClient` does; the key is never put in errors.
  public static func list(
    apiKey: String, session: URLSession = ClaudeClient.defaultSession
  ) async throws -> [ClaudeModelInfo] {
    guard !apiKey.isEmpty else { throw ClaudeError.missingAPIKey }
    var models: [ClaudeModelInfo] = []
    var seen: Set<String> = []
    var afterID: String?
    for _ in 0..<maxPages {
      let page = try await fetchPage(after: afterID, apiKey: apiKey, session: session)
      for model in page.models where seen.insert(model.id).inserted {
        models.append(model)
      }
      guard page.hasMore, let next = page.lastID, next != afterID else { break }
      afterID = next
    }
    return models.filter(\.structuredOutputs)
  }

  static func request(after afterID: String?, apiKey: String) -> URLRequest {
    var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
    var query = [URLQueryItem(name: "limit", value: "1000")]
    if let afterID { query.append(URLQueryItem(name: "after_id", value: afterID)) }
    components.queryItems = query
    var request = URLRequest(url: components.url!)
    request.httpMethod = "GET"
    request.timeoutInterval = 15
    request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
    request.setValue(ClaudeClient.apiVersion, forHTTPHeaderField: "anthropic-version")
    return request
  }

  private static func fetchPage(after afterID: String?, apiKey: String, session: URLSession)
    async throws -> Page
  {
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await session.data(for: request(after: afterID, apiKey: apiKey))
    } catch let error as URLError {
      throw ClaudeError.network(code: error.code.rawValue)
    }
    guard let http = response as? HTTPURLResponse else { throw ClaudeError.invalidResponse }
    guard (200..<300).contains(http.statusCode) else {
      let detail = try? JSONDecoder().decode(ErrorBody.self, from: data)
      throw ClaudeError.http(
        status: http.statusCode, type: detail?.error.type,
        message: detail.map { ClaudeClient.redact($0.error.message, apiKey: apiKey) })
    }
    guard let page = Page(data) else { throw ClaudeError.invalidResponse }
    return page
  }

  struct Page {
    let models: [ClaudeModelInfo]
    let hasMore: Bool
    let lastID: String?

    /// Parses a `GET /v1/models` page. `capabilities` is read leniently: a missing branch
    /// means "unknown", which keeps the model and assumes every effort level.
    init?(_ data: Data) {
      guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let items = root["data"] as? [[String: Any]]
      else { return nil }
      models = items.compactMap(Self.model)
      hasMore = root["has_more"] as? Bool ?? false
      lastID = root["last_id"] as? String
    }

    private static func model(_ item: [String: Any]) -> ClaudeModelInfo? {
      guard let id = item["id"] as? String, !id.isEmpty else { return nil }
      let capabilities = item["capabilities"] as? [String: Any]
      var efforts = Effort.allCases
      if let effort = capabilities?["effort"] as? [String: Any] {
        efforts =
          supported(effort) == false
          ? [] : Effort.allCases.filter { supported(effort[$0.rawValue]) ?? true }
      }
      return ClaudeModelInfo(
        id: id, displayName: item["display_name"] as? String ?? id, efforts: efforts,
        structuredOutputs: supported(capabilities?["structured_outputs"]) ?? true)
    }

    private static func supported(_ node: Any?) -> Bool? {
      (node as? [String: Any])?["supported"] as? Bool
    }
  }

  private struct ErrorBody: Decodable {
    struct Detail: Decodable {
      let type: String
      let message: String
    }
    let error: Detail
  }
}
