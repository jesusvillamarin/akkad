import AppKit
import SwiftUI

/// Shown in the island when the call app is playing but Akkad hears only silence: System Audio
/// Recording is almost certainly off for Akkad.
struct PermissionHelpView: View {
  /// System Settings › Privacy & Security › Screen & System Audio Recording.
  static let settingsURL = URL(
    string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!

  /// A session is starting or stopping: Restart waits.
  let isBusy: Bool
  let onRestart: () -> Void
  /// Space around the content: the island supplies its own.
  var padding: CGFloat = 14

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Label("Akkad can't hear the call", systemImage: "speaker.slash")
        .font(.headline)
      Text(
        """
        Turn on Akkad under System Audio Recording Only in System Settings › Privacy & \
        Security › Screen & System Audio Recording. Then restart listening.
        """
      )
      .font(.callout)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      HStack {
        Button("Open System Settings") {
          NSWorkspace.shared.open(Self.settingsURL)
        }
        Button("Restart Listening", action: onRestart)
          .disabled(isBusy)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .padding(padding)
  }
}
