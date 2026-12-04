# tap-spike findings

Answers from the founder's Meet calls (M1 Task 2, Step 3), 2026-12-03, macOS 27.2, Chrome,
MacBook Pro speakers. See [README.md](README.md) for how the spike was run.

## Which mode works (bundleids or processtree)?

**Both work.** Both captured the remote side of the call continuously: ~10 ms buffers
(468 buffers per 5 s at 48 kHz), no gaps over 100 ms logged, peaks up to 0 dBFS while the other
person spoke, true digital silence when nobody did.

**Decision: `bundleids`** (`CATapDescription.bundleIDs` + `isProcessRestoreEnabled`). It needs no
PID tracking or process-tree walk, and macOS restores the tap when a Chrome process restarts.
`processtree` stays as the documented fallback if a future Chrome release breaks bundle-ID
matching.

## Which Chrome helper bundle IDs appeared?

Three Chrome-family audio processes, all children of Chrome's main PID:

- `com.google.Chrome.helper` (one instance playing — this is Chrome's audio service; it carries
  Meet's audio)
- `com.google.Chrome.helper` (second instance, not playing)
- `com.google.Chrome` (main app, not playing)

`com.google.Chrome.helper.Renderer` never appeared as an audio process. Listing it in `bundleIDs`
is harmless.

## Behaviour on Meet reload

In one run, Chrome stopped playing for ~25 s ("Chrome processes playing: 0") and then resumed
with the **same helper PID**; the tap kept delivering audio afterwards without any rebuild. No
process appeared or went away, so the audio-service helper survives a Meet reload.

## Behaviour on switching to Bluetooth mid-call

**Not tested** — no default-output change was logged in either run. Re-check during Task 5's
manual test.

## Behaviour on switching tabs

No interruption: buffers kept arriving and no gaps were logged.

## Permission prompt behaviour

Prompted once for the terminal app ("System Audio Recording"); after granting, audio was
non-zero from the first seconds.

## Recordings saved as fixtures

Pending: the spike recordings contain another person's voice; fixtures must be recorded with
the founder's own voice or a consenting speaker (see plan Task 2, Step 3).

## Notes for Task 5

- Tap format was 48 kHz, 1 ch, float32 (mono mixdown); ~480-frame buffers, so the resampler's
  converter holdback stays at a few samples.
- When stopping a recording, use Ctrl-C (closing the terminal leaves the WAV header unfinalised).

## Mic lane (Task 6) — pending founder run

Not run yet: the capture is hardware-bound, and the first run shows the microphone prompt. The
code is `AkkadAudio.MicCapture` (AVAudioEngine input node, voice processing on, other-audio
ducking at minimum). Run these steps on the MacBook with the **speakers** on (not headphones;
echo cancellation is the fallback for people who skip the headphones advice), then fill in the
answers below.

Build once: `swift build --package-path Tools/tap-spike`. The tool is
`Tools/tap-spike/.build/debug/tap-spike`.

1. **Permission.** Run `tap-spike --mic --seconds 15 --out mic-prompt.wav` from Terminal. The first
   run shows "Terminal would like to access the microphone": allow it (the `--seconds` count
   starts only after you answer). Expected log: a `capture status: running` line, then `status:`
   lines every 5 s. If you denied it earlier, expect `error: MicCapture(...).start() failed:
   microphone permission denied`, usually preceded by `capture status: failed(...)`; turn it on
   in System Settings > Privacy & Security > Microphone, then quit and reopen the terminal.
2. **Echo test (the Task 6 check).** Join a Meet call in Chrome with a friend, speakers at a
   normal volume, and ask the friend to talk continuously for 30 s while you stay silent. In
   Terminal run `tap-spike --mic --seconds 30 --out mic-aec.wav`. Then repeat the same 30 s with
   `tap-spike --mic --no-aec --seconds 30 --out mic-raw.wav` (friend talks again, you stay
   silent).
3. **Compare.** Listen to both files. In `mic-raw.wav` the friend's voice should be clearly
   audible (it comes out of the speakers into the mic). In `mic-aec.wav` it should be strongly
   attenuated, ideally inaudible. Also compare the `peak` figure on the `status:` lines.
4. **Chrome volume.** Ducking is applied in the audio mix, so the macOS volume slider will not
   move; judge by ear. Play the call (friend talking) and compare how loud Chrome sounds while
   `tap-spike --mic --seconds 20 --out mic-duck.wav` records against a
   `--mic --no-aec --seconds 20` run (no voice processing, so no ducking). The two should sound
   the same. `.min` means minimal ducking, not none, so a very slight dip is possible; a clear
   drop means the ducking setting did not take effect.
5. **Your own voice.** Run `tap-spike --mic --seconds 20 --out mic-me.wav` in the call, and talk
   for the whole 20 s while the friend listens. Your voice should be clear and not clipped or
   gated (voice processing sometimes suppresses speech that overlaps the friend's).
6. **Device change.** Start `tap-spike --mic --seconds 60 --out mic-switch.wav`, talk, and after
   about 20 s plug in a headset (or switch the input to AirPods in System Settings > Sound).
   Expected log: `capture status: rebuilding` then `capture status: running` within about a
   second, then `status:` lines with `peak` again once you talk into the new microphone.
   Report a `gap:` line over a second, a `failed` status, or no audio afterwards.
   Prefer a wired or USB headset for this step. Choosing AirPods (or other Bluetooth) as the
   *input* switches the headset to hands-free mode, which makes Chrome's output sound thin and
   low quality; that is a macOS Bluetooth limit, not a capture bug.

Answers (to fill in):

- Prompt and `running` status: _
- `mic-raw.wav` vs `mic-aec.wav` (friend's voice attenuation, peaks): _
- Chrome / system volume lowered while recording: _
- Your own voice with echo cancellation (clear, clipped, gated): _
- Device switch (rebuild time, gap, audio after): _
- Anything else (engine start errors, stray `rebuilding` loops, first run slow to start): _
