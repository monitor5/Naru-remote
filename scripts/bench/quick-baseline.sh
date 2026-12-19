#!/bin/bash
# Quick regression check for refactors (about 2.5 minutes, 127.0.0.1 only, ports 35110/35111):
# one run per row of the network baseline (scripts/bench/baseline/run.py, docs/refactor/baseline.md)
# with the naru-probe of this tree. Local pattern server 1080p60 AVC420 through relay2.py.
#   scripts/bench/quick-baseline.sh [label]           (ROWS=a,b,c and REPS=N override the defaults)
# The full baseline with medians over 3 runs and a before/after comparison:
#   python3 scripts/bench/baseline/run.py OUT before=PROBE_A after=PROBE_B; .../report.py OUT
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"; cd "$ROOT"
LABEL="${1:-$(git rev-parse --short HEAD 2>/dev/null || echo tree)}"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
swift build --product naru-probe >/dev/null
python3 scripts/bench/baseline/run.py "$OUT" "$LABEL=$ROOT/.build/debug/naru-probe" --port 35110 --reps "${REPS:-1}" \
  --rows "${ROWS:-normal,rtt150,jitter40,stall150,stall500,tcploss2,udploss2,cap2mbit,outage3}" >/dev/null
python3 scripts/bench/baseline/report.py "$OUT"
