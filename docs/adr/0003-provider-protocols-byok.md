# 3. Provider protocols and bring-your-own-key

- Status: Accepted
- Date: 2026-12-03

## Context

Speech recognition, translation and reply suggestions can each be served by several providers
(ElevenLabs Scribe, Apple on-device, Anthropic, others later). Providers change in price,
latency and quality, and the project should not depend on a hosted backend or tie users to one
vendor. The project is open source, so there is also no shared account to pay for usage.

## Decision

- Each external capability sits behind a small protocol in its module: `SpeechToTextProvider`,
  `Translator`, and the assistant's LLM client. The session orchestrator depends only on the
  protocols.
- Tests use fakes; no test needs the network or an API key.
- Users supply their own API keys (BYOK). Keys are stored in the macOS Keychain (service
  `dev.akkad.keys`), never on disk, never logged. There is no Akkad server and no telemetry.
- Apple on-device speech and translation are provided as free, private alternatives, so the app
  is useful without any key.

## Consequences

- Adding a provider (for example Deepgram) is a contained change.
- Users pay providers directly and control where their audio and text go; `PRIVACY.md` can state
  this plainly.
- The first-run experience needs to explain keys, and settings must work without them.
- Provider differences (partial results, turn detection) must be normalized by the protocol,
  which is validated by the latency benchmark.
