// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "latency-bench",
  platforms: [.macOS(.v26)],
  dependencies: [.package(path: "../../Packages/AkkadKit")],
  targets: [
    .executableTarget(
      name: "latency-bench",
      dependencies: [
        .product(name: "AkkadCore", package: "AkkadKit"),
        .product(name: "AkkadAudio", package: "AkkadKit"),
        .product(name: "AkkadSpeech", package: "AkkadKit"),
        .product(name: "AkkadTranslation", package: "AkkadKit"),
      ],
      path: "Sources"
    )
  ],
  swiftLanguageModes: [.v6]
)
