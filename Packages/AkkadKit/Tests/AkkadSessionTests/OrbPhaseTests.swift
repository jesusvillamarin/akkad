import Testing

@testable import AkkadSession

/// Resolves the phase with everything quiet unless a test says otherwise.
private func resolve(
  _ status: SessionStatus = .listening, isDictating: Bool = false, isSayItWorking: Bool = false,
  isSuggesting: Bool = false, remoteLevel: Float = 0, micLevel: Float = 0
) -> OrbPhase {
  OrbPhase.resolve(
    status: status, isDictating: isDictating, isSayItWorking: isSayItWorking,
    isSuggesting: isSuggesting, remoteLevel: remoteLevel, micLevel: micLevel)
}

@Suite("OrbPhase")
struct OrbPhaseTests {
  @Test func errorIsAttention() {
    #expect(resolve(.error("boom")) == .attention)
    // Attention outranks everything else, dictation included.
    #expect(resolve(.error("boom"), isDictating: true, micLevel: 1) == .attention)
  }

  @Test func permissionIsAttention() {
    #expect(resolve(.permissionNeeded) == .attention)
  }

  @Test func reconnectingIsAttention() {
    #expect(resolve(.reconnecting) == .attention)
  }

  @Test func idleIsPaused() {
    #expect(resolve(.idle) == .paused)
    #expect(resolve(.starting) == .paused)
    // Paused outranks listening and working.
    #expect(resolve(.idle, isDictating: true, isSuggesting: true, micLevel: 1) == .paused)
  }

  @Test func dictatingIsListeningMe() {
    #expect(resolve(isDictating: true) == .listeningMe)
    #expect(resolve(isDictating: true, isSuggesting: true) == .listeningMe)
  }

  @Test func micLouderIsListeningMe() {
    #expect(resolve(remoteLevel: 0.1, micLevel: 0.4) == .listeningMe)
    // Louder than the remote but below the 0.15 floor: room noise, not speech.
    #expect(resolve(remoteLevel: 0, micLevel: 0.15) == .listeningThem)
    // Above the floor but not louder than the remote.
    #expect(resolve(remoteLevel: 0.5, micLevel: 0.4) == .listeningThem)
  }

  @Test func suggestingIsWorking() {
    #expect(resolve(isSuggesting: true) == .working)
    #expect(resolve(isSayItWorking: true) == .working)
    #expect(resolve(.waitingForCallApp, isSuggesting: true) == .working)
  }

  @Test func quietRunningIsListeningThem() {
    #expect(resolve(.listening) == .listeningThem)
    #expect(resolve(.waitingForCallApp) == .listeningThem)
    #expect(resolve(.listening, remoteLevel: 0.6, micLevel: 0.05) == .listeningThem)
  }
}
