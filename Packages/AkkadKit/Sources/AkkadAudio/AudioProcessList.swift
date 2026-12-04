// The audio process listing and the parent-PID lookup are adapted from fastrepl/anarlog,
// tools/meeting-capture/Sources/CaptureCore/CallAudio.swift
// Copyright (c) 2023-present Fastrepl, Inc. MIT License (full text in NOTICE).

import CoreAudio
import Darwin

/// A process that has opened audio, as Core Audio reports it.
public struct AudioProcessInfo: Sendable, Equatable {
  /// The Core Audio process object.
  public let objectID: AudioObjectID
  public let pid: pid_t
  /// Nil when the process has no bundle ID (or Core Audio does not report one).
  public let bundleID: String?
  /// Nil once the process has exited.
  public let parentPID: pid_t?
  /// Whether the process is playing audio right now (`kAudioProcessPropertyIsRunningOutput`).
  public let isRunningOutput: Bool

  public init(
    objectID: AudioObjectID, pid: pid_t, bundleID: String?, parentPID: pid_t?,
    isRunningOutput: Bool
  ) {
    self.objectID = objectID
    self.pid = pid
    self.bundleID = bundleID
    self.parentPID = parentPID
    self.isRunningOutput = isRunningOutput
  }
}

/// Lists the processes that have opened audio. A protocol so tests can supply fixed lists.
public protocol AudioProcessListing: Sendable {
  func current() throws -> [AudioProcessInfo]
}

/// A Core Audio call failed.
public struct CoreAudioError: Error, Equatable, CustomStringConvertible {
  public let call: String
  public let status: OSStatus

  public init(_ call: String, status: OSStatus) {
    self.call = call
    self.status = status
  }

  public var description: String {
    "\(call) failed with OSStatus \(status)\(HAL.fourCharacterCode(status))"
  }
}

/// Reads the live process list from Core Audio (`kAudioHardwarePropertyProcessObjectList`).
public struct SystemAudioProcessList: AudioProcessListing {
  public init() {}

  public func current() throws -> [AudioProcessInfo] {
    let objects = try HAL.processObjects()
    // A process that exits between the list read and the per-process reads is skipped.
    return objects.compactMap { object in
      guard let pid: pid_t = HAL.read(object, kAudioProcessPropertyPID) else { return nil }
      let playing: UInt32 = HAL.read(object, kAudioProcessPropertyIsRunningOutput) ?? 0
      return AudioProcessInfo(
        objectID: object, pid: pid, bundleID: HAL.bundleID(of: object),
        parentPID: parentProcessID(of: pid), isRunningOutput: playing != 0)
    }
  }
}

/// A running process's parent, or nil once it has exited.
func parentProcessID(of pid: pid_t) -> pid_t? {
  var info = kinfo_proc()
  var size = MemoryLayout<kinfo_proc>.stride
  var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
  guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
  let parent = info.kp_eproc.e_ppid
  return parent > 0 ? parent : nil
}

/// Small helpers around the Core Audio property API, shared by the listing and the tap.
enum HAL {
  static let system = AudioObjectID(kAudioObjectSystemObject)

  static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
      mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
  }

  static func check(_ status: OSStatus, _ call: String) throws {
    guard status == noErr else { throw CoreAudioError(call, status: status) }
  }

  /// A fixed-size property value, or nil if Core Audio refuses it.
  static func read<Value>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector)
    -> Value?
  {
    var address = address(selector)
    var size = UInt32(MemoryLayout<Value>.size)
    let pointer = UnsafeMutableRawPointer.allocate(
      byteCount: MemoryLayout<Value>.size, alignment: MemoryLayout<Value>.alignment)
    defer { pointer.deallocate() }
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, pointer) == noErr,
      size == UInt32(MemoryLayout<Value>.size)
    else { return nil }
    return pointer.load(as: Value.self)
  }

  static func processObjects() throws -> [AudioObjectID] {
    var address = address(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    try check(
      AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size),
      "Reading the audio process list size")
    let stride = MemoryLayout<AudioObjectID>.stride
    guard size >= stride else { return [] }
    var objects = [AudioObjectID](repeating: 0, count: Int(size) / stride)
    try check(
      AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects),
      "Reading the audio process list")
    return Array(objects.prefix(Int(size) / stride))
  }

  /// Nil when the process has no bundle ID; an empty string counts as none.
  static func bundleID(of object: AudioObjectID) -> String? {
    var address = address(kAudioProcessPropertyBundleID)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
      let string = value?.takeRetainedValue() as String?, !string.isEmpty
    else { return nil }
    return string
  }

  static func streamFormat(ofTap tap: AudioObjectID) throws -> AudioStreamBasicDescription {
    var address = address(kAudioTapPropertyFormat)
    var format = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    try check(
      AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format), "Reading the tap format")
    return format
  }

  /// Core Audio errors are often four-character codes such as 'who?'.
  static func fourCharacterCode(_ status: OSStatus) -> String {
    let bytes = withUnsafeBytes(of: UInt32(bitPattern: status).bigEndian) { Array($0) }
    guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return "" }
    return " ('" + String(decoding: bytes, as: UTF8.self) + "')"
  }
}
