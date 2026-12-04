#!/usr/bin/env bash
# Prepares a fresh checkout: installs XcodeGen via Homebrew if missing and
# generates Akkad.xcodeproj from project.yml. Run it again after project.yml changes.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

if ! command -v xcodegen >/dev/null 2>&1; then
  if ! command -v brew >/dev/null 2>&1; then
    echo "bootstrap: Homebrew is required to install XcodeGen. See https://brew.sh" >&2
    exit 1
  fi
  echo "bootstrap: installing XcodeGen"
  brew install xcodegen
fi

if [[ ! -f Config/Local.xcconfig ]]; then
  echo "bootstrap: note: no Config/Local.xcconfig. Copy Config/Local.xcconfig.example and set" \
    "DEVELOPMENT_TEAM so macOS keeps Akkad's permissions between builds."
fi

echo "bootstrap: generating Akkad.xcodeproj"
xcodegen
echo "bootstrap: done. Open Akkad.xcodeproj, or run 'swift test --package-path Packages/AkkadKit'."
