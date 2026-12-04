# 2. Capture call audio with Core Audio process taps

- Status: Accepted
- Date: 2026-12-03

## Context

Akkad needs the audio of the remote participants in a call, while the user keeps hearing it
normally. Options considered:

- **Virtual audio device** (BlackHole, Loopback): needs a driver install and routing setup by
  the user; high friction.
- **ScreenCaptureKit audio capture**: requires the Screen Recording permission, which is a
  heavier and more alarming prompt for an audio-only need.
- **Core Audio process tap** (`CATapDescription`, macOS 14.2+; bundle-ID targeting and process
  restore on macOS 26): taps the audio of chosen processes, needs only the System Audio
  Recording permission, and can leave playback unmuted.

## Decision

Capture the remote lane with a Core Audio process tap: a mono mixdown, `muteBehavior =
.unmuted`, `isPrivate = true`, wrapped in a private aggregate device. Target the call app's
process family (Chrome plays audio from helper processes, not only the main process). The
microphone lane uses `AVAudioEngine` with voice processing enabled.

Whether `bundleIDs` alone catches Chrome's helper processes is unverified; a throwaway spike
settles it before the capture code is written.

## Consequences

- No driver install, one clear permission (System Audio Recording).
- There is no public API to read that permission; denied permission shows up as all-zero
  buffers, so the app must detect silence while the call app is playing and guide the user.
- The tap also contains other audio from the same browser (other tabs, notifications). This is
  documented, not filtered, in v1.
- Requires macOS 26 for process restore when Chrome helpers restart.
