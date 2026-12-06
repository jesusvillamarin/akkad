import Testing

@testable import AkkadSession

private let frame = 1.0 / 60
private let voice = LaneLevels(level: 0.6, bands: AudioBands(low: 0.5, mid: 0.7, high: 0.4))

/// Advances `motion` frame by frame for `seconds`, and returns every morph along the way.
@discardableResult
private func run(
  _ motion: inout OrbMotion, _ phase: OrbPhase, seconds: Double, remote: LaneLevels = .zero,
  mic: LaneLevels = .zero
) -> [OrbMorph] {
  var morphs: [OrbMorph] = []
  for _ in 0..<Int((seconds / frame).rounded()) {
    motion.advance(by: frame, phase: phase, remote: remote, mic: mic)
    morphs.append(motion.morph)
  }
  return morphs
}

/// A motion that shows the other person's wave, fully open.
private func speakingThem() -> OrbMotion {
  var motion = OrbMotion(phase: .listeningThem)
  run(&motion, .listeningThem, seconds: 0.6, remote: voice)
  return motion
}

private func isDots(_ morph: OrbMorph) -> Bool {
  morph.gather == 0 && morph.stretch == 0 && morph.open == 0 && morph.anchor == 0
}

private func isWave(_ morph: OrbMorph) -> Bool {
  morph.open == 1 && morph.stretch == 1 && morph.gather == 1 && morph.anchor == 0
}

@Suite("OrbMotion")
struct OrbMotionTests {
  @Test func startsAsDots() {
    let motion = OrbMotion(phase: .listeningThem)
    #expect(isDots(motion.morph))
    #expect(!motion.isSpeaking)
  }

  @Test func listeningInSilenceStaysDots() {
    var motion = OrbMotion(phase: .listeningThem)
    let morphs = run(&motion, .listeningThem, seconds: 2, remote: LaneLevels(level: 0.05))
    #expect(morphs.allSatisfy(isDots))
  }

  @Test func speechOpensTheWaveInHalfASecondThroughOneDropAndALine() {
    var motion = OrbMotion(phase: .listeningThem)
    let morphs = run(&motion, .listeningThem, seconds: 0.5, remote: voice)
    #expect(isWave(morphs.last!))
    // The drops gather into one before it stretches, and the line is whole before it opens.
    let firstStretch = morphs.firstIndex { $0.stretch > 0 }!
    let firstOpen = morphs.firstIndex { $0.open > 0 }!
    #expect(morphs[firstStretch].gather > 0.9)
    #expect(morphs[firstOpen].stretch > 0.9)
    // Continuous: no step between frames is bigger than a frame's share of the morph.
    for (before, after) in zip(morphs, morphs.dropFirst()) {
      #expect(abs(after.gather - before.gather) < 0.15)
      #expect(abs(after.stretch - before.stretch) < 0.15)
      #expect(abs(after.open - before.open) < 0.15)
    }
  }

  @Test func holdingTheDropsGatheredMergesThemInAQuarterSecondAndReleaseBloomsThem() {
    var motion = OrbMotion(phase: .listeningThem)
    motion.holdsGathered = true
    let merging = run(&motion, .listeningThem, seconds: 0.3)
    #expect(merging.first!.gather < 0.5)
    #expect(merging.last!.gather == 1)
    // One drop, not a line: nothing stretched, nothing open.
    #expect(merging.allSatisfy { $0.stretch == 0 && $0.open == 0 })
    // Smooth: no frame jumps.
    for (before, after) in zip(merging, merging.dropFirst()) {
      #expect(abs(after.gather - before.gather) < 0.15)
    }
    #expect(motion.needsFullFrameRate == false)
    motion.holdsGathered = false
    #expect(motion.needsFullFrameRate)
    let blooming = run(&motion, .listeningThem, seconds: 0.3)
    #expect(blooming.last!.gather == 0)
    #expect(!motion.needsFullFrameRate)
  }

  @Test func aShortPauseFlattensTheWaveButKeepsIt() {
    var motion = speakingThem()
    let morphs = run(&motion, .listeningThem, seconds: 1.4)
    #expect(morphs.allSatisfy(isWave))
    #expect(motion.isSpeaking)
    #expect(motion.morph.level < 0.01)
  }

  @Test func aLongPauseReturnsToDotsThroughTheLineAndOneSpot() {
    var motion = speakingThem()
    run(&motion, .listeningThem, seconds: 1.5)
    #expect(!motion.isSpeaking)
    let morphs = run(&motion, .listeningThem, seconds: 1.0)
    #expect(isDots(morphs.last!))
    // Flattens first, then the highlight runs, then the line drains into one spot at the
    // end, then the drops bloom from there back to the centre.
    let flat = morphs.firstIndex { $0.open == 0 }!
    let glint = morphs.firstIndex { $0.glint > 0.5 }!
    let spot = morphs.firstIndex { $0.stretch == 0 }!
    let bloom = morphs.firstIndex { $0.gather < 1 }!
    #expect(glint < spot)
    #expect(flat <= spot)
    #expect(spot <= bloom)
    #expect(morphs[spot].anchor > 0.4)
    #expect(morphs[spot].sweep == 1)
  }

  @Test func speechDuringTheReturnRetracesToTheWave() {
    var motion = speakingThem()
    run(&motion, .listeningThem, seconds: 1.5)
    run(&motion, .listeningThem, seconds: 0.7)
    #expect(motion.morph.gather < 1)  // Mid-bloom.
    let morphs = run(&motion, .listeningThem, seconds: 0.5, remote: voice)
    #expect(isWave(morphs.last!))
    // Back the way it came: never through the resting dots.
    #expect(!morphs.contains(where: isDots))
    for (before, after) in zip(morphs, morphs.dropFirst()) {
      #expect(after.gather >= before.gather)
      #expect(after.open >= before.open)
    }
  }

  @Test func workingLeavesTheWaveAtOnce() {
    var motion = speakingThem()
    motion.advance(by: frame, phase: .working, remote: voice, mic: .zero)
    #expect(!motion.isSpeaking)
    run(&motion, .working, seconds: 1.0)
    #expect(motion.morph.open == 0)
    #expect(motion.morph.stretch == 0)
  }

  @Test func thinkingGathersAndBurstsOnALoop() {
    var motion = OrbMotion(phase: .working)
    let morphs = run(&motion, .working, seconds: OrbMotion.thinkingSeconds * 2)
    let loop = Int((OrbMotion.thinkingSeconds / frame).rounded())
    let first = morphs.prefix(loop).map(\.gather)
    #expect(first.max()! > 0.99)
    #expect(first.min()! < 0.01)
    for index in stride(from: 0, to: loop, by: 7) {
      #expect(abs(morphs[index].gather - morphs[index + loop].gather) < 0.02)
    }
  }

  @Test func theTintFollowsTheSpeakerThroughTheHold() {
    var motion = OrbMotion(phase: .listeningMe)
    run(&motion, .listeningMe, seconds: 0.6, mic: voice)
    #expect(motion.morph.tint == 1)
    // The user stops: the phase flips back to them at once, but it is still the user's wave.
    run(&motion, .listeningThem, seconds: 1.0)
    #expect(motion.morph.tint == 1)
    // The other person answers: same wave, the tint crossfades.
    let morphs = run(&motion, .listeningThem, seconds: 0.4, remote: voice)
    #expect(morphs.allSatisfy(isWave))
    #expect(motion.morph.tint == 0)
    #expect(morphs.contains { $0.tint > 0.2 && $0.tint < 0.8 })
  }

  @Test func theWaveFollowsTheSpeakersBands() {
    var motion = speakingThem()
    run(&motion, .listeningThem, seconds: 0.5, remote: voice)
    #expect(abs(motion.morph.level - 0.6) < 0.02)
    #expect(abs(motion.morph.mid - 0.7) < 0.02)
    #expect(abs(motion.morph.low - 0.5) < 0.02)
  }

  @Test func clocksAccumulateWithoutJumps() {
    var motion = speakingThem()
    let before = motion.morph
    // A sudden jump in loudness changes the wave's speed, not its position.
    motion.advance(by: frame, phase: .listeningThem, remote: LaneLevels(level: 1), mic: .zero)
    #expect(motion.morph.wave - before.wave < frame * 4)
    #expect(motion.morph.wave > before.wave)
    // A long gap between frames (the timeline paused) is clamped to a short step.
    let resumed = motion.morph.drift
    motion.advance(by: 30, phase: .listeningThem, remote: .zero, mic: .zero)
    #expect(motion.morph.drift - resumed <= OrbMotion.maximumStep * OrbMotion.driftRate + 1e-9)
  }

  /// With no session the orb is all there is on screen: it floats, it doesn't freeze.
  @Test func thePausedOrbKeepsDrifting() {
    var motion = OrbMotion(phase: .paused)
    let start = motion.morph.drift
    run(&motion, .paused, seconds: 2)
    #expect(motion.morph.drift - start > 3)
  }

  @Test func pausedDimsAndAttentionPulses() {
    var motion = OrbMotion(phase: .listeningThem)
    run(&motion, .paused, seconds: 1)
    #expect(motion.morph.dim == 1)
    run(&motion, .attention, seconds: 2)
    #expect(motion.morph.attention == 1)
    let pulses = run(&motion, .attention, seconds: 2).map(\.pulse)
    #expect(pulses.max()! > 0.95 && pulses.min()! < 0.05)
  }

  @Test func onlyTransitionsAndSpeechNeedTheFullFrameRate() {
    var motion = OrbMotion(phase: .listeningThem)
    run(&motion, .listeningThem, seconds: 1)
    #expect(!motion.needsFullFrameRate)
    run(&motion, .listeningThem, seconds: 0.2, remote: voice)
    #expect(motion.needsFullFrameRate)
  }

  @Test func aStillFrameShowsThePhaseWithoutMotion() {
    #expect(isDots(OrbMotion.still(.listeningThem).morph))
    #expect(OrbMotion.still(.working).morph.gather == 1)
    #expect(OrbMotion.still(.attention).morph.attention == 1)
    #expect(OrbMotion.still(.paused).morph.dim == 1)
    #expect(OrbMotion.still(.listeningMe).morph.tint == 1)
    #expect(OrbMotion.still(.listeningThem).morph.level == 0)
  }

  @Test func shaderParametersFollowTheShadersOrder() {
    var morph = OrbMorph()
    morph.gather = 0.25
    morph.tint = 0.75
    morph.pulse = 0.5
    let parameters = morph.shaderParameters(extent: 1.375, halo: 0.2)
    #expect(parameters.count == 21)
    #expect(parameters[0] == 1.375)
    #expect(parameters[3] == 0.25)
    #expect(parameters[13] == 0.75)
    #expect(parameters[17] == 0.5)
    #expect(parameters[18] == 0.2)
    #expect(parameters[19] == Float(OrbMorph.lineHalfLength))
    #expect(parameters[20] == Float(OrbMorph.dropRadius))
  }
}
