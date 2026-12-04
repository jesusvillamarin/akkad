# Security Policy

## Supported versions

Akkad is pre-alpha. Only the latest commit on `main` is supported. Once tagged
releases exist, this section will list which versions receive security fixes.

## Reporting a vulnerability

Please do **not** open a public issue for security problems.

Use GitHub's private vulnerability reporting: open this repository's
**Security** tab and choose **Report a vulnerability**. Include:

- what you found and why it matters,
- steps or a proof of concept to reproduce it,
- the macOS version and Akkad commit or version you tested.

You can expect an acknowledgement within a few days. We will work with you on a
fix and agree on a disclosure date before anything is made public. Credit is
given in the changelog unless you prefer to stay anonymous.

## What is in scope

Akkad handles sensitive material, so these matter most:

- API keys (ElevenLabs, Anthropic) leaking to disk, logs, crash reports or any
  host other than the provider the user chose. Keys belong in the Keychain only.
- Audio or transcripts leaving the Mac to a destination the user did not choose,
  or being written to disk without an explicit user action.
- Code execution or privilege problems in the app or its build and release
  tooling.

## Secrets

Never commit API keys or tokens. If you find one in the repository history,
report it through the channel above so it can be revoked.
