import Testing

@testable import AkkadAudio

private func write(_ ring: SampleRing, _ samples: [Float], channels: Int = 1, rate: Double) {
  samples.withUnsafeBufferPointer {
    ring.write(
      $0.baseAddress!, frames: samples.count / channels, channels: channels, sampleRate: rate,
      hostTime: 1_000)
  }
}

private func readAll(_ ring: SampleRing) -> [(SliceInfo, [Float])] {
  let buffer = UnsafeMutablePointer<Float>.allocate(capacity: ring.sliceCapacity)
  defer { buffer.deallocate() }
  var slices: [(SliceInfo, [Float])] = []
  while let info = ring.read(into: buffer) {
    slices.append((info, Array(UnsafeBufferPointer(start: buffer, count: info.frames))))
  }
  return slices
}

@Suite struct SampleRingTests {
  @Test func cutsLargeBuffersIntoSlicesOfAtMost20ms() {
    let ring = SampleRing(slotCount: 16, sliceCapacity: 1_024)
    let samples = (0..<2_000).map(Float.init)  // ~42 ms at 48 kHz
    write(ring, samples, rate: 48_000)
    let slices = readAll(ring)
    #expect(slices.map(\.0.frames) == [960, 960, 80])
    #expect(slices.map(\.0.frameOffset) == [0, 960, 1_920])
    #expect(slices.allSatisfy { $0.0.sampleRate == 48_000 && $0.0.hostTime == 1_000 })
    #expect(slices.flatMap(\.1) == samples)
  }

  @Test func keepsTenMillisecondBuffersWhole() {
    let ring = SampleRing(slotCount: 16, sliceCapacity: 1_024)
    write(ring, [Float](repeating: 0.5, count: 480), rate: 48_000)
    #expect(readAll(ring).map(\.0.frames) == [480])
  }

  @Test func wrapsAroundInOrder() {
    let ring = SampleRing(slotCount: 4, sliceCapacity: 8)
    for round in 0..<5 {
      for value in 0..<3 { write(ring, [Float(round * 10 + value)], rate: 100) }
      #expect(readAll(ring).map { $0.1 } == (0..<3).map { [Float(round * 10 + $0)] })
    }
    #expect(ring.droppedSlices == 0)
  }

  @Test func overflowDropsTheOldestSlices() {
    let ring = SampleRing(slotCount: 4, sliceCapacity: 8)
    for value in 0..<6 { write(ring, [Float(value)], rate: 100) }
    #expect(ring.droppedSlices == 2)
    #expect(readAll(ring).map { $0.1 } == [[2], [3], [4], [5]])
  }

  @Test func averagesInterleavedChannelsToMono() {
    let ring = SampleRing(slotCount: 4, sliceCapacity: 8)
    write(ring, [1, 0, 0.5, 0.5, -1, 1], channels: 2, rate: 48_000)
    let slices = readAll(ring)
    #expect(slices.map(\.0.frames) == [3])
    #expect(slices.first?.1 == [0.5, 0.5, 0])
  }

  @Test func resetEmptiesTheRing() {
    let ring = SampleRing(slotCount: 2, sliceCapacity: 8)
    for value in 0..<3 { write(ring, [Float(value)], rate: 100) }
    ring.reset()
    #expect(ring.bufferedSlices == 0)
    #expect(ring.droppedSlices == 0)
    #expect(readAll(ring).isEmpty)
  }
}
