import Foundation
import Security
import Testing

@testable import AkkadCore

/// Probes once whether this machine/CI runner has a usable keychain. Headless runners often have
/// none, in which case the Keychain tests are skipped rather than failed.
private enum KeychainProbe {
  static let isAvailable: Bool = {
    let store = KeychainStore(service: "dev.akkad.keys.tests.probe.\(UUID().uuidString)")
    defer { try? store.set(nil, for: .anthropic) }
    do {
      try store.set("probe", for: .anthropic)
      return try store.get(.anthropic) == "probe"
    } catch {
      return false
    }
  }()
}

@Suite(.enabled(if: KeychainProbe.isAvailable, "No usable keychain on this machine"))
struct KeychainStoreTests {
  private func makeStore() -> KeychainStore {
    KeychainStore(service: "dev.akkad.keys.tests.\(UUID().uuidString)")
  }

  @Test func setGetDeleteRoundTrip() throws {
    let store = makeStore()
    defer {
      try? store.set(nil, for: .elevenLabs)
      try? store.set(nil, for: .anthropic)
    }

    #expect(try store.get(.elevenLabs) == nil)

    try store.set("xi-secret", for: .elevenLabs)
    #expect(try store.get(.elevenLabs) == "xi-secret")
    #expect(try store.get(.anthropic) == nil)

    try store.set("sk-ant-secret", for: .anthropic)
    #expect(try store.get(.anthropic) == "sk-ant-secret")
    #expect(try store.get(.elevenLabs) == "xi-secret")

    try store.set(nil, for: .elevenLabs)
    #expect(try store.get(.elevenLabs) == nil)
    #expect(try store.get(.anthropic) == "sk-ant-secret")
  }

  @Test func setOverwritesExistingValue() throws {
    let store = makeStore()
    defer { try? store.set(nil, for: .anthropic) }

    try store.set("first", for: .anthropic)
    try store.set("second", for: .anthropic)
    #expect(try store.get(.anthropic) == "second")
  }

  @Test func deletingMissingKeyDoesNotThrow() throws {
    let store = makeStore()
    try store.set(nil, for: .elevenLabs)
    #expect(try store.get(.elevenLabs) == nil)
  }

  @Test func servicesAreIsolated() throws {
    let a = makeStore()
    let b = makeStore()
    defer {
      try? a.set(nil, for: .anthropic)
      try? b.set(nil, for: .anthropic)
    }
    try a.set("in-a", for: .anthropic)
    #expect(try b.get(.anthropic) == nil)
  }

  @Test func presenceOfAStoredAndAMissingKey() throws {
    let store = makeStore()
    defer { try? store.set(nil, for: .anthropic) }
    try store.set("sk-ant-secret", for: .anthropic)
    #expect(store.presence(of: .anthropic) == .present)
    #expect(store.presence(of: .elevenLabs) == .missing)
  }
}

/// Runs everywhere (no keychain needed): how a Keychain status reads as a key's presence.
struct SecretPresenceTests {
  @Test func onlyItemNotFoundMeansMissing() {
    #expect(SecretPresence(status: errSecSuccess) == .present)
    #expect(SecretPresence(status: errSecItemNotFound) == .missing)
    // A locked Keychain, or one Akkad may not ask right now, is not a missing key.
    #expect(SecretPresence(status: errSecInteractionNotAllowed) == .unavailable)
    #expect(SecretPresence(status: errSecAuthFailed) == .unavailable)
    #expect(SecretPresence(status: errSecNotAvailable) == .unavailable)
  }
}
