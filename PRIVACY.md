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
- **Audio leaves your Mac only with the Cloud engine, and only to ElevenLabs.**
- **Text leaves your Mac only to Anthropic, and only if you added an Anthropic
  key.**
- **No audio and no transcripts are saved.** Transcripts live in memory while
  the app runs. There is no save or export; text leaves the island only when you
  click Copy, which puts it on the clipboard.

## What is captured

- **Remote audio:** the audio your call application (for example Google Chrome
  during a Google Meet call) is playing, captured with macOS System Audio
  Recording. It can include other tabs of the same browser, such as a video or a
  notification sound. Akkad does not filter these in v1.
- **Your microphone:** transcribed so the reply suggestions know what you said
  (the "Me" lines in the island), and used for "Say it for me" while you hold the
  shortcut. The microphone lane is on by default; you can turn
  it off in Settings ("Also transcribe my microphone").

macOS asks for permission for both. You can revoke them at any time in
System Settings, under Privacy & Security.

## What leaves your Mac, and when

| Data | Destination | When |
|---|---|---|
| Call audio (16 kHz mono, streamed for the whole session) | ElevenLabs (speech-to-text) | Only with the **Cloud** engine |
| Your microphone audio (streamed for the whole session) | ElevenLabs (speech-to-text) | Only with the **Cloud** engine and the microphone lane on |
| The other person's latest turn (at most 6000 characters), the conversation before it (the last 5 minutes of lines, at most 6000 characters, labelled "Them:" and "Me:"), a short summary of everything older, and the two language names | Anthropic (reply suggestions and term notes) | Only if you added an Anthropic key, and only when you press **Suggest** in the island. Akkad never asks on its own. Your own lines ("Me:") are included only when the microphone lane is on |
| Lines older than 3 minutes that aren't in the summary yet, the summary so far, and the two language names, to update the summary | Anthropic (always `claude-haiku-5-5`, whichever model you picked in Settings) | Only if you added an Anthropic key, in the background every 2 minutes while a session runs and when you press Suggest, and only when there are such lines. The summary is kept in memory only, carried over when you pause and resume or restart, and dropped when you start a new conversation (or quit) |
| Each sentence to translate: theirs, and what you dictate or type for "Say it for me" | Anthropic (translation) | Only when the language pair isn't downloaded for on-device translation in both directions, and you added an Anthropic key |
| A bare `HEAD` request that opens the connection early: no key, no transcript data | Anthropic (`api.anthropic.com`) | When a session starts, only if you added an Anthropic key, so the first answer comes faster |
| Requests to download language models | Apple | Speech models, only with the **On-device** engine: the other person's language the first time it is used, and, when the microphone lane is on, your own language's model as soon as a session starts (for "Say it for me"), if it isn't installed yet. Translation packs: when you accept macOS's download prompt at Start |

The engine picks where **speech recognition** runs: **Cloud** uses ElevenLabs,
**On-device** uses Apple's speech recognition on your Mac and sends no audio
anywhere.

**Translation** runs on your Mac, with Apple's Translation framework, whenever
the language pack is downloaded for both directions of the pair, whichever
engine you chose. Otherwise it uses Claude through your Anthropic key. The
menu and the expanded island show which one is in use: **On-device** or
**Claude**. Without an Anthropic key and without the language packs, the
session doesn't start and tells you why.

Reply suggestions and term notes always use Claude. Leave the Anthropic key
empty to turn them off; the island then shows the transcript and translation
only. The rolling summary that gives suggestions the context of a long call is
also written by Claude (a small, fast model), so with an Anthropic key the
older lines of the conversation go to Anthropic every couple of minutes even if
you never press Suggest. The summary is never written to disk.

Each provider handles data under its own terms and privacy policy. Review them
before use: [ElevenLabs](https://elevenlabs.io/privacy-policy) and
[Anthropic](https://www.anthropic.com/legal/privacy).

## What is stored on disk

- API keys, in the macOS Keychain (service `dev.akkad.keys`, one item per
  provider).
- Akkad's preferences (`UserDefaults`, domain `dev.akkad.Akkad`): the language
  pair, call app, engine, Claude model name, the microphone-lane and
  latency-log switches, whether the one-time "mute the call" tip was shown,
  and where you left the island if you moved it. Settings saved by an older
  build may still hold its display mode, which is ignored.
- Language and speech models you download, managed by macOS.

The debug latency log keeps timings in memory only and is never written to
disk. No audio and no transcripts are written to disk.

Akkad writes diagnostic messages about audio capture to the macOS unified log
(subsystem `dev.akkad.Akkad`, categories `audio-tap` and `audio-mic`): sample
rates, channel counts, whether echo cancellation is on, capture errors and retries. They never
contain audio, transcripts or keys. macOS keeps them for a limited time; you can
read them with Console.

## Recording consent

Akkad does not record calls. Even so, translating a conversation means
processing other people's speech. Tell the people you speak with that you use a
translation tool, and follow the laws and workplace rules that apply to you.

## Changes

If this policy changes, the change is recorded in [CHANGELOG.md](CHANGELOG.md).
