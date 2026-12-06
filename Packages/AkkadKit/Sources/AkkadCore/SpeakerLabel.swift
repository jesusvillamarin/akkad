import Foundation

/// How the island names who said a line, in the user's language.
public enum SpeakerLabel {
  /// "Ellos" and "Tú" for a Spanish speaker, "Eles" and "Você" in Portuguese, and "Them" and
  /// "You" in English and any other language.
  public static func text(for speaker: Speaker, in language: Locale.Language) -> String {
    let names: (them: String, me: String) =
      switch language.languageCode?.identifier {
      case "es": ("Ellos", "Tú")
      case "pt": ("Eles", "Você")
      default: ("Them", "You")
      }
    return speaker == .me ? names.me : names.them
  }
}
