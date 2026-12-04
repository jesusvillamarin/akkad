import AkkadCore
import CoreAudio
import Testing

@testable import AkkadAudio

private let chromeMain: pid_t = 100

private func process(
  _ objectID: AudioObjectID, pid: pid_t, bundleID: String?, parent: pid_t? = 1,
  playing: Bool = false
) -> AudioProcessInfo {
  AudioProcessInfo(
    objectID: objectID, pid: pid, bundleID: bundleID, parentPID: parent,
    isRunningOutput: playing)
}

/// The list from the founder's Meet run, plus unrelated apps.
private let meetCall = [
  process(10, pid: chromeMain, bundleID: "com.google.Chrome"),
  process(11, pid: 101, bundleID: "com.google.Chrome.helper", parent: chromeMain, playing: true),
  process(12, pid: 102, bundleID: "com.google.Chrome.helper.Renderer", parent: chromeMain),
  process(20, pid: 200, bundleID: "com.apple.Safari"),
  process(21, pid: 201, bundleID: "com.spotify.client", playing: true),
]

@Suite struct ProcessMatcherTests {
  @Test func keepsChromeHelpersAndDropsOtherApps() {
    let matched = ProcessMatcher.match(meetCall, target: .chrome)
    #expect(matched == [10, 11, 12])
    #expect(!matched.contains(20))  // com.apple.Safari
  }

  @Test func keepsBundlelessChildOfChromeMain() {
    let list =
      meetCall + [
        process(13, pid: 103, bundleID: nil, parent: chromeMain),
        process(14, pid: 104, bundleID: nil, parent: 200),  // Safari's child
        process(15, pid: 105, bundleID: nil, parent: nil),  // already exited
      ]
    #expect(ProcessMatcher.match(list, target: .chrome) == [10, 11, 12, 13])
  }

  @Test func keepsBundlelessGrandchildOfChrome() {
    let list = [
      process(10, pid: chromeMain, bundleID: "com.google.Chrome"),
      // Listed before its parent: matching must not depend on order.
      process(31, pid: 301, bundleID: nil, parent: 300),
      process(30, pid: 300, bundleID: nil, parent: chromeMain),
    ]
    #expect(ProcessMatcher.match(list, target: .chrome) == [10, 31, 30])
  }

  @Test func replacedHelperReturnsNewObjectID() {
    #expect(ProcessMatcher.match(meetCall, target: .chrome).contains(11))
    // The audio helper restarts: new PID, new Core Audio object.
    let restarted =
      meetCall.filter { $0.objectID != 11 } + [
        process(
          40, pid: 400, bundleID: "com.google.Chrome.helper", parent: chromeMain, playing: true)
      ]
    let matched = ProcessMatcher.match(restarted, target: .chrome)
    #expect(matched.contains(40))
    #expect(!matched.contains(11))
  }

  @Test func matchesOtherTargetsByTheirPrefixes() {
    let list = meetCall + [process(50, pid: 500, bundleID: "com.apple.WebKit.GPU")]
    #expect(ProcessMatcher.match(list, target: .safari) == [20, 50])
    #expect(ProcessMatcher.match(list, target: .zoom).isEmpty)
  }

  @Test func chromeTapBundleIDsAreTheVerifiedOnes() {
    #expect(
      TargetApp.chrome.tapBundleIDs == [
        "com.google.Chrome", "com.google.Chrome.helper", "com.google.Chrome.helper.Renderer",
      ])
    #expect(TargetApp.zoom.tapBundleIDs == ["us.zoom.xos"])
  }
}
