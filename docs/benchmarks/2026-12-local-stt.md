# Local (on-device) speech-to-text benchmark, December 2026

> **Backend: CPU only.** Metal could not be measured. The agent sandbox that ran this benchmark
> cannot see the GPU (`MTLCreateSystemDefaultDevice()` returns nil, and a forced Metal load fails
> with `backend error (status 8)`). Every latency, real-time factor and memory number below is
> **CPU** on the M5 Max. WER, punctuation and API behaviour do not depend on the backend (an
> assumption, but the CPU WER matches an earlier Metal run on the same clips, see "Earlier Metal
> run"). The recommendation is therefore **provisional** until `run_metal.sh` has been run (see
> "Reproduce").

Engine: `transcribe-cpp` 0.5.2 (GGUF), the same engine and model files Panita uses.
Harness: `localstt-bench` (Rust), derived from Panita's `tools/eval` and kept in the session
scratchpad (`/private/tmp/claude-501/s/795867040735/scratchpad/localstt-bench`). The scratchpad is
ephemeral, so copy it somewhere permanent if you want to keep it.
Machine: MacBook Pro M5 Max, macOS 27.2. Run on 2026-12-04.

Models:

| Model | File | Size | How it streams in transcribe-cpp |
|---|---|---|---|
| Parakeet TDT 0.6B v3 | `parakeet-tdt-0.6b-v3-Q8_0.gguf` | 705 MiB | not at all (`supports_streaming = false`): re-decode |
| Nemotron 3.5 ASR streaming 0.6B | `nemotron-3.5-asr-streaming-0.6b-Q8_0.gguf` (sha256 checked) | 716 MiB | cache-aware `ParakeetStream`; `att_context_right` ∈ {0, 3, 6, 13} = 0 / 240 / 480 / 1040 ms lookahead (probed; the default is 13) |
| Voxtral Mini 4B Realtime | `Voxtral-Mini-4B-Realtime-2602-Q5_K_M.gguf` (sha256 checked) | 3.1 GiB | `VoxtralRealtime`; `num_delay_tokens` 1–15 or 30 (×80 ms); default 6 = 480 ms |
| Whisper large-v3-turbo (reference) | `whisper-large-v3-turbo-Q8_0.gguf` | 845 MiB | not at all: re-decode |

Data:
- `Fixtures/audio/{en,es,pt}-01.wav`: the same synthetic 7–8 s clips used in `2026-12-stt.md`.
- FLEURS real speech from Panita's eval set: 30 English and 40 Spanish clips. **There is no
  Portuguese FLEURS clip**, so Portuguese means the single synthetic fixture (22 words; one error
  is about 5 % WER). I tried to add more synthetic Portuguese clips with `say`, but `say` is also
  blocked in the sandbox. `run_metal.sh` generates them.

## Method

**Live simulation** (what matters for Akkad). The audio is fed in real time, with the conventions
of `Tools/latency-bench`: 100 ms chunks, where chunk *k* is handed over at t0 + k·100 ms; a chunk is
voiced at RMS ≥ −45 dBFS; the clip is followed by 2 s of silence. Some FLEURS clips are quieter
than −45 dBFS throughout, so for those the voiced gate is lowered to 30 dB below the loudest chunk.
The fixtures are unaffected (checked). The text is timestamped when the engine call returns. Calls
are synchronous, so a model that cannot keep up builds a backlog, and "max lag" reports it.
- Streaming models (Nemotron, Voxtral): `Session::stream` gets `feed()` with 100 ms chunks.
- Non-streaming models (Parakeet, Whisper): from the first voiced chunk on, every 500 ms they
  re-transcribe the trailing ≤10 s of audio received so far. Missed ticks are skipped, not queued.
- Commit: neither engine has server-side endpointing, so the app must decide that the turn has
  ended. Here the stream is finalized (streaming), or the whole utterance is transcribed once more
  (re-decode), after **500 ms of silence** following speech end. Commit therefore includes that
  500 ms by construction. The `finalize()` column gives the engine's own cost, so you can work
  out any other hangover.

Columns (the first ones match `2026-12-stt.md`):
- **First partial**: first voiced audio → first non-empty text.
- **Text complete**: speaker stops → the displayed text (committed + tentative) first has the final
  words. Negative means the words were already there before the last voiced chunk ended.
- **Last sentence**: speaker stops → last sentence released by a replay of `SentenceSegmenter`
  (300 ms stability, 100 ms ticks, flush at commit). The replay is in Python and splits on
  terminal punctuation instead of `NLTokenizer`, which is equivalent on this data.
- **Commit**: speaker stops → final text (500 ms hangover + finalize).
- **Wrong sentences**: sentences that the segmenter released before the commit but that are not
  in the final text. The translator would have received them.
- **WER**: Akkad's tokenizer (lowercase, split on every non-alphanumeric character), corpus-level.
  Live WER is computed on the committed text.

## Main table: live simulation on the fixtures (3 runs each, CPU)

ElevenLabs rows are copied from `2026-12-stt.md` (network, different machine/day). Its "commit"
includes server-side endpointing, so it is not like-for-like with the local commit (500 ms
hangover).

| Engine (CPU) | Lang | First partial p50 | Text complete p50 | Last sentence p50 | Commit p50 | finalize() | WER | Wrong sentences (sum of 3 runs) | Max lag |
|---|---|---|---|---|---|---|---|---|---|
| ElevenLabs `scribe_v3_live` (cloud) | en | 0.55 s | — | 0.70 s | 1.75 s | — | 0 % | — | — |
| ElevenLabs `scribe_v3_live` (cloud) | es | 0.55 s | — | 0.52 s | 1.39 s | — | 0 % | — | — |
| ElevenLabs `scribe_v3_live` (cloud) | pt | 0.93 s | — | 1.31 s | 1.75 s | — | 18 % | — | — |
| Nemotron 3.5, 480 ms lookahead (ctx 6) | en | 1.04 s | 0.54 s | 0.54 s | 0.54 s | 34 ms | 23 % | 0 | 0 ms |
| Nemotron 3.5, 480 ms lookahead (ctx 6) | es | 0.45 s | 0.34 s | 0.54 s | 0.54 s | 31 ms | 0 % | 0 | 0 ms |
| Nemotron 3.5, 480 ms lookahead (ctx 6) | pt | 1.04 s | 0.54 s | 0.54 s | 0.54 s | 31 ms | 27 % | 0 | 0 ms |
| Nemotron 3.5, 0 ms lookahead (ctx 0) | en | 0.73 s | 0.43 s | 0.53 s | 0.53 s | 19 ms | 27 % | 0 | 0 ms |
| Nemotron 3.5, 0 ms lookahead (ctx 0) | es | 0.44 s | 0.03 s | 0.53 s | 0.53 s | 21 ms | 0 % | 0 | 0 ms |
| Nemotron 3.5, 0 ms lookahead (ctx 0) | pt | 0.73 s | 0.12 s | 0.52 s | 0.52 s | 15 ms | 23 % | 0 | 0 ms |
| Nemotron 3.5, default 1040 ms (ctx 13) | en | 1.06 s | 0.55 s | 0.55 s | 0.55 s | 43 ms | 19 % | 0 | 0 ms |
| Nemotron 3.5, default 1040 ms (ctx 13) | es | 1.06 s | 0.35 s | 0.54 s | 0.54 s | 30 ms | 0 % | 0 | 0 ms |
| Nemotron 3.5, default 1040 ms (ctx 13) | pt | 1.06 s | 0.55 s | 0.55 s | 0.55 s | 45 ms | 32 % | 0 | 0 ms |
| Parakeet v3, re-decode 500 ms | en | 0.54 s | 0.40 s | 0.20 s | 0.69 s | 183 ms | 0 % | **6** | 5 ms |
| Parakeet v3, re-decode 500 ms | es | 0.54 s | −0.22 s | 0.10 s | 0.70 s | 192 ms | 0 % | **12** | 5 ms |
| Parakeet v3, re-decode 500 ms | pt | 0.53 s | −0.02 s | −0.20 s | 0.68 s | 173 ms | 45 % | **12** | 5 ms |
| Parakeet v3, re-decode + sentence guard* | en | 0.54 s | 0.40 s | 0.69 s | 0.69 s | 183 ms | 0 % | 0 | 5 ms |
| Parakeet v3, re-decode + sentence guard* | es | 0.54 s | −0.22 s | 0.70 s | 0.70 s | 192 ms | 0 % | 0 | 5 ms |
| Parakeet v3, re-decode + sentence guard* | pt | 0.53 s | −0.02 s | 0.68 s | 0.68 s | 173 ms | 45 % | 0 | 5 ms |
| Voxtral 4B Realtime, delay 480 ms | en | 2.05 s | 1.35 s | 1.35 s | 1.35 s | 773 ms | 0 % | 0 | **1.07 s** |
| Voxtral 4B Realtime, delay 480 ms | es | 2.50 s | 1.53 s | 1.53 s | 1.53 s | 1029 ms | 0 % | 0 | **1.10 s** |
| Voxtral 4B Realtime, delay 480 ms | pt | 2.54 s | 1.48 s | 1.48 s | 1.48 s | 978 ms | 36 % | 0 | **1.12 s** |
| Whisper large-v3-turbo, re-decode 500 ms | en | 3.17 s | 4.15 s | 4.15 s | 4.15 s | 2720 ms | 0 % | 3 | **0.93 s** |
| Whisper large-v3-turbo, re-decode 500 ms | es | 3.18 s | 4.57 s | 4.57 s | 4.57 s | 2738 ms | 0 % | 6 | **1.35 s** |
| Whisper large-v3-turbo, re-decode 500 ms | pt | 3.16 s | 4.71 s | 4.71 s | 4.71 s | 2707 ms | 18 % | 0 | **1.52 s** |

\* *Sentence guard*: same runs, replayed with one rule added to the segmenter: a sentence counts
as complete only once at least one word follows it (otherwise it waits for the commit). It changes
nothing in the engine. It is not in Akkad's `SentenceSegmenter` today. Applied to Whisper's
re-decode, it still let 3 wrong sentences through (pt), so "guard removes them" is shown for
Parakeet only. Parakeet's first partial (about 0.54 s) is set by the 500 ms re-decode cadence,
not by the model.

**In the app the endpoint is the pause detector, not 500 ms.** `PauseDetector` flushes the
segmenter at a 700 ms pause and ends the turn at 1.5 s. If the local commit is tied to the 700 ms
pause, add 0.2 s to every local "last sentence" and "commit" above. That gives, for example,
Parakeet + guard ≈ 0.9 s on CPU (≈ 0.76 s on Metal, estimated) and Nemotron ≈ 0.74 s, against
ElevenLabs' 0.52–0.70 s in en/es.

**Live simulation on real speech** (FLEURS, 3 clips ≤10 s per language × 3 runs, CPU):

| Engine (CPU) | Lang | First partial | Text complete | Last sentence | Commit | WER | Wrong sentences | Max lag |
|---|---|---|---|---|---|---|---|---|
| Nemotron ctx 6 | en | 1.04 s | −0.16 s | 0.54 s | 0.54 s | 12 % | 0 | 0 ms |
| Nemotron ctx 6 | es | 0.74 s | 0.54 s | 0.54 s | 0.54 s | 2 % | 0 | 0 ms |
| Nemotron ctx 0 | en | 0.84 s | −0.38 s | 0.53 s | 0.53 s | 17 % | 0 | 0 ms |
| Nemotron ctx 0 | es | 0.64 s | 0.22 s | 0.53 s | 0.53 s | 2 % | 0 | 0 ms |
| Parakeet re-decode | en | 0.55 s | −0.79 s | −0.40 s | 0.66 s | 4 % | **24** | 122 ms |
| Parakeet re-decode | es | 0.58 s | 0.12 s | 0.00 s | 0.71 s | 3 % | **33** | 129 ms |
| Parakeet re-decode + guard | en | 0.55 s | −0.79 s | 0.66 s | 0.66 s | 4 % | 0 | 122 ms |
| Parakeet re-decode + guard | es | 0.58 s | 0.12 s | 0.71 s | 0.71 s | 3 % | 0 | 129 ms |
| Whisper re-decode | en / es | 3.18 s | 3.3 / 2.6 s | 3.3 / 3.0 s | 3.5 / 4.7 s | 6 / 0 % | 0 / 3 | 1.3 / 2.2 s |

Negative "text complete" on FLEURS is partly an artefact: FLEURS has background noise, so the
voiced gate puts the speech end a little late.

## Batch quality and speed (whole clip, warm, 3 runs; CPU)

| Model | FLEURS en WER (30) | FLEURS es WER (40) | Fixture en / es / pt WER | CPU latency per FLEURS clip p50 | CPU RTF |
|---|---|---|---|---|---|
| Parakeet v3 | 6.5 % | 3.1 % | 0 / 0 / 50 % | 223 / 247 ms | 0.023 |
| Whisper large-v3-turbo | 5.2 % | 2.7 % | 0 / 0 / **18 %** | 3.0 / 2.8 s | 0.25–0.33 |
| Nemotron 3.5 (offline `run`) | 10.3 % | 5.3 % | 15 / 0 / 36 % | 275 / 316 ms | 0.028 |
| Nemotron 3.5 streamed, ctx 13 | 10.5 % | 5.5 % | 19 / 0 / 32 % | — | 0.032–0.035 |
| Nemotron 3.5 streamed, ctx 6 | 11.1 % | 6.0 % | 23 / 0 / 27 % | — | 0.039–0.043 |
| Nemotron 3.5 streamed, ctx 0 | 14.0 % | 6.0 % | 27 / 0 / 23 % | — | 0.11 |
| Voxtral 4B (offline `run`, 1 run) | 7.4 % | **2.3 %** | 0 / 0 / 55 % | 7.7 / 8.4 s | 0.73–0.78 |
| Voxtral 4B streamed, delay 480 ms | 10.6 % | 2.4 % | 0 / 0 / 36 % | — | 0.65–0.72 |

"Streamed" means the whole clip plus 500 ms of silence, fed in 100 ms chunks as fast as possible, then `finalize()`. Its WER is the WER
of what a live session would commit. Nemotron writes numbers out in words ("nineteen forty" for
"1940"; no ITN), which accounts for part of its FLEURS-en WER. That is harmless for translation.

### Earlier Metal run (Panita eval, 2026-08-12, same M5 Max, same engine, not re-measured here)

| Model | Lang | WER (Akkad tokenizer) | Metal latency per FLEURS clip p50 | Metal RTF |
|---|---|---|---|---|
| Parakeet v3 | en / es | 6.3 / 3.1 % | 55 / 60 ms | 0.006 |
| Whisper large-v3-turbo | en / es | 5.4 / 2.6 % | 152 / 167 ms | 0.016 |

The CPU WER is within 0.2 points of it (Parakeet 6.5/3.1, Whisper 5.2/2.7), which validates the harness. On Metal,
Parakeet is about 4× faster than on CPU and Whisper about 18× faster. Nemotron and Voxtral have no
Metal numbers at all.

## Load and memory (CPU backend)

| Model | Load (mmap) | First inference after load | RSS after load | Peak RSS, batch | Phys. footprint after load / peak |
|---|---|---|---|---|---|
| Parakeet v3 | 59 ms | 57 ms | 1143 MB | 1292 MB | 419 / 579 MB |
| Whisper turbo | 21 ms | 2.6 s | 988 MB | 1103 MB | 87 / 253 MB |
| Nemotron 3.5 | 69 ms | 61 ms | 1192 MB | 1341 MB | 457 / 617 MB |
| Voxtral 4B Q5_K_M | 94 ms | 2.8 s | 3428 MB | 3579 MB | 278 / 451 MB |

Load is lazy: the weights are memory-mapped, so it costs about 0.1 s, and the "first inference"
column (2 s of silence) is the real cold-start cost. RSS counts the mapped weights, while the
physical footprint does not (they are clean file pages that macOS can evict). Use RSS for
RAM budgeting. Measured in-process (`getrusage` and `task_info`), because `/usr/bin/time -l` is
blocked in the sandbox. Metal memory (weights copied into GPU buffers?) is **unmeasured**. Load
time was measured with a warm page cache.

### Two lanes at once (Akkad runs a remote lane and a mic lane)

- **A loaded model can run only one stream at a time.** A second `Session::stream` on the same
  `Model` fails with `model busy: a stream is already active on this model` (verified;
  `transcribe-cpp` holds a per-model compute lease for the whole stream). Streaming engines
  therefore need **two loaded instances**. Peak RSS over the whole two-lane run: Nemotron ×2 =
  2.4 GB, Voxtral ×2 = **9.6 GB**.
- Offline `run()` calls from two sessions of **one** model serialize on its lock. Parakeet
  re-decoding both lanes (en + es concurrently) on one shared model: 1.2 GB peak RSS in total, no extra
  lag (10 ms), same latencies as one lane.
- Nemotron ×2 concurrently on CPU: identical latencies to a single lane, no lag. Voxtral ×2 on CPU:
  commit 1.9 s, lag 1.3 s.

## Findings

- **Parakeet v3 is the most accurate model that comfortably keeps up**, but naive re-decoding is
  unsafe for Akkad. On truncated audio it ends hypotheses with a period ("Tenemos que repetir.",
  "We need to refactor the onwardine."). Those survive 300 ms between decodes, so
  `SentenceSegmenter` releases them, and later revisions add fragments ("el problema.", "de B.").
  The translator would have received all of them. On all 26 FLEURS clips of 10 s or less (one run
  each), plain re-decode released 93 wrong sentences, at least one on every clip. The sentence
  guard (a sentence is complete only once a word follows it) left 1, on 1 clip, and that one
  differs from the final text only in "two" vs "2". The fixtures went from 30 to 0. Mid-turn
  sentences still go out while the person is speaking (fixture en: 5.0 s and 6.0 s into a 7.8 s
  turn), and the last sentence goes out at commit (0.66–0.71 s on CPU). On Metal, finalize should cost about 60 ms (earlier
  batch numbers), so the commit would land at about 0.56 s with a 500 ms hangover. That estimate
  is **not measured**.
- **Nemotron 3.5 is the cleanest streamer.** It needs 3–5 % of real time on CPU (ctx 6),
  `finalize()` takes 20–45 ms, no lane falls behind, and it released no wrong sentence. It has
  three weaknesses:
  - English is clearly weaker (FLEURS-en 10.5–11 % streamed vs 6.5 % for Parakeet; the
    fixture's "onboarding flow" becomes "de unwarding flow").
  - It often punctuates with commas, so `SentenceSegmenter` finds few sentence ends inside a
    turn. The English and Portuguese fixtures (3 sentences each) came out as a single sentence at
    commit, so nothing would be translated before the pause.
  - First partials arrive later than with ElevenLabs (about 1.0 s at ctx 6/13, 0.4–0.7 s at
    ctx 0, which costs WER).
- **Voxtral 4B** has the best Spanish (2.3 % batch), but it is 3.4 GB per instance, and on CPU it
  cannot keep up (lag 1.1 s, first partial 2–2.5 s). Its partial decode re-processes the whole
  buffer, per the header docs. Whether Metal makes it real-time is **unmeasured**. Its streamed
  English (delay 480 ms) loses about 3 points vs its offline run (10.6 vs 7.4 %).
- **Whisper turbo on CPU** is unusable live (2.7 s per decode). On Metal its batch latency is
  about 160 ms (earlier run), so re-decoding would be feasible there. It also hallucinates
  punctuated partials ("We need to re-react."). Use it only as a quality reference.
- **Portuguese (explicitly):** no local model is good on the one pt clip, and real pt speech is
  **unmeasured**. Results on the synthetic fixture:
  - Whisper turbo: 18 %, the same as ElevenLabs, with the same "amanhã" error.
  - Nemotron: 23–32 %.
  - Voxtral: 36 % streamed, 55 % offline.
  - Parakeet: 45–50 %.

  Parakeet and Voxtral **drift into Spanish** ("Vos se puede revisar el código", "muy", "plazo",
  "¿Hacho que el brazo está muy apretado?") even with the `pt` hint. The clip is a synthetic macOS
  voice that ElevenLabs also mishears, so it says little about real speakers. Portuguese needs
  real recordings before any local engine is offered for it.

## Recommendation (provisional: CPU data plus an earlier Metal batch run)

- **Akkad "Local" engine: Parakeet TDT 0.6B v3**:
  - re-decode the trailing ≤10 s every 500 ms to fill the grey partial line;
  - **add the sentence guard to `SentenceSegmenter`** (or use it only for this provider);
  - commit after 500 ms of silence with one full decode;
  - serve **both lanes from one loaded model** (offline runs share a model; about 1.2–1.3 GB RAM
    in total).

  Expected on this Mac (CPU-measured, Metal should be faster): first partial about 0.55 s, last
  sentence about 0.7 s after speech end with a 500 ms endpoint (about 0.9 s if tied to the app's
  700 ms pause), en/es WER on par with Whisper turbo (FLEURS 6.5 / 3.1 %). That is close to
  ElevenLabs for en/es (0.52–0.70 s), not better. Offer it for en/es only. Portuguese is not ready.
- **Keep Nemotron 3.5 (ctx 6) as the candidate if a true streaming engine is wanted.** It is
  cheaper and has no revision artefacts, but English accuracy and the lack of sentence
  punctuation hurt Akkad's sentence-by-sentence translation. Re-check it once it is measured on
  Metal and on real English speech.
- **Smaller Macs (16 GB M1/M2): the same Parakeet v3 setup.** One shared ~1.2 GB model plus two
  serialized decodes is the lightest accurate option. This is extrapolation, not a measurement.
  On an M5 Max CPU a 10 s window takes about 230 ms, and an M1 CPU is several times slower, so two
  lanes every 500 ms would saturate the CPU. Use Metal there, or slow the cadence to about
  1 s / shorten the window. If that is still too slow, fall back to Nemotron ctx 6: two instances
  ≈ 2.4 GB, and on M5 Max CPU each lane used 3–5 % of real time, so there is plenty of headroom.
  **Exclude Voxtral on 16 GB machines**: two lanes peaked at 9.6 GB RSS, and it cannot keep up on CPU
  even on an M5 Max.

## Unmeasured / caveats

- Everything on Metal (latency, keeping up, GPU memory), especially Voxtral and Nemotron.
- Real Portuguese speech. Additional synthetic pt clips (blocked: `say` is unavailable in the
  sandbox; `run_metal.sh` generates 10).
- Machines other than the M5 Max (the 16 GB advice is reasoning only).
- The live FLEURS latency table uses 3 clips per language (the guard check used all 26 clips of 10 s or less). The fixtures are synthetic.
- The sentence guard was evaluated by replaying recorded partials, not inside the app.
- Turns longer than 10 s were never exercised live. The re-decode window then drops the start of
  the utterance, which breaks the segmenter's assumption that partials grow from a fixed start. A
  production version needs to anchor the window on the text already released.
- Different chunk sizes (only 100 ms, as in the baseline) and hangovers other than 500 ms were not
  run. Moving to another hangover shifts commit (and the last sentence, when it waits for the commit) one-for-one.

## Reproduce (outside the sandbox, on Metal)

```bash
/private/tmp/claude-501/s/795867040735/scratchpad/localstt-bench/run_metal.sh
```

It makes 10 synthetic pt clips with `say`, runs the whole matrix with `--backend metal` (a failed
Metal load errors out instead of falling back to CPU), and writes `results/metal/REPORT.md`.
The CPU raw data and report are in `results/cpu/` in the same folder.
