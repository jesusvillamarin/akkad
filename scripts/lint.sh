#!/usr/bin/env bash
# Lints Swift sources with Apple's swift-format (ships with the Swift toolchain).
# Only directories that exist are linted, so this works before App/ and Tools/ are added.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

dirs=()
for dir in App Packages Tools; do
  if [[ -d "$dir" ]]; then
    dirs+=("$dir")
  fi
done

if [[ ${#dirs[@]} -eq 0 ]]; then
  echo "lint: no Swift source directories found" >&2
  exit 0
fi

echo "lint: swift format lint --strict -r ${dirs[*]}"
swift format lint --strict -r "${dirs[@]}"
echo "lint: no findings"
