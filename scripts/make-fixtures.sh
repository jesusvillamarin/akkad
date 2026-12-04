#!/usr/bin/env bash
# Generates synthetic speech fixtures (macOS built-in voices) for tests and the latency benchmark.
# Synthetic voices avoid committing anyone's real voice to a public repository.
set -euo pipefail
cd "$(dirname "$0")/../Fixtures/audio"
make() { say -v "$2" -f "$1.txt" -o "$1.wav" --file-format=WAVE --data-format=LEI16@16000; echo "wrote $1.wav"; }
make en-01 "Eddy (English (US))" 2>/dev/null || make en-01 "Eddy (Inglés (EE. UU.))"
make es-01 "Eddy (Spanish (Mexico))" 2>/dev/null || make es-01 "Eddy (Español (México))"
make pt-01 "Eddy (Portuguese (Brazil))" 2>/dev/null || make pt-01 "Eddy (Portugués (Brasil))"
