import Foundation

/// A JSON value that keeps object keys in the order they were written, so request bodies are
/// byte-for-byte deterministic (stable prompt-cache prefix, schema properties generated in the
/// order listed).
public indirect enum JSONValue: Sendable, Equatable {
  case null
  case bool(Bool)
  case int(Int)
  case string(String)
  case array([JSONValue])
  case object(JSONObject)

  /// Compact UTF-8 JSON.
  public var data: Data { Data(serialized.utf8) }

  /// Compact JSON text.
  public var serialized: String {
    var out = ""
    write(to: &out)
    return out
  }

  private func write(to out: inout String) {
    switch self {
    case .null: out += "null"
    case .bool(let value): out += value ? "true" : "false"
    case .int(let value): out += String(value)
    case .string(let value): Self.writeString(value, to: &out)
    case .array(let values):
      out += "["
      for (index, value) in values.enumerated() {
        if index > 0 { out += "," }
        value.write(to: &out)
      }
      out += "]"
    case .object(let object):
      out += "{"
      for index in object.keys.indices {
        if index > 0 { out += "," }
        Self.writeString(object.keys[index], to: &out)
        out += ":"
        object.values[index].write(to: &out)
      }
      out += "}"
    }
  }

  private static func writeString(_ string: String, to out: inout String) {
    out += "\""
    for scalar in string.unicodeScalars {
      switch scalar {
      case "\"": out += "\\\""
      case "\\": out += "\\\\"
      case "\n": out += "\\n"
      case "\r": out += "\\r"
      case "\t": out += "\\t"
      case let control where control.value < 0x20:
        out += String(format: "\\u%04x", control.value)
      default: out.unicodeScalars.append(scalar)
      }
    }
    out += "\""
  }
}

/// A JSON object with ordered keys. Later duplicates of a key are ignored.
public struct JSONObject: Sendable, Equatable, ExpressibleByDictionaryLiteral {
  public private(set) var keys: [String] = []
  public private(set) var values: [JSONValue] = []

  public init(dictionaryLiteral elements: (String, JSONValue)...) {
    self.init(pairs: elements)
  }

  init(pairs: [(String, JSONValue)]) {
    for (key, value) in pairs where !keys.contains(key) {
      keys.append(key)
      values.append(value)
    }
  }

  public subscript(key: String) -> JSONValue? {
    keys.firstIndex(of: key).map { values[$0] }
  }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
  ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
  public init(stringLiteral value: String) { self = .string(value) }
  public init(integerLiteral value: Int) { self = .int(value) }
  public init(booleanLiteral value: Bool) { self = .bool(value) }
  public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
  public init(dictionaryLiteral elements: (String, JSONValue)...) {
    self = .object(JSONObject(pairs: elements))
  }
}
