#!/bin/bash
# One-command reproduction of build/bench/REPORT.md's measurements.
#   scripts/run-bench.sh [--runs N] [--only codecs,pacing,...]
# Builds the test server (scripts/test-gfx-server.sh, first use only) and the measuring client
# (scripts/bench/build-client.sh: naru-bench against Sources/NaruEngine + Frameworks/FreeRDP.xcframework),
# then runs scripts/bench/bench.py. Raw logs: build/bench/raw/<experiment>/..., aggregated numbers:
# build/bench/results.json and build/bench/results.md. Ports used: 33936 (server), 33937 (relay).
# Takes about an hour with the default 5 runs per configuration; nothing leaves 127.0.0.1.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/build/freerdp-testbench/server/shadow/cli/freerdp-shadow-cli"
if [ ! -x "$BIN" ]; then
  "$ROOT/scripts/test-gfx-server.sh" --build-only
fi
"$ROOT/scripts/bench/build-client.sh"
python3 "$ROOT/scripts/bench/bench.py" "$@"
python3 "$ROOT/scripts/bench/tables.py" > "$ROOT/build/bench/results.md"
echo "tables: $ROOT/build/bench/results.md"
