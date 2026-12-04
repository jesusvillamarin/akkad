# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Settings lists the Claude models your Anthropic key can use and lets you pick the effort
  level (Low by default, the fastest for live suggestions). Levels a model doesn't accept are
  hidden; translation by Claude always uses the lowest level.
- Menu bar app for macOS 26: pick the languages (English, Spanish, Portuguese), the call app
  and the engine, then Start. Google Chrome (Google Meet) is the verified call app; the others
  are marked "untested".
- Live translation of the other person, sentence by sentence, in a floating panel that doesn't
  take focus from the call (except while you type a "Say it for me" sentence). The status bar
  shows the session state, the language pair and the translator in use ("On-device" or
  "Claude").
- Call audio captured from the call app only, with Core Audio process taps (System Audio
  Recording permission), and a help screen when macOS is blocking it.
- Two speech engines: Cloud (ElevenLabs realtime speech-to-text, your own key) and On-device
  (Apple speech recognition, no key).
- On-device translation with Apple's Translation framework when the language packs are
  downloaded for both directions; Start offers the downloads. Otherwise Claude translates,
  with your Anthropic key.
- Reply suggestions and short notes on hard terms for each of the other person's turns, with
  Claude (your Anthropic key). They are requested early, at the other person's pauses (up to 3
  times per turn), and at the end of the turn when the text changed. Click a suggestion to copy
  it.
- Optional microphone transcription, with echo cancellation, so suggestions know what you said.
- "Say it for me": hold ⌥Space (or ⌃⇧Space when ⌥Space is taken) or the panel's mic button,
  speak in your language, and the panel shows the sentence to read aloud in theirs. You can also
  type it.
- Settings: API keys stored in the macOS Keychain, Claude model, microphone transcription, and
  an in-memory debug latency log.
- Developer tools: a process-tap spike, a speech-to-text latency benchmark and synthetic voice
  fixtures (generated with macOS `say`).
- Open-source project files: license, contributing guide, code of conduct, security policy,
  privacy policy, issue and pull request templates, CI workflow, architecture decision records.

### Changed

- Privacy policy: the latency log is memory-only; Copy is the only way text leaves the panel;
  where translation runs depends on the installed language packs, not the engine; added the
  stored preferences, the unified-log diagnostics, the Anthropic connection set up ahead of the
  first request and Apple's model downloads. It now says that suggestions are requested at
  pauses as well as at the end of a turn, possibly several times per turn, and that the
  On-device engine downloads your own language's speech model when a session starts.
