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
- The island: Akkad shows as a small glass orb that reacts to the audio (cool hues for the
  other person, warm for you, a running highlight while it works, amber when something needs
  you). When someone speaks it opens into a capsule that shows the last few lines, your language
  large and theirs small, and shrinks back to the orb after a quiet spell. Click it to read the
  whole conversation. It doesn't take focus from the call (except while you type a "Say it for
  me" sentence) and respects Reduce Motion and Reduce Transparency.
- Settings, Display: **Notch** (default) puts the island at the top centre of the screen, around
  the MacBook notch, or just under the menu bar on a screen without one; **Floating** is an orb
  you drag anywhere, which remembers its place and opens toward the side with room. The change
  applies right away.
- Live translation of the other person, sentence by sentence, in the island. The menu and the
  expanded island show the session state, the language pair and the translator in use
  ("On-device" or "Claude").
- Call audio captured from the call app only, with Core Audio process taps (System Audio
  Recording permission), and a help screen when macOS is blocking it.
- Two speech engines: Cloud (ElevenLabs realtime speech-to-text, your own key) and On-device
  (Apple speech recognition, no key).
- On-device translation with Apple's Translation framework when the language packs are
  downloaded for both directions; Start offers the downloads. Otherwise Claude translates,
  with your Anthropic key.
- Reply suggestions and short notes on hard terms, with Claude (your Anthropic key), only when
  you press the island's Suggest button. Nothing is requested on its own. The replies appear one
  by one as bubbles under the island; click one to copy it. The request carries both sides of the
  conversation ("Them:" and "Me:"): the last 5 minutes word for word, plus a short rolling
  summary of everything older, written in the background by `claude-haiku-5-5`. The summary is
  kept in memory only, carried over when you pause and resume or restart, and dropped when you
  start a new conversation (or quit).
- Optional microphone transcription, with echo cancellation, so suggestions know what you said.
- "Say it for me": hold ⌥Space (or ⌃⇧Space when ⌥Space is taken), speak in your language, and the
  island shows the sentence to read aloud in theirs. Or click the island's translate button and
  type it; the cursor is in the field at once.
- Settings: API keys stored in the macOS Keychain, Claude model, microphone transcription, and
  an in-memory debug latency log.
- Developer tools: a process-tap spike, a speech-to-text latency benchmark and synthetic voice
  fixtures (generated with macOS `say`).
- Open-source project files: license, contributing guide, code of conduct, security policy,
  privacy policy, issue and pull request templates, CI workflow, architecture decision records.

### Changed

- Privacy policy: the latency log is memory-only; Copy is the only way text leaves the island;
  where translation runs depends on the installed language packs, not the engine; added the
  stored preferences (now including the floating orb's position), the unified-log diagnostics,
  the Anthropic connection set up ahead of the first request and Apple's model downloads. It
  says that suggestions are requested only when you press Suggest, with the last 5 minutes of
  the conversation and a rolling summary; that, with an Anthropic key, lines older than 3
  minutes are sent to `claude-haiku-5-5` every 2 minutes to update that summary, which is kept
  in memory only; and that the On-device engine downloads your own language's speech model when
  a session starts.
