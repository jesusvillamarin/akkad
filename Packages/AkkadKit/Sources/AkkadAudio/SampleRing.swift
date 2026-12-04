import Synchronization

/// Where a slice came from, so the consumer can resample it and stamp its capture time.
struct SliceInfo: Equatable, Sendable {
  var sampleRate: Double
  /// Host time (`mach_absolute_time` ticks) of the IO buffer the slice was cut from.
  var hostTime: UInt64
  /// Frames between the start of that IO buffer and the start of this slice.
  var frameOffset: Int
  var frames: Int
}

/// A fixed-size FIFO of short mono slices between the tap's IO block (one producer) and the
/// consumer (one reader).
///
/// - Locking: one `Mutex` (os_unfair_lock), held for the copy of one IO buffer (~480 frames)
///   on the write side and one slice on the read side. A lock-free SPSC ring would avoid the
///   lock, but with one producer, one consumer and microsecond critical sections there is no
///   contention to speak of, and the lock keeps the index logic obviously correct.
/// - Allocation: all storage is allocated in `init`; `write` and `read` never allocate.
/// - Slicing: `write` cuts its input into slices of at most 20 ms (and `sliceCapacity`
///   frames), so the resampler is never fed more than 20 ms at once and its converter holds
///   back only a few samples.
/// - Overflow: when every slot is full, the oldest slice is dropped. Fresh audio matters more
///   than old audio for live captions. `droppedSlices` counts the losses.
final class SampleRing: @unchecked Sendable {
  let slotCount: Int
  let sliceCapacity: Int
  // Unchecked Sendable: `storage` is only touched inside `state.withLock`.
  private let storage: UnsafeMutablePointer<Float>
  private let state: Mutex<State>

  private struct State {
    var slices: [SliceInfo]
    /// Next slot to read.
    var head = 0
    var count = 0
    var dropped = 0
  }

  init(slotCount: Int = 512, sliceCapacity: Int = 1_024) {
    precondition(slotCount > 0 && sliceCapacity > 0)
    self.slotCount = slotCount
    self.sliceCapacity = sliceCapacity
    storage = .allocate(capacity: slotCount * sliceCapacity)
    storage.initialize(repeating: 0, count: slotCount * sliceCapacity)
    let empty = SliceInfo(sampleRate: 0, hostTime: 0, frameOffset: 0, frames: 0)
    state = Mutex(State(slices: Array(repeating: empty, count: slotCount)))
  }

  deinit {
    storage.deallocate()
  }

  /// The longest slice `write` cuts at this rate: 20 ms, capped by the slot size.
  func maxSliceFrames(sampleRate: Double) -> Int {
    max(1, min(sliceCapacity, Int(sampleRate * 0.02)))
  }

  /// Copies `frames` interleaved frames of `channels` channels, averaged to mono.
  func write(
    _ source: UnsafePointer<Float>, frames: Int, channels: Int, sampleRate: Double,
    hostTime: UInt64
  ) {
    guard frames > 0, channels > 0, sampleRate > 0 else { return }
    let sliceFrames = maxSliceFrames(sampleRate: sampleRate)
    let slotCount = slotCount
    let sliceCapacity = sliceCapacity
    let storage = storage
    state.withLock { state in
      var offset = 0
      while offset < frames {
        let length = min(sliceFrames, frames - offset)
        if state.count == slotCount {
          state.head = (state.head + 1) % slotCount
          state.count -= 1
          state.dropped += 1
        }
        let slot = (state.head + state.count) % slotCount
        let target = storage + slot * sliceCapacity
        if channels == 1 {
          target.update(from: source + offset, count: length)
        } else {
          let scale = 1 / Float(channels)
          for frame in 0..<length {
            let base = (offset + frame) * channels
            var sum: Float = 0
            for channel in 0..<channels { sum += source[base + channel] }
            target[frame] = sum * scale
          }
        }
        state.slices[slot] = SliceInfo(
          sampleRate: sampleRate, hostTime: hostTime, frameOffset: offset, frames: length)
        state.count += 1
        offset += length
      }
    }
  }

  /// Moves the oldest slice into `destination` (room for `sliceCapacity` floats).
  func read(into destination: UnsafeMutablePointer<Float>) -> SliceInfo? {
    let slotCount = slotCount
    let sliceCapacity = sliceCapacity
    let storage = storage
    return state.withLock { state -> SliceInfo? in
      guard state.count > 0 else { return nil }
      let slot = state.head
      let info = state.slices[slot]
      destination.update(from: storage + slot * sliceCapacity, count: info.frames)
      state.head = (slot + 1) % slotCount
      state.count -= 1
      return info
    }
  }

  /// Drops everything buffered and the loss count.
  func reset() {
    state.withLock { state in
      state.head = 0
      state.count = 0
      state.dropped = 0
    }
  }

  var bufferedSlices: Int { state.withLock { $0.count } }
  var droppedSlices: Int { state.withLock { $0.dropped } }
}
