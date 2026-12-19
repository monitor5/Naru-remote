#!/bin/bash
# Frame interpolation on the real Windows host, harness part only (Tools/winhost/README.md rules):
# NO input, NO settings, one LOCK hold, <= ~60 s. The orchestrator first starts, in the user's
# session, a self-closing console that scrolls for ~40 s and then floods (see the request in
# docs/handoff/interpolation.md §7 "Real-host run"), then runs this script within ~5 s:
#     Tools/harness/render/winhost-render2.sh [seconds since the console started, default 5]
# The RenderHarness window (480x300 pt, alpha 0.2, bottom-right, never activated) reconnects to the
# same session at a fixed 1920x1080 over UDP. Timeline (from console start):
#   scroll phase (0-~40 s):  off@120, auto@120, x2@120 with exactness readback, auto@60
#   flood phase (from 44 s): x2@120 with exactness readback, auto@120
# Output: build/perf/render/winhost2-raw.txt (RESULT json), winhost2.txt (compact lines).
set -uo pipefail
R="$(cd "$(dirname "$0")/../../.." && pwd)"; W="$R/Tools/winhost"; OUT="$R/build/perf/render"
LOCK="$W/LOCK"; mkdir -p "$OUT"
since=${1:-5}
source "$W/winhost.env"
until mkdir "$LOCK" 2>/dev/null; do
  [ -n "$(find "$LOCK" -maxdepth 0 -mmin +5 2>/dev/null)" ] && { rm -rf "$LOCK"; continue; }
  sleep 1
done
echo "winhost-render2.sh (interpolation) pid=$$ $(date +%H:%M:%S)" > "$LOCK/holder"
( while [ -d "$LOCK" ]; do touch "$LOCK"; sleep 30; done ) & KEEP=$!
trap 'kill $KEEP 2>/dev/null; rm -rf "$LOCK"' EXIT
H="$R/.build-harness/render/release/RenderHarness"
flood=$(( 44 - since )); [ $flood -lt 30 ] && flood=30
NARU_PASS="$WIN_PASS" perl -e 'alarm shift; exec @ARGV' 75 "$H" host="$WIN_HOST" port="$WIN_PORT" user="$WIN_USER" udp=1 \
  remote=1920x1080 seconds=5 warmup=1.5 exact=10 \
  batch=off@fast,auto@fast,x2@fast@exact,auto@slow,until:$flood,x2@fast@exact,auto@fast label=win2 2>&1 \
  | grep -E "RESULT|FAIL" > "$OUT/winhost2-raw.txt"
python3 "$R/Tools/harness/render/interp-show.py" "$OUT/winhost2-raw.txt" > "$OUT/winhost2.txt"
cat "$OUT/winhost2.txt"
