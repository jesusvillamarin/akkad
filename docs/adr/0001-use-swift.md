# 1. Use Swift and native macOS frameworks

- Status: Accepted
- Date: 2026-12-03

## Context

Akkad must capture a call application's audio, transcribe and translate it, and show the result
in a floating panel that never steals focus from the call. Latency and a frictionless setup are
the top priorities. The candidates were a cross-platform shell (Electron or Tauri) with native
helpers, or a fully native macOS app.

Capture relies on Core Audio process taps, on-device speech recognition uses `SpeechAnalyzer`,
on-device translation uses the `Translation` framework, and the panel needs a non-activating
`NSPanel`. All of these are first-party macOS APIs.

## Decision

Build Akkad in Swift 6 (strict concurrency) with SwiftUI and AppKit, targeting macOS 26 and
newer. Put all non-UI logic in a local Swift package (`AkkadKit`) so it is testable with
`swift test`; the app target is a thin shell.

## Consequences

- Direct access to Core Audio taps, AVFoundation, Speech and Translation without bridges, and a
  small, fast, native app.
- macOS only. Windows and Linux are out of scope for v1.
- Requiring macOS 26 drops older systems but removes a second capture path and a cloud-only
  fallback.
- Contributors need a Mac and Xcode.
