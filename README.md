# Akkad

Akkad is a native macOS app that translates a Google Meet call as it happens and suggests what
you could say next. You hear the other person as usual; Akkad shows their words translated,
sentence by sentence, in a small floating panel, explains hard terms, and offers a few natural
replies. When you would rather say something in your own language, hold a key, speak, and Akkad
shows the translated sentence to read aloud.

> **Status: pre-alpha.** Under active development; nothing is released yet. Expect rough edges
> and breaking changes.

## Requirements

- macOS 26 or newer
- Xcode with Swift 6.2 or newer (to build from source)
- Optional API keys (bring your own): [ElevenLabs](https://elevenlabs.io) for cloud speech
  recognition, [Anthropic](https://www.anthropic.com) for reply suggestions. An on-device mode
  works without any key, minus suggestions.

## Build from source

```sh
git clone <your fork or this repository>
cd akkad
cp Config/Local.xcconfig.example Config/Local.xcconfig   # then set your DEVELOPMENT_TEAM
scripts/bootstrap.sh                          # installs XcodeGen if needed, generates Akkad.xcodeproj
swift test --package-path Packages/AkkadKit   # run the unit tests
open Akkad.xcodeproj                          # build and run the Akkad scheme
```

Or build from the command line:

```sh
xcodebuild -project Akkad.xcodeproj -scheme Akkad -configuration Debug build
```

`Akkad.xcodeproj` is generated from `project.yml`; run `scripts/bootstrap.sh` again after
pulling changes to it. Signing with your own team keeps the macOS permissions granted between
builds; without a team, set `CODE_SIGN_IDENTITY = -` in `Config/Local.xcconfig` instead and
grant the permissions again after each build.

### First run

1. Click the Akkad icon in the menu bar, open **Settings…** and paste your ElevenLabs key
   (Cloud engine) and, for reply suggestions, your Anthropic key. Keys go to the Keychain.
2. In the menu, pick the languages and the call app (Google Chrome for Meet), then **Start**.
   The first time, macOS may ask to download the language pack for on-device translation.
3. Allow **System Audio Recording** when macOS asks (System Settings › Privacy & Security ›
   Screen & System Audio Recording), and the microphone if you keep "Also transcribe my
   microphone" on. Use headphones.

The logic lives in the `AkkadKit` Swift package; the app in `App/` is a thin SwiftUI shell.
See [CONTRIBUTING.md](CONTRIBUTING.md) for the full workflow and
[docs/architecture.md](docs/architecture.md) for how the pieces fit.

## Privacy

There is no Akkad server and no telemetry. Your API keys stay in the macOS Keychain. Audio
leaves your Mac only to the speech provider you choose, and text only to the translation or
language-model provider you choose. Nothing is saved to disk by default. The details are in
[PRIVACY.md](PRIVACY.md).

## Roadmap

- **M1 - Founder build.** Chrome and Google Meet, cloud and on-device engines, floating panel,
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
