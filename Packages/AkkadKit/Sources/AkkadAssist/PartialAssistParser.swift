import Foundation

/// Lenient incremental reader of the assist JSON
/// (`{"suggestions": [{...}, ...], "terms": [{...}, ...]}`) as it streams in.
///
/// It scans the accumulated text once, tracking string/escape state and nesting depth. Each
/// time an object inside a top-level array closes, that object alone is decoded and added to
/// the result (suggestions under `"suggestions"`, terms under `"terms"`, in any key order).
/// Incomplete or invalid objects are skipped. `finish()` does a strict decode of the whole
/// text as a last check.
///
/// A suggestion's `text` is the time-critical part, so it is shown as soon as its string
/// closes: the suggestion is added early with the translation read so far (usually `""`),
/// and completed (or, if the object turns out invalid, removed) when its object closes.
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
  /// Inside the current element: the last key read, whether a value comes next, and the
  /// suggestion fields read so far.
  private var elementKey: String?
  private var expectsValue = false
  private var elementText: String?
  private var elementTranslation = ""
  /// Index in `result.suggestions` of the current element's early entry.
  private var earlyIndex: Int?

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
          } else if depth == 3, elementStart != nil, arrayKey == "suggestions" {
            if readElementString() { changed = true }
          }
        }
      } else {
        switch byte {
        case UInt8(ascii: "\""):
          inString = true
          stringStart = position
        case UInt8(ascii: "{"):
          if depth == 2, arrayKey != nil {
            elementStart = position
            resetElement()
          }
          depth += 1
        case UInt8(ascii: "}"):
          depth -= 1
          if depth == 2, let start = elementStart {
            elementStart = nil
            if accept(Data(bytes[start...position])) { changed = true }
            resetElement()
          }
        case UInt8(ascii: ":"):
          if depth == 3 { expectsValue = true }
        case UInt8(ascii: ","):
          if depth == 3 { expectsValue = false }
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

  private mutating func resetElement() {
    elementKey = nil
    expectsValue = false
    elementText = nil
    elementTranslation = ""
    earlyIndex = nil
  }

  /// A string just closed directly inside a suggestion object: a key, or the value of one.
  /// Returns true when the early entry changed.
  private mutating func readElementString() -> Bool {
    let raw = Data(bytes[stringStart...position])
    guard let string = try? JSONDecoder().decode(String.self, from: raw) else { return false }
    guard expectsValue else {
      elementKey = string
      return false
    }
    expectsValue = false
    switch elementKey {
    case "text": elementText = string
    case "translation": elementTranslation = string
    default: return false
    }
    guard let text = elementText, !text.isEmpty else { return false }
    let early = ReplySuggestion(text: text, translation: elementTranslation)
    if let earlyIndex {
      guard result.suggestions[earlyIndex] != early else { return false }
      result.suggestions[earlyIndex] = early
      return true
    }
    guard result.suggestions.count < AssistRequestBuilder.maxSuggestions else { return false }
    result.suggestions.append(early)
    earlyIndex = result.suggestions.count - 1
    return true
  }

  private mutating func accept(_ object: Data) -> Bool {
    let decoder = JSONDecoder()
    switch arrayKey {
    case "suggestions":
      let suggestion = try? decoder.decode(ReplySuggestion.self, from: object)
      if let earlyIndex {
        // Complete the early entry, or drop it when the object is invalid.
        guard let suggestion, !suggestion.text.isEmpty else {
          result.suggestions.remove(at: earlyIndex)
          return true
        }
        guard result.suggestions[earlyIndex] != suggestion else { return false }
        result.suggestions[earlyIndex] = suggestion
        return true
      }
      guard result.suggestions.count < AssistRequestBuilder.maxSuggestions,
        let suggestion, !suggestion.text.isEmpty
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
