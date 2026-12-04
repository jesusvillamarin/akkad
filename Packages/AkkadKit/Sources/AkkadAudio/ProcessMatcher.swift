import AkkadCore
import CoreAudio

/// Picks the audio processes that belong to a target app.
///
/// A process belongs to the app when its bundle ID starts with one of the app's
/// `bundleIDPrefixes`, or when it has no bundle ID and its parent is a process that belongs to
/// the app (typically the app's main process), directly or through other such processes.
/// Pure: the result depends only on the list passed in, so a helper that restarts with a new PID
/// simply shows up as its new object ID on the next call.
///
/// The tap itself targets bundle IDs (see `ProcessTapCapture`); the matcher drives
/// `appIsPlaying`, the waiting-for-app status and diagnostics.
public enum ProcessMatcher {
  public static func match(_ procs: [AudioProcessInfo], target: TargetApp) -> [AudioObjectID] {
    let prefixes = target.bundleIDPrefixes
    var matched = procs.map { process in
      guard let bundleID = process.bundleID else { return false }
      return prefixes.contains { bundleID.hasPrefix($0) }
    }
    var parents = Set(procs.indices.filter { matched[$0] }.map { procs[$0].pid })
    // Bundle-less descendants: repeat until no new process joins (a short chain at most).
    var changed = true
    while changed {
      changed = false
      for (index, process) in procs.enumerated() where !matched[index] {
        guard process.bundleID == nil, let parent = process.parentPID, parents.contains(parent)
        else { continue }
        matched[index] = true
        parents.insert(process.pid)
        changed = true
      }
    }
    return procs.indices.filter { matched[$0] }.map { procs[$0].objectID }
  }
}
