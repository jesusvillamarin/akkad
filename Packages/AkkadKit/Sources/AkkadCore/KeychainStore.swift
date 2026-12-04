import Foundation
import Security

/// Names of the secrets Akkad stores.
public enum SecretKey: String, Sendable {
  case elevenLabs
  case anthropic
}

/// Storage for API keys. Values are never logged and never written to disk by Akkad itself.
public protocol SecretStore: Sendable {
  func get(_ key: SecretKey) throws -> String?
  /// Stores `value` for `key`, or deletes the entry when `value` is `nil`.
  func set(_ value: String?, for key: SecretKey) throws
}

public enum KeychainError: Error, Equatable, Sendable {
  /// A Security framework call failed with this `OSStatus`.
  case unexpectedStatus(OSStatus)
  /// The stored item could not be decoded as UTF-8.
  case invalidData
}

/// `SecretStore` backed by the macOS Keychain (generic passwords, one item per `SecretKey`).
public struct KeychainStore: SecretStore {
  private let service: String

  public init(service: String = "dev.akkad.keys") {
    self.service = service
  }

  public func get(_ key: SecretKey) throws -> String? {
    var query = baseQuery(for: key)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne

    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    switch status {
    case errSecSuccess:
      guard let data = result as? Data, let string = String(data: data, encoding: .utf8) else {
        throw KeychainError.invalidData
      }
      return string
    case errSecItemNotFound:
      return nil
    default:
      throw KeychainError.unexpectedStatus(status)
    }
  }

  public func set(_ value: String?, for key: SecretKey) throws {
    guard let value else {
      let status = SecItemDelete(baseQuery(for: key) as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw KeychainError.unexpectedStatus(status)
      }
      return
    }

    let data = Data(value.utf8)
    let updateStatus = SecItemUpdate(
      baseQuery(for: key) as CFDictionary,
      [kSecValueData as String: data] as CFDictionary
    )
    switch updateStatus {
    case errSecSuccess:
      return
    case errSecItemNotFound:
      var attributes = baseQuery(for: key)
      attributes[kSecValueData as String] = data
      attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
      let addStatus = SecItemAdd(attributes as CFDictionary, nil)
      guard addStatus == errSecSuccess else {
        throw KeychainError.unexpectedStatus(addStatus)
      }
    default:
      throw KeychainError.unexpectedStatus(updateStatus)
    }
  }

  private func baseQuery(for key: SecretKey) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: key.rawValue,
    ]
  }
}
