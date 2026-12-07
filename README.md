# Akkad

**Live translation for your calls, in a tiny orb at the top of your screen.**

<p align="center">
  <img src="docs/assets/akkad-island.gif" width="640" alt="Akkad's orb near the notch: its drops boil, build the translation card out of light, and fold back into the orb">
</p>

Akkad is a native macOS app that translates a Google Meet call as it happens. You hear the other
person as usual; Akkad shows their words translated, sentence by sentence, in a small orb near
the notch that opens into a card. It explains hard terms, suggests what you could say next, and,
when you'd rather speak your own language, lets you hold a key, talk, and read the translated
sentence aloud.

[![CI](https://github.com/jesusvillamarin/akkad/actions/workflows/ci.yml/badge.svg)](https://github.com/jesusvillamarin/akkad/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![macOS 26+](https://img.shields.io/badge/macOS-26%2B-black)
![Swift 6.2](https://img.shields.io/badge/Swift-6.2-orange)

> **Status: pre-alpha.** Akkad is under active development and nothing is released yet. Expect
> rough edges and breaking changes. Building from source is the only way to run it today.

## Contents

- [Features](#features)
- [How it works](#how-it-works)
- [Requirements](#requirements)
- [Quick start](#quick-start)
- [First run](#first-run)
- [Using Akkad](#using-akkad)
- [Privacy](#privacy)
- [Development](#development)
- [Troubleshooting](#troubleshooting)
- [Roadmap](#roadmap)
- [Contributing](#contributing)
- [License](#license)

## Features

- **Live, sentence-by-sentence translation** of the other side of the call, shown as soon as each
  sentence ends.
- **The island:** an orb near the notch (or anywhere you drag it) that opens into a card with the
  conversation. Pick from four open and close animations, or turn them off, in Settings.
- **Reply suggestions and term notes** from Claude: a few natural things to say next, and short
  explanations of jargon.
- **"Say it for me":** hold <kbd>⌥ Option</kbd> + <kbd>Space</kbd> (or
  <kbd>⌃ Control</kbd> + <kbd>⇧ Shift</kbd> + <kbd>Space</kbd>), speak in your language, and read
  the translated sentence aloud.
- **Two speech engines:** Cloud (ElevenLabs, fastest) or On-device (Apple, no key needed).
- **On-device translation** with Apple's language packs, falling back to Claude when a pack
  isn't installed.
- **Bring your own keys.** No Akkad account, no server, no telemetry.

## How it works

```
Call audio (Core Audio process tap) ─┐
                                     ├─► speech-to-text ─► sentence segmentation ─► translation ─► island
Your microphone (optional)        ───┘                                                │
                                                                                      └─► Claude: suggestions & term notes
```

The logic lives in the `AkkadKit` Swift package, one module per concern; the app in `App/` is a
thin SwiftUI shell. [docs/architecture.md](docs/architecture.md) explains how the pieces fit, and
[docs/adr/](docs/adr/) records the main technical decisions.

## Requirements

| | |
|---|---|
| **macOS** | 26 (Tahoe) or newer |
| **Xcode** | A recent version with Swift 6.2 or newer |
| **Homebrew** | [brew.sh](https://brew.sh). The bootstrap script uses it to install [XcodeGen](https://github.com/yonaskolb/XcodeGen) |
| **Headphones** | Recommended, so the microphone doesn't pick up the call |
| **API keys** (optional, bring your own) | [ElevenLabs](https://elevenlabs.io) for the Cloud speech engine; [Anthropic](https://www.anthropic.com) for suggestions, term notes, and translation when a language pack is missing |

The On-device engine works without any key; you only lose suggestions and term notes.

## Quick start

```sh
git clone https://github.com/jesusvillamarin/akkad.git
cd akkad

# 1. Personal signing settings (git-ignored). Set DEVELOPMENT_TEAM in it; a free team works.
cp Config/Local.xcconfig.example Config/Local.xcconfig

# 2. Install XcodeGen if needed and generate Akkad.xcodeproj from project.yml
scripts/bootstrap.sh

# 3a. Open in Xcode and run the "Akkad" scheme ...
open Akkad.xcodeproj

# 3b. ... or build and launch from the command line
xcodebuild -project Akkad.xcodeproj -scheme Akkad -configuration Release -derivedDataPath build build
open build/Build/Products/Release/Akkad.app
```

**Why set a team?** macOS ties permissions (System Audio Recording, Microphone) and Keychain
access to the app's signature. With a stable `DEVELOPMENT_TEAM` they survive rebuilds. With no
Apple account at all, set `CODE_SIGN_IDENTITY = -` in `Config/Local.xcconfig` instead, and
expect macOS to ask again after each build.

`Akkad.xcodeproj` is generated and git-ignored: run `scripts/bootstrap.sh` again whenever
`project.yml` changes.

## First run

1. Click the Akkad icon in the menu bar and open **Settings…**. Under
   **Keys**, paste your ElevenLabs key (for the Cloud engine) and your Anthropic key (for
   suggestions). Keys are stored in the macOS Keychain.
2. In the menu, pick the two languages, the call app (Google Chrome for Meet) and the engine,
   then press **Start**. The first time, macOS offers to download the language packs for
   on-device translation. If you decline, Claude translates instead (this needs the Anthropic
   key).
3. When macOS asks, allow **System Audio Recording** (System Settings › Privacy & Security ›
   Screen & System Audio Recording, under *System Audio Recording Only*) and the **Microphone**
   (unless you turn off "Also transcribe my microphone"). Akkad needs no other permission.

## Using Akkad

- **The orb** listens while a session runs. Click it to open or close the card; drag it to move
  the island anywhere on screen.
- **The card** shows each sentence with its translation. Click it to expand the full history.
- **Suggestions** appear as bubbles under the card when you ask for them.
- **Settings** has four sections: <kbd>⌘1</kbd> Keys,
  <kbd>⌘2</kbd> Assistant (Claude model and effort), <kbd>⌘3</kbd> Island (animation style and
  speed, with a live preview), <kbd>⌘4</kbd> Session (microphone and the latency log).

## Privacy

There is no Akkad server and no telemetry. Your API keys stay in the macOS Keychain. Audio leaves
your Mac only with the Cloud engine, to ElevenLabs, and text only to Anthropic, with your own key.
No audio and no transcripts are saved. The details are in [PRIVACY.md](PRIVACY.md).

## Development

```sh
swift test --package-path Packages/AkkadKit   # unit tests (no network, keys or real call needed)
scripts/lint.sh                               # formatting and lint checks
```

| Path | What's there |
|---|---|
| `App/` | The SwiftUI menu-bar app: setup, the island, settings, permissions, hotkey |
| `Packages/AkkadKit/` | All non-UI logic, one module per concern, each with its own tests |
| `Tools/` | `tap-spike` (audio capture experiment) and `latency-bench` (speech-to-text benchmark) |
| `Fixtures/audio/` | Synthetic voice fixtures, generated by `scripts/make-fixtures.sh` |
| `docs/` | Architecture overview, decision records and benchmarks |

External services (speech-to-text, translation, the language model) sit behind protocols and are
tested with fakes. See [CONTRIBUTING.md](CONTRIBUTING.md) for the full workflow.

## Troubleshooting

**macOS asks for permissions again after every build.** Set `DEVELOPMENT_TEAM` in
`Config/Local.xcconfig` so every build is signed the same way.

**Nothing is transcribed.** Check that Akkad is allowed under System Audio Recording, that the
call app picked in the menu is the one playing the call, and that the ElevenLabs key is saved
when using the Cloud engine.

**The "say it" hotkey doesn't work.** Another app may already own <kbd>⌥ Option</kbd> +
<kbd>Space</kbd>; Akkad then falls back to <kbd>⌃ Control</kbd> + <kbd>⇧ Shift</kbd> +
<kbd>Space</kbd> and shows a notice if neither is free.

**No suggestions appear.** Suggestions need an Anthropic key. The Assistant tab shows whether the
model list loaded.

## Roadmap

- **M1 – Founder build.** Chrome and Google Meet, cloud and on-device engines, the movable
  island, reply suggestions, "Say it for me", settings with API keys. *(In progress.)*
- **M2 – Public v1.0.** Onboarding and permission-recovery screens, English/Spanish/Portuguese UI,
  verified presets for more call apps (at least Arc, Safari and Zoom), and a notarized DMG on
  GitHub Releases.
- **Phase B.** Speaking for you: your translated reply is voiced into the call.

## Contributing

Issues and pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md) and the
[Code of Conduct](CODE_OF_CONDUCT.md). Please report security problems privately as described in
[SECURITY.md](SECURITY.md).

## License

Akkad is released under the [MIT License](LICENSE). Third-party attributions are in
[NOTICE](NOTICE).
