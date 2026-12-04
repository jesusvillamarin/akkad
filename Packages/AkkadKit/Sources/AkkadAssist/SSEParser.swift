import Foundation

/// One server-sent event.
public struct SSEEvent: Sendable, Equatable {
  /// The `event:` field, or `"message"` when the event had none.
  public let event: String
  /// The `data:` lines joined with `\n`.
  public let data: String

  public init(event: String, data: String) {
    self.event = event
    self.data = data
  }
}

/// Incremental `text/event-stream` parser.
///
/// Feed raw bytes as they arrive, in chunks of any size; complete events come back in order.
/// Bytes are buffered until a full line is available, so events and multi-byte UTF-8 split
/// across chunks are handled. Lines end with `\n` or `\r\n`. Comment lines (`:`), unknown
/// fields and `ping` events (Anthropic keep-alives) are dropped.
public struct SSEParser: Sendable {
  private var buffer: [UInt8] = []
  private var eventName = ""
  private var dataLines: [String] = []

  public init() {}

  public mutating func feed(_ bytes: Data) -> [SSEEvent] {
    buffer.append(contentsOf: bytes)
    var events: [SSEEvent] = []
    var lineStart = 0
    while let newline = buffer[lineStart...].firstIndex(of: 0x0A) {
      var lineEnd = newline
      if lineEnd > lineStart, buffer[lineEnd - 1] == 0x0D { lineEnd -= 1 }
      let line = String(decoding: buffer[lineStart..<lineEnd], as: UTF8.self)
      lineStart = newline + 1
      if let event = process(line) { events.append(event) }
    }
    buffer.removeFirst(lineStart)
    return events
  }

  /// Handles one line; returns an event when the line is the blank line that ends one.
  private mutating func process(_ line: String) -> SSEEvent? {
    if line.isEmpty {
      defer {
        eventName = ""
        dataLines = []
      }
      guard !dataLines.isEmpty else { return nil }
      let name = eventName.isEmpty ? "message" : eventName
      guard name != "ping" else { return nil }
      return SSEEvent(event: name, data: dataLines.joined(separator: "\n"))
    }
    if line.hasPrefix(":") { return nil }

    let field: Substring
    var value: Substring
    if let colon = line.firstIndex(of: ":") {
      field = line[..<colon]
      value = line[line.index(after: colon)...]
      if value.hasPrefix(" ") { value = value.dropFirst() }
    } else {
      field = line[...]
      value = ""
    }
    switch field {
    case "event": eventName = String(value)
    case "data": dataLines.append(String(value))
    default: break
    }
    return nil
  }
}
