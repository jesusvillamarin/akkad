# Privacy

Akkad listens to a call and shows you a live translation and suggested replies.
That means it handles sensitive things: other people's voices, your voice and
your API keys. This page says exactly where they go.

## Summary

- **No Akkad server and no telemetry.** The app never sends anything to the
  project's authors.
- **Bring your own keys.** You paste your own API keys; they are stored in the
  macOS Keychain and nowhere else. They are never written to disk in plain text
  and never logged.
- **Audio leaves your Mac only to the speech-to-text provider you choose.**
- **Text leaves your Mac only to the translation or language-model provider you
  choose.**
- **Nothing is saved by default.** Transcripts live in memory during a session.
  Saving or exporting a transcript is a manual action.

## What is captured

- **Remote audio:** the audio your call application (for example Google Chrome
  during a Google Meet call) is playing, captured with macOS System Audio
  Recording. It can include other tabs of the same browser, such as a video or a
  notification sound. Akkad does not filter these in v1.
- **Your microphone:** used to give the assistant context about what you said and
  for the "Say it for me" feature. You can turn the microphone lane off in
  Settings.

macOS asks for permission for both. You can revoke them at any time in
System Settings, under Privacy & Security.

## What leaves your Mac, and when

| Data | Destination | When |
|---|---|---|
| Call audio (16 kHz mono) | ElevenLabs (speech-to-text) | Only if you choose the **Cloud** engine |
| Your microphone audio | ElevenLabs (speech-to-text) | Only with the **Cloud** engine and the microphone lane or "Say it for me" in use |
| Transcript text of recent turns | Anthropic (reply suggestions and term explanations) | Only if you added an Anthropic key |
| Sentences to translate | Anthropic | Only when the language pair is not available for on-device translation and you added an Anthropic key |

With the **On-device** engine, speech recognition and translation run on your
Mac and no audio is sent anywhere. Reply suggestions still use the language
model unless you leave the Anthropic key empty, in which case the panel shows
the transcript and translation only.

Each provider handles data under its own terms and privacy policy. Review them
before use: [ElevenLabs](https://elevenlabs.io/privacy-policy) and
[Anthropic](https://www.anthropic.com/legal/privacy).

## What is stored on disk

- Settings such as language pair and chosen engine.
- API keys, in the macOS Keychain (service `dev.akkad.keys`).
- Optionally, a debug latency log containing timings only, and only if you turn
  it on in Settings.

No audio and no transcripts are written to disk during a session.

## Recording consent

Akkad does not record calls. Even so, translating a conversation means
processing other people's speech. Tell the people you speak with that you use a
translation tool, and follow the laws and workplace rules that apply to you.

## Changes

If this policy changes, the change is recorded in [CHANGELOG.md](CHANGELOG.md).
