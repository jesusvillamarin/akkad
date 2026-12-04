# tap-spike

Throwaway spike for M1 Task 2. It records Google Chrome's audio through a Core Audio process
tap into a 16 kHz mono WAV file, so we can learn which way of targeting Chrome survives a real
Google Meet call. It is not part of the app; `AkkadAudio` replaces it. Results go in
[FINDINGS.md](FINDINGS.md).

Requires macOS 26 or later and Xcode 26 or later.

## Build

From the repository root:

```sh
swift build --package-path Tools/tap-spike
```

The binary is `Tools/tap-spike/.build/debug/tap-spike`. To check that the Info.plist (with the
`NSAudioCaptureUsageDescription` text) is embedded:

```sh
otool -s __TEXT __info_plist -V Tools/tap-spike/.build/debug/tap-spike
```

## Run

```sh
Tools/tap-spike/.build/debug/tap-spike --mode bundleids --seconds 120 --out bundleids.wav
Tools/tap-spike/.build/debug/tap-spike --mode processtree --seconds 120 --out processtree.wav
```

- `--mode bundleids` (default) taps `com.google.Chrome`, `com.google.Chrome.helper` and
  `com.google.Chrome.helper.Renderer` by bundle ID, with process restore turned on.
- `--mode processtree` taps the Chrome audio processes whose parent chain reaches Chrome's main
  process. The list is fixed when the spike starts, so join the call (or play any sound in
  Chrome) first.
- `--seconds` defaults to 60. Ctrl-C stops early and still saves the file.
- `--out` defaults to `tap-<mode>.wav`.

Everything the spike reports goes to stderr: the Chrome audio processes it sees (object ID,
PID, bundle ID, parent PID, whether each is in the tap), the tap's format, a status line every
5 seconds, process and output-device changes, gaps in the audio, and at the end the frames
written and the peak level. A peak of `silence (0.0)` means nothing was captured.

### Permission

The first run should ask for **System Audio Recording**. macOS attributes a command-line tool to
the terminal app that started it, so allow it for Terminal (or iTerm, or whichever app you use).
If there is no prompt and the recording is silent, turn it on in System Settings > Privacy &
Security > Screen & System Audio Recording > System Audio Recording Only, then quit and reopen
the terminal app.

### `--use-kit` (Task 5 check)

```sh
Tools/tap-spike/.build/debug/tap-spike --use-kit --seconds 180 --out kit.wav
```

Records through AkkadAudio's `ProcessTapCapture(target: .chrome)`, the capture code the app
uses, instead of the spike's own tap. It logs every capture status change (`running`,
`waitingForApp`, `permissionLikelyDenied`, `rebuilding`, `failed`), every gap over 100 ms in the
captured audio, and every 5 s: chunks received, peak level, longest gap and time since the last
chunk. Checks to run: reload Meet mid-recording (audio continues), switch output to Bluetooth
mid-call (one `rebuilding` then `running`, short gap), and start the tool before Chrome plays
anything (`waitingForApp`, then audio once the call starts).

### `--mic` (Task 6 check)

```sh
Tools/tap-spike/.build/debug/tap-spike --mic --seconds 30 --out mic-aec.wav
Tools/tap-spike/.build/debug/tap-spike --mic --no-aec --seconds 30 --out mic-raw.wav
```

Records the microphone through AkkadAudio's `MicCapture`, the capture code the app uses for the
mic lane, with the same logging as `--use-kit`: every capture status change (`running`,
`rebuilding`, `failed`), every gap over 100 ms, and every 5 s the chunks received, the peak
level and the time since the last chunk. `--no-aec` turns echo cancellation off, so you can
compare the two recordings. The first run asks for **Microphone** access for the terminal app.
The exact steps of the echo-cancellation check are in [FINDINGS.md](FINDINGS.md), under "Mic
lane (Task 6)".

## Test scenarios

Run a 2-minute Meet call per mode, with headphones and a second person (or a second device) on
the call. During each run:

1. **Switch tab:** move to another Chrome tab for about 20 seconds, then come back.
2. **Reload Meet:** reload the Meet tab and rejoin the call.
3. **Switch to Bluetooth mid-call:** change the output to Bluetooth headphones while the other
   person is talking.

Afterwards, listen to the WAV. The other person's voice should be present and continuous, and
your own voice should be absent. Note the time of each scenario so you can match it to the
stderr log, then record the answers in [FINDINGS.md](FINDINGS.md).
