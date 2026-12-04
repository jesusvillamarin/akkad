# Contributing to Akkad

Thanks for helping. Akkad is a native macOS app, so a Mac running macOS 26 or newer
and a recent Xcode (with Swift 6.2 or newer) are required.

Please read the [Code of Conduct](CODE_OF_CONDUCT.md). For security problems, see
[SECURITY.md](SECURITY.md) instead of opening an issue.

## Set up

```sh
git clone <your fork>
cd akkad
scripts/bootstrap.sh     # installs XcodeGen via Homebrew if missing, generates Akkad.xcodeproj
```

Until the app target lands, only the Swift package exists, and you can work entirely with:

```sh
swift test --package-path Packages/AkkadKit
```

Run the app from Xcode with a **stable signing identity** (a free personal team works).
Ad-hoc signing changes the code hash on every build and macOS then forgets the audio-capture
permission each time.

## Project layout

- `App/` is the SwiftUI menu-bar app.
- `Packages/AkkadKit/` holds all non-UI logic, one module per concern. Everything there is
  testable with `swift test`. See [docs/architecture.md](docs/architecture.md).
- `docs/adr/` records significant technical decisions.

External services (speech-to-text, translation, the language model) sit behind protocols and are
tested with fakes. Tests must not need network access, API keys, or a real call.

## Branches

Work in a short-lived branch and open a pull request against `main`:

- `feat/<short-name>` for features
- `fix/<short-name>` for bug fixes
- `docs/<short-name>` for documentation
- `chore/<short-name>` for tooling and maintenance

## Commits and PR titles

We use [Conventional Commits](https://www.conventionalcommits.org/). The scope is the module
or area you touched:

```
feat(audio): re-match Chrome helper processes when the process list changes
fix(session): cancel in-flight suggestions when a new remote turn arrives
docs: explain how to grant System Audio Recording
chore(ci): cache SwiftPM builds
```

Scopes: `core`, `audio`, `speech`, `translation`, `assist`, `session`, `app`, `tools`, `ci`,
`deps`, `docs`. CI checks the PR title, and we squash-merge, so the title becomes the commit.

## Before you open a PR

```sh
swift test --package-path Packages/AkkadKit
scripts/lint.sh
```

Both must pass. Formatting follows `.swift-format`; run
`swift format format --in-place -r App Packages Tools` to fix style findings (skip directories
that do not exist yet).

Also:

- Add or update tests for behaviour changes.
- Keep Swift 6 strict concurrency warnings at zero.
- Update `CHANGELOG.md` under `## [Unreleased]` for user-visible changes.
- Write an ADR in `docs/adr/` for decisions that are hard to reverse.
- Anything that changes what audio or text leaves the Mac must update [PRIVACY.md](PRIVACY.md).

## Secrets and recordings

- Never commit API keys, tokens, or `.env` files. Keys live in the Keychain at runtime; local
  development overrides go in the git-ignored `Config/Local.xcconfig`.
- Test audio fixtures must be your own voice or recorded with the explicit consent of everyone
  heard in them.

## Language

Code, docs, commits and issues are in English. The app UI is localized (English, Spanish,
Portuguese).

## License

By contributing you agree that your contributions are licensed under the [MIT License](LICENSE).
