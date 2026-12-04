// swift-tools-version: 6.2
import PackageDescription

// Embedding Info.plist gives the binary an NSAudioCaptureUsageDescription, so macOS shows the
// "System Audio Recording" prompt. The path is absolute so it works from any working directory.
let infoPlist = Context.packageDirectory + "/Info.plist"

let package = Package(
  name: "tap-spike",
  platforms: [.macOS(.v26)],
  dependencies: [
    // Only the `--use-kit` mode uses it; the bundleids and processtree modes stay standalone.
    .package(path: "../../Packages/AkkadKit")
  ],
  targets: [
    // Throwaway spike for M1 Task 2, plus the Task 5 manual check of AkkadAudio's capture.
    .executableTarget(
      name: "tap-spike",
      dependencies: [
        .product(name: "AkkadAudio", package: "AkkadKit"),
        .product(name: "AkkadCore", package: "AkkadKit"),
      ],
      path: "Sources",
      linkerSettings: [
        .unsafeFlags([
          "-Xlinker", "-sectcreate",
          "-Xlinker", "__TEXT",
          "-Xlinker", "__info_plist",
          "-Xlinker", infoPlist,
        ])
      ]
    )
  ],
  swiftLanguageModes: [.v6]
)
