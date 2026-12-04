import Foundation

extension Locale.Language {
  /// English name plus minimal code, for prompts and logs: "Spanish (es)". Falls back to the
  /// bare code when Foundation has no English name for it.
  public var displayNameInEnglish: String {
    let code = minimalIdentifier
    let name = Locale(identifier: "en").localizedString(forIdentifier: code)
    guard let name, !name.isEmpty, name != code else { return code }
    return "\(name) (\(code))"
  }
}
