# Architecture

This is a short orientation. The full design, with the reasoning behind each choice, is in
[docs/design/2026-12-03-akkad-v1-design.md](design/2026-12-03-akkad-v1-design.md). Significant
decisions are recorded in [docs/adr/](adr/).

## Shape

```
App/                      SwiftUI menu-bar app: setup, floating panel, settings, permissions
Packages/AkkadKit/        All non-UI logic, tested with `swift test`
Tools/                    Command-line spikes and benchmarks
```

## Modules in `AkkadKit`

Dependency direction: `AkkadCore` <- `AkkadAudio`, `AkkadSpeech`, `AkkadTranslation`,
`AkkadAssist` <- `AkkadSession`.

| Module | Responsibility |
|---|---|
| `AkkadCore` | Shared models, settings, Keychain access, latency logging. Depends on nothing. |
| `AkkadAudio` | Remote-lane capture (Core Audio process tap), mic-lane capture, resampling, pause detection. |
| `AkkadSpeech` | `SpeechToTextProvider` protocol; ElevenLabs realtime and Apple on-device providers. |
| `AkkadTranslation` | `Translator` protocol; sentence segmentation; Apple and Claude translators. |
| `AkkadAssist` | Streaming Claude client; term explanations and reply suggestions. |
| `AkkadSession` | Orchestrates a live session: lanes, state, cancellation. The only module that sees the others. |

Modules other than `AkkadCore` must not depend on each other; the session layer wires them
together. Each module has its own test target.

## Data flow

```
Remote lane:  process tap -> resample -> SpeechToTextProvider -> SentenceSegmenter -> Translator -> panel
                                                          \-> end of turn -> Assistant -> terms + suggestions -> panel
Local lane:   microphone  -> resample -> SpeechToTextProvider -> context for the Assistant
Say it:       hotkey + microphone -> SpeechToTextProvider -> Translator -> text card -> panel
```

Sentences are translated as soon as they are stable; suggestions are produced once per turn.
A newer remote turn cancels any suggestion request still in flight.

## Conventions

- Swift 6 language mode with strict concurrency; one actor per lane.
- External services are protocols with fakes in tests.
- Nothing is written to disk during a session; keys live only in the Keychain.
- English in code, docs and commits; the app UI is localized.
