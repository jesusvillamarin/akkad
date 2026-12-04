import Foundation

/// Lenient incremental reader of the assist JSON
/// (`{"suggestions": [{...}, ...], "terms": [{...}, ...]}`) as it streams in.
///
/// It scans the accumulated text once, tracking string/escape state and nesting depth. Each
/// time an object inside a top-level array closes, that object alone is decoded and added to
/// the result (suggestions under `"suggestions"`, terms under `"terms"`, in any key order).
/// Incomplete or invalid objects are skipped. `finish()` does a strict decode of the whole
/// text as a last check.
struct PartialAssistParser {
  private(set) var result = AssistResult()

  private var bytes: [UInt8] = []
  private var position = 0
  private var depth = 0
  private var inString = false
  private var escaped = false
  private var stringStart = 0
  /// The last string closed directly inside the top-level object: the current key.
  private var lastKey: String?
  /// The key of the top-level array being read, if any.
  private var arrayKey: String?
  /// Where the current array element object started.
  private var elementStart: Int?

  /// Adds streamed text. Returns the updated result when a new suggestion or term was added.
  mutating func append(_ text: String) -> AssistResult? {
    bytes.append(contentsOf: text.utf8)
    var changed = false
    while position < bytes.count {
      let byte = bytes[position]
      if inString {
        if escaped {
          escaped = false
        } else if byte == UInt8(ascii: "\\") {
          escaped = true
        } else if byte == UInt8(ascii: "\"") {
          inString = false
          if depth == 1 {
            lastKey = String(decoding: bytes[(stringStart + 1)..<position], as: UTF8.self)
          }
        }
      } else {
        switch byte {
        case UInt8(ascii: "\""):
          inString = true
          stringStart = position
        case UInt8(ascii: "{"):
          if depth == 2, arrayKey != nil { elementStart = position }
          depth += 1
        case UInt8(ascii: "}"):
          depth -= 1
          if depth == 2, let start = elementStart {
            elementStart = nil
            if accept(Data(bytes[start...position])) { changed = true }
          }
        case UInt8(ascii: "["):
          if depth == 1 { arrayKey = lastKey }
          depth += 1
        case UInt8(ascii: "]"):
          depth -= 1
          if depth == 1 { arrayKey = nil }
        default:
          break
        }
      }
      position += 1
    }
    return changed ? result : nil
  }

  /// Strict decode of everything received. Returns it when it differs from what was emitted.
  mutating func finish() -> AssistResult? {
    guard var full = try? JSONDecoder().decode(AssistResult.self, from: Data(bytes)) else {
      return nil
    }
    full.suggestions = full.suggestions.filter { !$0.text.isEmpty }
      .prefix(AssistRequestBuilder.maxSuggestions).map { $0 }
    full.terms = full.terms.filter { !$0.term.isEmpty }
      .prefix(AssistRequestBuilder.maxTerms).map { $0 }
    guard full != result else { return nil }
    result = full
    return full
  }

  private mutating func accept(_ object: Data) -> Bool {
    let decoder = JSONDecoder()
    switch arrayKey {
    case "suggestions":
      guard result.suggestions.count < AssistRequestBuilder.maxSuggestions,
        let suggestion = try? decoder.decode(ReplySuggestion.self, from: object),
        !suggestion.text.isEmpty
      else { return false }
      result.suggestions.append(suggestion)
      return true
    case "terms":
      guard result.terms.count < AssistRequestBuilder.maxTerms,
        let term = try? decoder.decode(TermNote.self, from: object),
        !term.term.isEmpty
      else { return false }
      result.terms.append(term)
      return true
    default:
      return false
    }
  }
}
