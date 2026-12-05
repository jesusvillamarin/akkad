import AkkadCore
import AkkadSession
import Foundation
import SwiftUI

/// The languages offered in session setup (M1).
enum SupportedLanguage: String, CaseIterable, Identifiable {
  case en, es, pt

  var id: String { rawValue }

  var language: Locale.Language { Locale.Language(identifier: rawValue) }

  var name: String {
    switch self {
    case .en: "English"
    case .es: "Spanish"
    case .pt: "Portuguese"
    }
  }

  /// The setup option for `language`, if it is one of ours.
  init?(_ language: Locale.Language) {
    guard let code = language.languageCode?.identifier else { return nil }
    self.init(rawValue: code)
  }
}

extension Locale.Language {
  /// "EN", "ES": short code for the menu and the status line.
  var shortCode: String {
    (languageCode?.identifier ?? minimalIdentifier).uppercased()
  }

  /// "English", or the code when the language is not one of ours.
  var setupName: String {
    SupportedLanguage(self)?.name ?? minimalIdentifier
  }
}

extension TargetApp {
  /// Full name for pickers.
  var displayName: String {
    switch self {
    case .chrome: "Google Chrome"
    case .arc: "Arc"
    case .brave: "Brave"
    case .edge: "Microsoft Edge"
    case .safari: "Safari"
    case .zoom: "Zoom"
    case .teams: "Microsoft Teams"
    case .slack: "Slack"
    case .facetime: "FaceTime"
    }
  }

  /// Short name for the status line.
  var shortName: String {
    switch self {
    case .chrome: "Chrome"
    case .edge: "Edge"
    case .teams: "Teams"
    default: displayName
    }
  }
}

extension Engine {
  static let allEngines: [Engine] = [.cloud, .onDevice]

  var displayName: String {
    switch self {
    case .cloud: "Cloud"
    case .onDevice: "On-device"
    }
  }
}

extension SessionStatus {
  /// Whether Suggest works in this status: the session is running and settled.
  var acceptsSuggestions: Bool {
    switch self {
    case .listening, .waitingForCallApp: true
    default: false
    }
  }

  /// Short status label for the island and the menu.
  var label: String {
    switch self {
    case .idle: "Stopped"
    case .starting: "Starting…"
    case .listening: "Listening"
    case .waitingForCallApp: "Waiting for call app"
    case .reconnecting: "Reconnecting…"
    case .permissionNeeded: "Permission needed"
    case .error: "Error"
    }
  }

  var dotColor: Color {
    switch self {
    case .idle: .secondary
    case .starting, .waitingForCallApp: .yellow
    case .listening: .green
    case .reconnecting: .orange
    case .permissionNeeded, .error: .red
    }
  }

  var errorMessage: String? {
    if case .error(let message) = self { return message }
    return nil
  }
}
