#!/usr/bin/env bash
# Lints Swift sources with Apple's swift-format (ships with the Swift toolchain).
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

echo "lint: swift format lint --strict -r App Packages Tools"
swift format lint --strict -r App Packages Tools
echo "lint: no findings"
