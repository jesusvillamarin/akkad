## What and why

<!-- What does this change, and why? Link the issue: Closes #123 -->

## Checklist

- [ ] The PR title follows [Conventional Commits](https://www.conventionalcommits.org/) with a module scope, e.g. `feat(audio): ...` (it becomes the squash-merge commit message)
- [ ] `swift test --package-path Packages/AkkadKit` passes
- [ ] `scripts/lint.sh` reports no findings
- [ ] Tests added or updated for behaviour changes
- [ ] No secrets, API keys, or recorded call audio are included
- [ ] Docs updated if behaviour changed (README, `PRIVACY.md` for anything that touches audio or text leaving the Mac, an ADR for significant decisions)
- [ ] `CHANGELOG.md` updated under `## [Unreleased]` for user-visible changes
