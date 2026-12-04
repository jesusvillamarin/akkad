import AppKit
import Carbon.HIToolbox

/// A global key combination: a virtual key code and its modifiers.
struct KeyCombo: Equatable, Sendable {
  struct Modifiers: OptionSet, Sendable {
    let rawValue: Int

    static let control = Modifiers(rawValue: 1 << 0)
    static let option = Modifiers(rawValue: 1 << 1)
    static let shift = Modifiers(rawValue: 1 << 2)
    static let command = Modifiers(rawValue: 1 << 3)

    /// The modifier mask `RegisterEventHotKey` expects.
    var carbonFlags: UInt32 {
      var flags = 0
      if contains(.control) { flags |= controlKey }
      if contains(.option) { flags |= optionKey }
      if contains(.shift) { flags |= shiftKey }
      if contains(.command) { flags |= cmdKey }
      return UInt32(flags)
    }

    /// "⌃⌥⇧⌘", in the order macOS menus use.
    var symbols: String {
      var text = ""
      if contains(.control) { text += "⌃" }
      if contains(.option) { text += "⌥" }
      if contains(.shift) { text += "⇧" }
      if contains(.command) { text += "⌘" }
      return text
    }
  }

  /// Virtual key code (`kVK_*`).
  let keyCode: UInt32
  let modifiers: Modifiers
  /// The key as shown to the user ("Space").
  let keyName: String

  /// The say-it default.
  static let optionSpace = KeyCombo(
    keyCode: UInt32(kVK_Space), modifiers: .option, keyName: "Space")
  /// The say-it fallback when ⌥Space can't be registered. Not ⌃Space or ⌃⌥Space: macOS uses
  /// those to switch input sources.
  static let controlShiftSpace = KeyCombo(
    keyCode: UInt32(kVK_Space), modifiers: [.control, .shift], keyName: "Space")

  /// "⌥Space": how the panel names the combination.
  var displayName: String { modifiers.symbols + keyName }

  /// True while every modifier of the combination is still down. Without a key-up event, this
  /// is how a lost release (or ⌥ let go before Space) shows.
  func isHeld(by held: Modifiers) -> Bool { held.isSuperset(of: modifiers) }

  /// True when an enabled system shortcut (System Settings › Keyboard › Keyboard Shortcuts)
  /// already uses this combination.
  func isTaken(by systemHotKeys: [SymbolicHotKey]) -> Bool {
    let mask = Modifiers([.control, .option, .shift, .command]).carbonFlags
    return systemHotKeys.contains { hotKey in
      hotKey.isEnabled && hotKey.keyCode == keyCode
        && hotKey.carbonModifiers & mask == modifiers.carbonFlags
    }
  }
}

extension KeyCombo.Modifiers {
  /// The modifiers down in `flags` (for example `NSEvent.modifierFlags`).
  init(_ flags: NSEvent.ModifierFlags) {
    self = []
    if flags.contains(.control) { insert(.control) }
    if flags.contains(.option) { insert(.option) }
    if flags.contains(.shift) { insert(.shift) }
    if flags.contains(.command) { insert(.command) }
  }
}

/// A system-wide shortcut, as `CopySymbolicHotKeys` reports it.
struct SymbolicHotKey: Equatable, Sendable {
  let keyCode: UInt32
  /// Carbon modifier mask (`optionKey`, `cmdKey`, …).
  let carbonModifiers: UInt32
  let isEnabled: Bool

  /// The system's shortcuts right now; empty if they can't be read.
  static func current() -> [SymbolicHotKey] {
    var array: Unmanaged<CFArray>?
    guard CopySymbolicHotKeys(&array) == noErr,
      let entries = array?.takeRetainedValue() as? [[String: Any]]
    else { return [] }
    // The CFSTR key constants don't import into Swift; these are their values.
    return entries.compactMap { entry in
      guard let code = entry["kHISymbolicHotKeyCode"] as? Int,
        let modifiers = entry["kHISymbolicHotKeyModifiers"] as? Int
      else { return nil }
      return SymbolicHotKey(
        keyCode: UInt32(truncatingIfNeeded: code),
        carbonModifiers: UInt32(truncatingIfNeeded: modifiers),
        isEnabled: entry["kHISymbolicHotKeyEnabled"] as? Bool ?? false)
    }
  }
}

/// Ends a dictation whose release never arrived: polls the held modifiers (no permission
/// needed) and caps how long one dictation can run.
enum DictationWatchdog {
  static let pollInterval: Duration = .milliseconds(250)
  static let maxDuration: Duration = .seconds(60)

  /// Whether to release now. `combo` is the hotkey that started the dictation, `nil` for the
  /// mic button (which always gets its mouse-up, so only the cap applies).
  static func shouldRelease(
    combo: KeyCombo?, held: KeyCombo.Modifiers, elapsed: Duration
  ) -> Bool {
    if elapsed >= maxDuration { return true }
    guard let combo else { return false }
    return !combo.isHeld(by: held)
  }
}

/// One press, then one release. A press while already pressed (key auto-repeat) and a release
/// without a press are dropped.
struct HotkeyPressState: Equatable {
  private(set) var isPressed = false

  /// True when this press should reach the caller.
  mutating func press() -> Bool {
    guard !isPressed else { return false }
    isPressed = true
    return true
  }

  /// True when this release should reach the caller.
  mutating func release() -> Bool {
    guard isPressed else { return false }
    isPressed = false
    return true
  }
}

/// A global push-to-talk hotkey: `onPress` when the combination goes down, `onRelease` when
/// it comes up. Uses a Carbon hot key, which needs no Accessibility or Input Monitoring
/// permission, and swallows the keystroke so it doesn't reach the app in front. Registered
/// for as long as the monitor lives.
@MainActor
final class HotkeyMonitor {
  /// Our hot key signature, 'Akkd'.
  private static let signature: OSType = 0x416B_6B64
  private static var lastID: UInt32 = 0

  /// False when macOS refused the combination (for example another app holds it
  /// exclusively); the monitor then never calls back.
  private(set) var isRegistered = false

  private let onPress: () -> Void
  private let onRelease: () -> Void
  private let hotKeyID: EventHotKeyID
  private var pressState = HotkeyPressState()
  private var hotKeyRef: EventHotKeyRef?
  private var handlerRef: EventHandlerRef?

  init(
    key: KeyCombo = .optionSpace,
    onPress: @escaping () -> Void,
    onRelease: @escaping () -> Void
  ) {
    self.onPress = onPress
    self.onRelease = onRelease
    Self.lastID &+= 1
    hotKeyID = EventHotKeyID(signature: Self.signature, id: Self.lastID)

    let target = GetApplicationEventTarget()
    let eventTypes = [
      EventTypeSpec(
        eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
      EventTypeSpec(
        eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
    ]
    // Unretained: the handler is removed in `deinit`, before the monitor goes away, and both
    // run on the main thread, so the callback never sees a dead monitor.
    let context = Unmanaged.passUnretained(self).toOpaque()
    let installed = InstallEventHandler(
      target, hotkeyEventHandler, eventTypes.count, eventTypes, context, &handlerRef)
    guard installed == noErr else { return }
    let registered = RegisterEventHotKey(
      key.keyCode, key.modifiers.carbonFlags, hotKeyID, target,
      OptionBits(kEventHotKeyExclusive), &hotKeyRef)
    isRegistered = registered == noErr
  }

  /// Forgets a press whose release was lost (the watchdog saw the modifiers go up), so the
  /// next press isn't taken for auto-repeat.
  func cancelPress() {
    pressState = HotkeyPressState()
  }

  isolated deinit {
    if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
    if let handlerRef { RemoveEventHandler(handlerRef) }
  }

  /// Handles a hot key event; false when it belongs to another hot key of the app.
  fileprivate func handle(_ id: EventHotKeyID, kind: UInt32) -> Bool {
    guard id.signature == hotKeyID.signature, id.id == hotKeyID.id else { return false }
    switch Int(kind) {
    case kEventHotKeyPressed:
      if pressState.press() { onPress() }
    case kEventHotKeyReleased:
      if pressState.release() { onRelease() }
    default:
      return false
    }
    return true
  }
}

/// The Carbon callback. Hot key events sent to the application target are dispatched by the
/// main event loop, so this runs on the main thread.
private func hotkeyEventHandler(
  _: EventHandlerCallRef?, event: EventRef?, context: UnsafeMutableRawPointer?
) -> OSStatus {
  guard let event, let context else { return OSStatus(eventNotHandledErr) }
  var id = EventHotKeyID()
  let status = GetEventParameter(
    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
    MemoryLayout<EventHotKeyID>.size, nil, &id)
  guard status == noErr else { return OSStatus(eventNotHandledErr) }
  let kind = GetEventKind(event)
  let address = UInt(bitPattern: context)
  return MainActor.assumeIsolated {
    guard let pointer = UnsafeMutableRawPointer(bitPattern: address) else {
      return OSStatus(eventNotHandledErr)
    }
    let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(pointer).takeUnretainedValue()
    return monitor.handle(id, kind: kind) ? noErr : OSStatus(eventNotHandledErr)
  }
}
