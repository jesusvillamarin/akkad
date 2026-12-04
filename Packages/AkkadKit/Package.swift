// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "AkkadKit",
  platforms: [.macOS(.v26)],
  products: [
    .library(name: "AkkadCore", targets: ["AkkadCore"]),
    .library(name: "AkkadAudio", targets: ["AkkadAudio"]),
    .library(name: "AkkadSpeech", targets: ["AkkadSpeech"]),
    .library(name: "AkkadTranslation", targets: ["AkkadTranslation"]),
    .library(name: "AkkadAssist", targets: ["AkkadAssist"]),
    .library(name: "AkkadSession", targets: ["AkkadSession"]),
  ],
  targets: [
    // Shared models, settings, Keychain, logging. Depends on nothing.
    .target(name: "AkkadCore"),
    .target(name: "AkkadAudio", dependencies: ["AkkadCore"]),
    .target(name: "AkkadSpeech", dependencies: ["AkkadCore", "AkkadAudio"]),
    .target(name: "AkkadTranslation", dependencies: ["AkkadCore", "AkkadAssist"]),
    .target(name: "AkkadAssist", dependencies: ["AkkadCore"]),
    // Orchestrates a live session; the only module that sees all the others.
    .target(
      name: "AkkadSession",
      dependencies: [
        "AkkadCore", "AkkadAudio", "AkkadSpeech", "AkkadTranslation", "AkkadAssist",
      ]
    ),

    .testTarget(name: "AkkadCoreTests", dependencies: ["AkkadCore"]),
    .testTarget(name: "AkkadAudioTests", dependencies: ["AkkadAudio"]),
    .testTarget(name: "AkkadSpeechTests", dependencies: ["AkkadSpeech", "AkkadAudio"]),
    .testTarget(
      name: "AkkadTranslationTests", dependencies: ["AkkadTranslation", "AkkadAssist", "AkkadCore"]),
    .testTarget(name: "AkkadAssistTests", dependencies: ["AkkadAssist", "AkkadCore"]),
    .testTarget(
      name: "AkkadSessionTests",
      dependencies: [
        "AkkadSession", "AkkadCore", "AkkadAudio", "AkkadSpeech", "AkkadTranslation", "AkkadAssist",
      ]
    ),
  ],
  swiftLanguageModes: [.v6]
)
