// tap-spike: a throwaway M1 spike (Task 2). Records Google Chrome's audio through a Core Audio
// process tap to a 16 kHz mono WAV, so we can learn which way of targeting Chrome survives a
// real Meet call. Not shipped; AkkadAudio replaces it.
//
// The audio process listing, the parent-PID lookup and the downmix are adapted from
// fastrepl/anarlog, tools/meeting-capture/Sources/CaptureCore/CallAudio.swift
// Copyright (c) 2023-present Fastrepl, Inc. MIT License (full text in NOTICE).

import AVFoundation
import AkkadAudio
import AkkadCore
import AppKit
import CoreAudio
import Foundation
import Synchronization

// MARK: - Options

private enum Mode: String {
  /// `CATapDescription.bundleIDs` with process restore (macOS 26).
  case bundleIDs = "bundleids"
  /// The Chrome-family audio processes that descend from Chrome's main process, fixed at start.
  case processTree = "processtree"
}

private struct Options {
  var mode = Mode.bundleIDs
  var seconds = 60.0
  var output = ""
  var useKit = false
  var useMic = false
  var echoCancellation = true

  static let usage = """
    usage: tap-spike [--mode bundleids|processtree | --use-kit | --mic [--no-aec]]
                     [--seconds 60] [--out file.wav]

      --mode     bundleids (default): tap Chrome by bundle ID, with process restore.
                 processtree: tap Chrome-family audio processes under Chrome's main PID.
      --use-kit  record through AkkadAudio's ProcessTapCapture (what the app uses) instead.
      --mic      record the microphone through AkkadAudio's MicCapture (Task 6) instead.
                 Echo cancellation is on; --no-aec turns it off, for an A/B comparison.
      --seconds  how long to record (default 60). Ctrl-C stops early and still saves.
      --out      WAV file to write (default tap-<mode>.wav, tap-kit.wav or mic.wav).
                 16 kHz mono 16-bit.

    """

  static func parse(_ arguments: [String]) -> Options {
    var options = Options()
    var index = 0
    func value() -> String {
      index += 1
      guard index < arguments.count else { fail("missing value for \(arguments[index - 1])") }
      return arguments[index]
    }
    while index < arguments.count {
      switch arguments[index] {
      case "--mode":
        let raw = value()
        guard let mode = Mode(rawValue: raw) else { fail("unknown mode '\(raw)'") }
        options.mode = mode
      case "--seconds":
        let raw = value()
        guard let seconds = Double(raw), seconds > 0 else { fail("invalid seconds '\(raw)'") }
        options.seconds = seconds
      case "--out":
        options.output = value()
      case "--use-kit":
        options.useKit = true
      case "--mic":
        options.useMic = true
      case "--no-aec":
        options.echoCancellation = false
      case "-h", "--help":
        FileHandle.standardError.write(Data(usage.utf8))
        exit(0)
      default:
        fail("unknown argument '\(arguments[index])'")
      }
      index += 1
    }
    if options.useKit && options.useMic { fail("--use-kit and --mic cannot be combined") }
    if !options.echoCancellation && !options.useMic { fail("--no-aec needs --mic") }
    if options.output.isEmpty {
      options.output =
        options.useMic
        ? "mic.wav" : options.useKit ? "tap-kit.wav" : "tap-\(options.mode.rawValue).wav"
    }
    return options
  }

  private static func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("tap-spike: \(message)\n\n\(usage)".utf8))
    exit(2)
  }
}

private enum Chrome {
  static let bundleID = "com.google.Chrome"
  /// The bundle IDs the `bundleids` mode taps, verbatim from the Task 2 brief.
  static let tapBundleIDs = [
    "com.google.Chrome", "com.google.Chrome.helper", "com.google.Chrome.helper.Renderer",
  ]
}

// MARK: - Logging

private enum Log {
  static let start = Date()

  /// One line on stderr, stamped with the seconds since the spike started.
  static func line(_ message: String) {
    let elapsed = Date().timeIntervalSince(start)
    let text = String(format: "[%6.1fs] ", elapsed) + message + "\n"
    FileHandle.standardError.write(Data(text.utf8))
  }
}

private func decibels(_ peak: Float) -> String {
  peak > 0 ? String(format: "%.1f dBFS (%.4f)", 20 * log10(peak), peak) : "silence (0.0)"
}

// MARK: - Core Audio helpers

private struct SpikeError: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

private func check(_ status: OSStatus, _ call: String) throws {
  guard status == noErr else {
    throw SpikeError("\(call) failed with OSStatus \(status)\(fourCharacterCode(status))")
  }
}

/// Core Audio errors are often four-character codes such as 'who?'.
private func fourCharacterCode(_ status: OSStatus) -> String {
  let bytes = withUnsafeBytes(of: UInt32(bitPattern: status).bigEndian) { Array($0) }
  guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return "" }
  return " ('" + String(decoding: bytes, as: UTF8.self) + "')"
}

private func propertyAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress
{
  AudioObjectPropertyAddress(
    mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain)
}

/// A Core Audio process object: a process that has opened audio.
private struct AudioProcess {
  let object: AudioObjectID
  let pid: pid_t
  let bundleID: String
  let isPlaying: Bool

  var isChromeFamily: Bool { bundleID.hasPrefix(Chrome.bundleID) }
}

private func audioProcesses() -> [AudioProcess] {
  let system = AudioObjectID(kAudioObjectSystemObject)
  var address = propertyAddress(kAudioHardwarePropertyProcessObjectList)
  var size: UInt32 = 0
  guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else {
    return []
  }
  let stride = MemoryLayout<AudioObjectID>.size
  var objects = [AudioObjectID](repeating: 0, count: Int(size) / stride)
  guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else {
    return []
  }
  return objects.prefix(Int(size) / stride).compactMap { object in
    var pidAddress = propertyAddress(kAudioProcessPropertyPID)
    var pid: pid_t = 0
    var pidSize = UInt32(MemoryLayout<pid_t>.size)
    guard AudioObjectGetPropertyData(object, &pidAddress, 0, nil, &pidSize, &pid) == noErr else {
      return nil
    }
    var bundleAddress = propertyAddress(kAudioProcessPropertyBundleID)
    var bundle: Unmanaged<CFString>?
    var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let bundleStatus = AudioObjectGetPropertyData(
      object, &bundleAddress, 0, nil, &bundleSize, &bundle)
    let bundleID = bundleStatus == noErr ? (bundle?.takeRetainedValue() as String?) ?? "" : ""
    var playingAddress = propertyAddress(kAudioProcessPropertyIsRunningOutput)
    var playing: UInt32 = 0
    var playingSize = UInt32(MemoryLayout<UInt32>.size)
    _ = AudioObjectGetPropertyData(object, &playingAddress, 0, nil, &playingSize, &playing)
    return AudioProcess(object: object, pid: pid, bundleID: bundleID, isPlaying: playing != 0)
  }
}

/// A running process's parent, or nil once it has exited.
private func parentProcessID(_ pid: pid_t) -> pid_t? {
  var info = kinfo_proc()
  var size = MemoryLayout<kinfo_proc>.stride
  var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
  guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
  return info.kp_eproc.e_ppid
}

/// Whether `pid` is one of `roots` or was started by one of them, directly or through children.
private func descends(_ pid: pid_t, from roots: [pid_t]) -> Bool {
  var current: pid_t? = pid
  for _ in 0..<32 {
    guard let next = current, next > 1 else { return false }
    if roots.contains(next) { return true }
    current = parentProcessID(next)
  }
  return false
}

private func readTapFormat(_ tap: AudioObjectID) throws -> AudioStreamBasicDescription {
  var address = propertyAddress(kAudioTapPropertyFormat)
  var format = AudioStreamBasicDescription()
  var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
  try check(
    AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format), "Reading the tap format")
  return format
}

private func describeFormat(_ format: AudioStreamBasicDescription) -> String {
  let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
  let isInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
  return "\(format.mSampleRate) Hz, \(format.mChannelsPerFrame) ch, "
    + "\(format.mBitsPerChannel)-bit \(isFloat ? "float" : "integer"), "
    + (isInterleaved ? "interleaved" : "non-interleaved")
}

private func describeTap(_ tap: CATapDescription) -> String {
  "mixdown=\(tap.isMixdown) mono=\(tap.isMono) exclusive=\(tap.isExclusive) "
    + "private=\(tap.isPrivate) muteBehavior=\(tap.muteBehavior.rawValue) "
    + "processRestore=\(tap.isProcessRestoreEnabled) bundleIDs=\(tap.bundleIDs) "
    + "processes=\(tap.processes)"
}

private func defaultOutputDeviceName() -> String {
  let system = AudioObjectID(kAudioObjectSystemObject)
  var address = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
  var device = AudioObjectID(kAudioObjectUnknown)
  var size = UInt32(MemoryLayout<AudioObjectID>.size)
  guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &device) == noErr else {
    return "unknown"
  }
  var nameAddress = propertyAddress(kAudioObjectPropertyName)
  var name: Unmanaged<CFString>?
  var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
  guard AudioObjectGetPropertyData(device, &nameAddress, 0, nil, &nameSize, &name) == noErr,
    let name = name?.takeRetainedValue() as String?
  else { return "device \(device)" }
  return "\(name) (device \(device))"
}

// MARK: - Spike

/// Hands one buffer to `AVAudioConverter`'s input block, then reports no data until the next call.
private final class ConverterFeed: @unchecked Sendable {
  private var buffer: AVAudioPCMBuffer?

  init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }

  func take() -> AVAudioPCMBuffer? {
    defer { buffer = nil }
    return buffer
  }
}

private struct Listener {
  let object: AudioObjectID
  let selector: AudioObjectPropertySelector
  let block: AudioObjectPropertyListenerBlock
}

/// Owns the tap, its private aggregate device and the WAV file.
///
/// Threading: Core Audio objects are created on the main thread in `start()` and torn down on
/// `events` in `finish()`. Everything the IO block touches (file, converter, counters) lives on
/// `io`. Property listeners only log; the spike never retargets or rebuilds the tap, so each
/// mode's behaviour stays attributable to the mode.
private final class Spike: @unchecked Sendable {
  private let options: Options
  private let chromePIDs: [pid_t]
  private let tapUUID = UUID()
  private let io = DispatchQueue(label: "dev.akkad.tap-spike.io", qos: .userInitiated)
  private let events = DispatchQueue(label: "dev.akkad.tap-spike.events")
  private let outputFormat = AVAudioFormat(
    commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

  // Core Audio objects: main thread during start, `events` afterwards.
  private var tap = AudioObjectID(kAudioObjectUnknown)
  private var aggregate = AudioObjectID(kAudioObjectUnknown)
  private var procID: AudioDeviceIOProcID?
  private var listeners: [Listener] = []
  private var tappedObjects: [AudioObjectID] = []
  private var knownChrome: [AudioObjectID: AudioProcess] = [:]
  /// Kept alive for the whole run: a released dispatch source never fires.
  private var sources: [any DispatchSourceProtocol] = []

  // IO state: `io` only.
  private var file: AVAudioFile?
  private var converter: AVAudioConverter?
  private var inputFormat: AVAudioFormat?
  private var channels = 1
  private var isInterleaved = true
  private var framesWritten: AVAudioFramePosition = 0
  private var buffersReceived = 0
  private var peak: Float = 0
  private var windowPeak: Float = 0
  private var lastBufferEnd: Double?
  private var finished = false

  init(options: Options, chromePIDs: [pid_t]) {
    self.options = options
    self.chromePIDs = chromePIDs
  }

  func run() -> Never {
    do {
      try start()
    } catch {
      Log.line("error: \(error)")
      teardown()
      exit(1)
    }

    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: events)
    sources.append(interrupt)
    interrupt.setEventHandler { @Sendable [self] in
      Log.line("Ctrl-C: stopping")
      finish()
      exit(0)
    }
    interrupt.resume()

    let status = DispatchSource.makeTimerSource(queue: events)
    sources.append(status)
    status.schedule(deadline: .now() + 5, repeating: 5)
    status.setEventHandler { @Sendable [self] in logStatus() }
    status.resume()

    events.asyncAfter(deadline: .now() + options.seconds) { @Sendable [self] in
      Log.line("\(options.seconds) s elapsed: stopping")
      finish()
      exit(0)
    }
    dispatchMain()
  }

  // MARK: Start

  private func start() throws {
    Log.line("mode: \(options.mode.rawValue), seconds: \(options.seconds), out: \(options.output)")
    Log.line("Chrome main PID(s) from NSRunningApplication: \(chromePIDs)")
    let processes = audioProcesses()

    if options.mode == .processTree {
      guard !chromePIDs.isEmpty else {
        throw SpikeError("Google Chrome is not running. Open Chrome and join the call first.")
      }
      tappedObjects =
        processes
        .filter { $0.isChromeFamily && descends($0.pid, from: chromePIDs) }
        .map(\.object)
      guard !tappedObjects.isEmpty else {
        throw SpikeError(
          "No Chrome process descending from Chrome's main PID has opened audio yet. "
            + "Join the Meet call (or play any sound in Chrome), then run again.")
      }
    }

    let chrome = processes.filter(\.isChromeFamily)
    Log.line("Chrome-family audio processes at start: \(chrome.count)")
    for process in chrome {
      knownChrome[process.object] = process
      Log.line("  " + describeProcess(process))
    }

    let description = makeTapDescription()
    Log.line("tap description: " + describeTap(description))
    try check(AudioHardwareCreateProcessTap(description, &tap), "AudioHardwareCreateProcessTap")
    let format = try readTapFormat(tap)
    Log.line("tap format: " + describeFormat(format))
    try io.sync { try configure(format) }
    try openFile()

    let aggregateDescription: [String: Any] = [
      kAudioAggregateDeviceNameKey: "Akkad tap spike",
      kAudioAggregateDeviceUIDKey: "dev.akkad.tap-spike.\(tapUUID.uuidString)",
      kAudioAggregateDeviceIsPrivateKey: true,
      kAudioAggregateDeviceTapAutoStartKey: true,
      kAudioAggregateDeviceTapListKey: [
        [kAudioSubTapUIDKey: tapUUID.uuidString, kAudioSubTapDriftCompensationKey: true]
      ],
    ]
    try check(
      AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregate),
      "AudioHardwareCreateAggregateDevice")

    addListeners()

    try check(
      AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate, io) {
        @Sendable [self] _, input, inputTime, _, _ in
        process(input, time: inputTime.pointee)
      }, "AudioDeviceCreateIOProcIDWithBlock")
    try check(AudioDeviceStart(aggregate, procID), "AudioDeviceStart")
    Log.line("default output: \(defaultOutputDeviceName())")
    Log.line("recording to \(options.output); Ctrl-C stops early")
  }

  private func makeTapDescription() -> CATapDescription {
    let description: CATapDescription
    switch options.mode {
    case .bundleIDs:
      description = CATapDescription()
      description.bundleIDs = Chrome.tapBundleIDs
      description.isProcessRestoreEnabled = true
    case .processTree:
      description = CATapDescription(monoMixdownOfProcesses: tappedObjects)
    }
    // Set explicitly in both modes: an exclusive tap with no processes would be a global tap,
    // and the spike would wrongly report that bundle IDs work.
    description.isExclusive = false
    description.isMixdown = true
    description.isMono = true
    description.isPrivate = true
    description.muteBehavior = .unmuted
    description.uuid = tapUUID
    description.name = "Akkad tap spike"
    return description
  }

  private func openFile() throws {
    let url = URL(fileURLWithPath: options.output)
    let settings: [String: Any] = [
      AVFormatIDKey: kAudioFormatLinearPCM,
      AVSampleRateKey: outputFormat.sampleRate,
      AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 16,
      AVLinearPCMIsFloatKey: false,
      AVLinearPCMIsBigEndianKey: false,
      AVLinearPCMIsNonInterleaved: false,
    ]
    let file = try AVAudioFile(
      forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    io.sync { self.file = file }
  }

  // MARK: IO (on `io`)

  /// Prepares the downmix and the resampler for the tap's current format.
  private func configure(_ format: AudioStreamBasicDescription) throws {
    guard format.mFormatID == kAudioFormatLinearPCM,
      format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32,
      format.mChannelsPerFrame > 0, format.mSampleRate > 0,
      let input = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: format.mSampleRate, channels: 1,
        interleaved: false),
      let converter = AVAudioConverter(from: input, to: outputFormat)
    else { throw SpikeError("Unsupported tap format: " + describeFormat(format)) }
    inputFormat = input
    self.converter = converter
    channels = Int(format.mChannelsPerFrame)
    isInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
  }

  private func process(_ list: UnsafePointer<AudioBufferList>, time: AudioTimeStamp) {
    guard !finished, let inputFormat, let converter, let file,
      let mono = downmix(list, format: inputFormat), let samples = mono.floatChannelData?[0]
    else { return }
    let frames = Int(mono.frameLength)

    var bufferPeak: Float = 0
    for index in 0..<frames { bufferPeak = max(bufferPeak, abs(samples[index])) }
    peak = max(peak, bufferPeak)
    windowPeak = max(windowPeak, bufferPeak)
    buffersReceived += 1

    // A tap delivers no buffers while its processes are silent; log those holes.
    if time.mFlags.contains(.hostTimeValid) {
      let start = AVAudioTime.seconds(forHostTime: time.mHostTime)
      if let lastBufferEnd, start - lastBufferEnd > 0.1 {
        Log.line(String(format: "gap: no buffers for %.0f ms", (start - lastBufferEnd) * 1000))
      }
      lastBufferEnd = start + Double(frames) / inputFormat.sampleRate
    }

    let ratio = outputFormat.sampleRate / inputFormat.sampleRate
    let capacity = AVAudioFrameCount(Double(frames) * ratio) + 64
    guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
      return
    }
    let feed = ConverterFeed(mono)
    var error: NSError?
    let status = converter.convert(to: output, error: &error) { _, inputStatus in
      guard let buffer = feed.take() else {
        inputStatus.pointee = .noDataNow
        return nil
      }
      inputStatus.pointee = .haveData
      return buffer
    }
    guard status != .error else {
      Log.line("convert failed: \(error?.localizedDescription ?? "unknown error")")
      return
    }
    guard output.frameLength > 0 else { return }
    do {
      try file.write(from: output)
      framesWritten += AVAudioFramePosition(output.frameLength)
    } catch {
      Log.line("write failed: \(error)")
    }
  }

  /// One mono copy of the tap's buffer. The IO buffer belongs to Core Audio and is reused.
  private func downmix(_ list: UnsafePointer<AudioBufferList>, format: AVAudioFormat)
    -> AVAudioPCMBuffer?
  {
    let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
    guard let first = buffers.first, let data = first.mData, first.mDataByteSize > 0 else {
      return nil
    }
    let floats = Int(first.mDataByteSize) / MemoryLayout<Float>.size
    let frames = isInterleaved ? floats / channels : floats
    guard frames > 0, frames <= 65_536,
      let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
      let target = mono.floatChannelData?[0]
    else { return nil }
    mono.frameLength = AVAudioFrameCount(frames)
    let source = data.assumingMemoryBound(to: Float.self)
    if channels == 1 {
      target.update(from: source, count: frames)
      return mono
    }
    let scale = 1 / Float(channels)
    for frame in 0..<frames {
      var sum: Float = 0
      for channel in 0..<channels {
        if isInterleaved {
          sum += source[frame * channels + channel]
        } else if channel < buffers.count, let samples = buffers[channel].mData {
          sum += samples.assumingMemoryBound(to: Float.self)[frame]
        }
      }
      target[frame] = sum * scale
    }
    return mono
  }

  // MARK: Events (on `events`)

  private func addListeners() {
    let system = AudioObjectID(kAudioObjectSystemObject)
    listen(system, kAudioHardwarePropertyProcessObjectList) { [self] in processesChanged() }
    listen(system, kAudioHardwarePropertyDefaultOutputDevice) {
      Log.line("default output changed: \(defaultOutputDeviceName())")
    }
    listen(system, kAudioHardwarePropertyServiceRestarted) {
      Log.line("coreaudiod restarted: this tap is gone; the spike does not rebuild it")
    }
    listen(tap, kAudioTapPropertyFormat) { [self] in tapFormatChanged() }
  }

  private func listen(
    _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
    _ handler: @escaping @Sendable () -> Void
  ) {
    var address = propertyAddress(selector)
    let block: AudioObjectPropertyListenerBlock = { @Sendable _, _ in handler() }
    let status = AudioObjectAddPropertyListenerBlock(object, &address, events, block)
    guard status == noErr else {
      let name = fourCharacterCode(OSStatus(bitPattern: selector))
      Log.line("could not listen for property\(name): OSStatus \(status)")
      return
    }
    listeners.append(Listener(object: object, selector: selector, block: block))
  }

  private func processesChanged() {
    let current = audioProcesses().filter(\.isChromeFamily)
    let currentObjects = Set(current.map(\.object))
    for process in current where knownChrome[process.object] == nil {
      knownChrome[process.object] = process
      Log.line("Chrome audio process appeared: " + describeProcess(process))
    }
    for (object, process) in knownChrome where !currentObjects.contains(object) {
      knownChrome[object] = nil
      Log.line("Chrome audio process went away: " + describeProcess(process))
    }
  }

  private func tapFormatChanged() {
    do {
      let format = try readTapFormat(tap)
      Log.line("tap format changed: " + describeFormat(format))
      // Only the resampler follows the new format; the tap itself is left as it is.
      io.async { [self] in
        do { try configure(format) } catch { Log.line("error: \(error)") }
      }
    } catch {
      Log.line("tap format changed, but reading it failed: \(error)")
    }
  }

  private func logStatus() {
    let (frames, buffers, window) = io.sync {
      defer { windowPeak = 0 }
      return (framesWritten, buffersReceived, windowPeak)
    }
    let chrome = audioProcesses().filter(\.isChromeFamily)
    let playing = chrome.filter(\.isPlaying)
    let playingInTap = playing.filter(isTapped)
    Log.line(
      String(format: "status: %.1f s written, %ld buffers, ", Double(frames) / 16_000, buffers)
        + "peak last 5 s \(decibels(window)), Chrome processes playing: \(playing.count) "
        + "(in tap: \(playingInTap.count))")
  }

  private func describeProcess(_ process: AudioProcess) -> String {
    "objectID=\(process.object) pid=\(process.pid) bundleID=\(process.bundleID) "
      + "parentPID=\(parentProcessID(process.pid).map { "\($0)" } ?? "?") "
      + "playing=\(process.isPlaying) inTap=\(isTapped(process))"
  }

  /// Whether the tap targets this process: by bundle ID, or by object ID in `processtree` mode.
  private func isTapped(_ process: AudioProcess) -> Bool {
    switch options.mode {
    case .bundleIDs: Chrome.tapBundleIDs.contains(process.bundleID)
    case .processTree: tappedObjects.contains(process.object)
    }
  }

  // MARK: Stop

  private func finish() {
    teardown()
    let (frames, buffers, overallPeak) = io.sync {
      finished = true
      file?.close()  // Finalises the WAV header before exit().
      file = nil
      return (framesWritten, buffersReceived, peak)
    }
    Log.line(
      "done: \(frames) frames written "
        + String(format: "(%.1f s at 16 kHz) ", Double(frames) / 16_000) + "to \(options.output)")
    Log.line("buffers received: \(buffers), peak level: \(decibels(overallPeak))")
    if buffers == 0 {
      Log.line(
        "hint: no buffers at all. Chrome was silent, the tap matched no process, "
          + "or the tap never started.")
    } else if overallPeak == 0 {
      Log.line(
        "hint: buffers were all zeros. Most likely System Audio Recording is not allowed for "
          + "your terminal app (System Settings > Privacy & Security).")
    }
  }

  private func teardown() {
    if aggregate != kAudioObjectUnknown, let procID {
      _ = AudioDeviceStop(aggregate, procID)
      _ = AudioDeviceDestroyIOProcID(aggregate, procID)
    }
    procID = nil
    for listener in listeners {
      var address = propertyAddress(listener.selector)
      _ = AudioObjectRemovePropertyListenerBlock(
        listener.object, &address, events, listener.block)
    }
    listeners = []
    if aggregate != kAudioObjectUnknown {
      _ = AudioHardwareDestroyAggregateDevice(aggregate)
      aggregate = AudioObjectID(kAudioObjectUnknown)
    }
    if tap != kAudioObjectUnknown {
      _ = AudioHardwareDestroyProcessTap(tap)
      tap = AudioObjectID(kAudioObjectUnknown)
    }
  }
}

// MARK: - Kit mode

/// What `--use-kit` and `--mic` have seen. The audio numbers use the chunks' capture times, so a
/// gap is a hole in the recorded audio, not a late delivery.
private struct KitStats {
  var chunks = 0
  var samples = 0
  var peak: Int16 = 0
  var longestGap: Duration = .zero
  var windowChunks = 0
  var windowPeak: Int16 = 0
  var windowLongestGap: Duration = .zero
  /// Capture time just after the last chunk's last sample.
  var lastEnd: ContinuousClock.Instant?
  var lastArrival: ContinuousClock.Instant?
}

private func dBFS(_ peak: Int16) -> String {
  decibels(Float(abs(Int32(peak))) / 32_768)
}

private func milliseconds(_ duration: Duration) -> Int {
  let components = duration.components
  return Int(components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000)
}

/// Records through an AkkadAudio capture: `ProcessTapCapture(target: .chrome)` for `--use-kit`
/// (Task 5, Step 5) or `MicCapture` for `--mic` (Task 6). It is the same capture code the app
/// uses. Writes the 16 kHz chunks to the WAV and logs every status change, every gap over 100 ms
/// and a status line every 5 s.
///
/// Threading: `stopping` and `sources` live on `events`; the stats behind a `Mutex`; the WAV
/// file only inside `record()`.
private final class KitRun: @unchecked Sendable {
  private let options: Options
  private let capture: any AudioCapture
  private let name: String
  private let events = DispatchQueue(label: "dev.akkad.tap-spike.kit")
  private let stats = Mutex(KitStats())
  private var sources: [any DispatchSourceProtocol] = []
  private var stopping = false
  private let format = AVAudioFormat(
    commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

  init(options: Options) {
    self.options = options
    if options.useMic {
      capture = MicCapture(echoCancellation: options.echoCancellation)
      name = "MicCapture(echoCancellation: \(options.echoCancellation))"
    } else {
      capture = ProcessTapCapture(target: .chrome)
      name = "ProcessTapCapture(target: .chrome)"
    }
  }

  func run() -> Never {
    Log.line(
      "\(options.useMic ? "mic" : "use-kit"): \(name), seconds: \(options.seconds), "
        + "out: \(options.output)")
    Task { await record() }

    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: events)
    sources.append(interrupt)
    interrupt.setEventHandler { @Sendable [self] in
      Log.line("Ctrl-C: stopping")
      stop()
    }
    interrupt.resume()

    let status = DispatchSource.makeTimerSource(queue: events)
    sources.append(status)
    status.schedule(deadline: .now() + 5, repeating: 5)
    status.setEventHandler { @Sendable [self] in logStatus() }
    status.resume()

    dispatchMain()
  }

  /// Arms the `--seconds` deadline once capture has started, so it never fires while a
  /// permission prompt is still open and `seconds` counts recorded audio. A Ctrl-C that came
  /// first is honoured now: the capture could not be stopped before it existed.
  private func capturing() {
    events.async { [self] in
      if stopping {
        Task { await capture.stop() }
        return
      }
      events.asyncAfter(deadline: .now() + options.seconds) { @Sendable [self] in
        Log.line("\(options.seconds) s elapsed: stopping")
        stop()
      }
    }
  }

  /// On `events`. The chunk stream finishes after `capture.stop()`, which ends `record()`.
  private func stop() {
    guard !stopping else { return }
    stopping = true
    Task { await capture.stop() }
  }

  private func record() async {
    let file: AVAudioFile
    do {
      file = try AVAudioFile(
        forWriting: URL(fileURLWithPath: options.output),
        settings: [
          AVFormatIDKey: kAudioFormatLinearPCM,
          AVSampleRateKey: 16_000,
          AVNumberOfChannelsKey: 1,
          AVLinearPCMBitDepthKey: 16,
          AVLinearPCMIsFloatKey: false,
          AVLinearPCMIsBigEndianKey: false,
          AVLinearPCMIsNonInterleaved: false,
        ], commonFormat: .pcmFormatInt16, interleaved: true)
    } catch {
      Log.line("error: cannot open \(options.output): \(error)")
      exit(1)
    }

    let statuses = Task { [capture] in
      for await status in capture.status { Log.line("capture status: \(status)") }
    }
    let chunks: AsyncStream<AudioChunk>
    do {
      chunks = try await capture.start()
    } catch is CancellationError {
      Log.line("stopped before capture started; removing the empty \(options.output)")
      file.close()
      try? FileManager.default.removeItem(atPath: options.output)
      exit(0)
    } catch {
      Log.line("error: \(name).start() failed: \(error)")
      // Let the status task print the failure it was just handed.
      try? await Task.sleep(for: .milliseconds(100))
      exit(1)
    }
    Log.line("capturing; Ctrl-C stops early")
    capturing()

    for await chunk in chunks {
      note(chunk)
      write(chunk, to: file)
    }
    file.close()  // Finalises the WAV header before exit().
    statuses.cancel()

    let total = stats.withLock { $0 }
    Log.line(
      "done: \(total.chunks) chunks, \(total.samples) samples "
        + String(format: "(%.1f s at 16 kHz) ", Double(total.samples) / 16_000)
        + "to \(options.output)")
    Log.line(
      "peak level: \(dBFS(total.peak)), longest gap: \(milliseconds(total.longestGap)) ms")
    exit(0)
  }

  private func note(_ chunk: AudioChunk) {
    let peak = chunk.samples.reduce(Int16(0)) { max($0, $1 == .min ? .max : abs($1)) }
    let duration = Duration.seconds(Double(chunk.samples.count) / chunk.sampleRate)
    let gap = stats.withLock { stats -> Duration in
      var gap = Duration.zero
      if let lastEnd = stats.lastEnd { gap = max(.zero, chunk.time - lastEnd) }
      stats.chunks += 1
      stats.samples += chunk.samples.count
      stats.peak = max(stats.peak, peak)
      stats.longestGap = max(stats.longestGap, gap)
      stats.windowChunks += 1
      stats.windowPeak = max(stats.windowPeak, peak)
      stats.windowLongestGap = max(stats.windowLongestGap, gap)
      stats.lastEnd = chunk.time + duration
      stats.lastArrival = .now
      return gap
    }
    if gap > .milliseconds(100) { Log.line("gap: no audio for \(milliseconds(gap)) ms") }
  }

  private func write(_ chunk: AudioChunk, to file: AVAudioFile) {
    let frames = AVAudioFrameCount(chunk.samples.count)
    guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
      let target = buffer.int16ChannelData?[0]
    else { return }
    buffer.frameLength = frames
    chunk.samples.withUnsafeBufferPointer { target.update(from: $0.baseAddress!, count: $0.count) }
    do {
      try file.write(from: buffer)
    } catch {
      Log.line("write failed: \(error)")
    }
  }

  private func logStatus() {
    let window = stats.withLock { stats -> KitStats in
      defer {
        stats.windowChunks = 0
        stats.windowPeak = 0
        stats.windowLongestGap = .zero
      }
      return stats
    }
    let silence = window.lastArrival.map { "\(milliseconds(.now - $0)) ms ago" } ?? "never"
    Log.line(
      "status: \(window.windowChunks) chunks in the last 5 s (\(window.chunks) total), "
        + "peak \(dBFS(window.windowPeak)), longest gap \(milliseconds(window.windowLongestGap)) "
        + "ms, last chunk \(silence)")
  }
}

// MARK: - Main

private let options = Options.parse(Array(ProcessInfo.processInfo.arguments.dropFirst()))
if options.useKit || options.useMic {
  KitRun(options: options).run()
} else {
  Spike(
    options: options,
    chromePIDs: NSRunningApplication.runningApplications(withBundleIdentifier: Chrome.bundleID)
      .map(\.processIdentifier)
  ).run()
}
