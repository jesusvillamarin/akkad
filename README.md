# Akkad

Akkad is a native macOS app that translates a Google Meet call as it happens and suggests what
you could say next. You hear the other person as usual; Akkad shows their words translated,
sentence by sentence, on a small orb at the top of your screen that opens into a glass card (drag it anywhere),
explains hard terms, and, when you ask, offers a few natural replies. When you would rather say
something in your own language, hold a key, speak, and Akkad shows the translated sentence to
read aloud.

> **Status: pre-alpha.** Under active development; nothing is released yet. Expect rough edges
> and breaking changes.

## Requirements

- macOS 26 or newer
- Xcode with Swift 6.2 or newer, and [Homebrew](https://brew.sh) (the bootstrap script installs
  XcodeGen with it)
- Optional API keys (bring your own): [ElevenLabs](https://elevenlabs.io) for cloud speech
  recognition, [Anthropic](https://www.anthropic.com) for reply suggestions and for translation
  when a language pack isn't downloaded. The On-device engine works without any key, minus
  suggestions.

## Build from source

```sh
git clone <your fork or this repository>
cd akkad
cp Config/Local.xcconfig.example Config/Local.xcconfig   # then set DEVELOPMENT_TEAM in it
scripts/bootstrap.sh                          # installs XcodeGen if needed, generates Akkad.xcodeproj
open Akkad.xcodeproj                          # build and run the Akkad scheme
```

Set `DEVELOPMENT_TEAM` (a free personal team works) so every build is signed the same way:
macOS then keeps Akkad's permissions and Keychain access between builds. Without a team, set
`CODE_SIGN_IDENTITY = -` instead and expect to grant them again after each build.
`Akkad.xcodeproj` is generated from `project.yml`; run `scripts/bootstrap.sh` again after it
changes. Run the unit tests with `swift test --package-path Packages/AkkadKit`.

### First run

1. Click the Akkad icon in the menu bar and open **Settings…**. Paste your ElevenLabs key (for
   the Cloud engine) and your Anthropic key (for suggestions). Keys are stored in the macOS
   Keychain.
2. In the menu, pick the languages, the call app (Google Chrome for Meet) and the engine, then
   **Start**. The first time, macOS asks to download the language packs for on-device
   translation. If you decline, Claude translates instead (this needs the Anthropic key), and
   the menu and the expanded island show "Claude" rather than "On-device".
3. When macOS asks, allow **System Audio Recording** (System Settings › Privacy & Security ›
   Screen & System Audio Recording, under System Audio Recording Only) and the **Microphone**
   (unless you turn off "Also transcribe my microphone"). Akkad needs no other permission. Use
   headphones.

The logic lives in the `AkkadKit` Swift package; the app in `App/` is a thin SwiftUI shell.
See [CONTRIBUTING.md](CONTRIBUTING.md) for the full workflow and
[docs/architecture.md](docs/architecture.md) for how the pieces fit.

## Privacy

There is no Akkad server and no telemetry. Your API keys stay in the macOS Keychain. Audio
leaves your Mac only with the Cloud engine, to ElevenLabs, and text only to Anthropic, with
your own key. No audio and no transcripts are saved. The details are in
[PRIVACY.md](PRIVACY.md).

## Roadmap

- **M1 - Founder build.** Chrome and Google Meet, cloud and on-device engines, the movable island,
  reply suggestions, "Say it for me", settings with API keys. Run from Xcode or a local build.
- **M2 - Public v1.0.** Onboarding and permission-recovery screens, English/Spanish/Portuguese
  UI, verified presets for more call apps (at least Arc, Safari, Zoom), notarized DMG on GitHub
  Releases.
- **Phase B.** Speaking for you: your translated reply is voiced into the call. The code is
  structured so this plugs in without changing capture, recognition or translation.

The full design is in [docs/design/2026-12-03-akkad-v1-design.md](docs/design/2026-12-03-akkad-v1-design.md).

## Contributing

Issues and pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md) and the
[Code of Conduct](CODE_OF_CONDUCT.md). Report security problems privately as described in
[SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE). Third-party attributions are in [NOTICE](NOTICE).
