#!/bin/bash
# Present-path stage split and window-side memory (docs/refactor/baseline.md rows 9b and 8).
# The real session window (RenderHarness) against four local test servers, default settings
# (late-latch JIT on, interpolation off), plus interpolation auto for the memory row:
#   flow   = --fps 60 --motion bar     (1080p and 4K; batch off, auto)
#   flow59 = --fps 59 --motion bar     (1080p, off only: the arrival phase drifts, unlike 60 fps
#            from a server on the same clock, which locks to one phase against the vsync)
#   sparse = --fps 7  --motion small   (1080p and 4K; off only; 7 fps so the arrival phase drifts
#            against the display's vsync instead of locking to it)
# Window 480x300 pt, alpha 0.2, bottom-right, never activated. Refuses to run on a locked screen
# and stops between runs if the screen locks.
#   render_stages.sh OUTDIR [HARNESS]   (REPS=3, ports 35120-35124)
# Then: python3 scripts/bench/baseline/render_stages.py OUTDIR
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
OUT=$1; BIN=${2:-$ROOT/.build-harness/render/release/RenderHarness}
mkdir -p "$OUT"
REPS=${REPS:-3}
locked() { [ "$("$ROOT/scripts/screen-locked.sh")" != 0 ]; }
locked && { echo "screen locked (or unknown): not running"; exit 2; }
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do pkill -P "$p" 2>/dev/null; kill "$p" 2>/dev/null; done; }
trap cleanup EXIT INT TERM
S="$ROOT/scripts/test-gfx-server.sh"
"$S" 35120 --codec avc420 --fps 60 --motion bar > "$OUT/server-flow-1080.log" 2>&1 & PIDS+=($!)
"$S" 35121 --codec avc420 --fps 60 --motion bar --size 3840x2160 > "$OUT/server-flow-4k.log" 2>&1 & PIDS+=($!)
"$S" 35122 --codec avc420 --fps 7 --motion small > "$OUT/server-sparse-1080.log" 2>&1 & PIDS+=($!)
"$S" 35123 --codec avc420 --fps 7 --motion small --size 3840x2160 > "$OUT/server-sparse-4k.log" 2>&1 & PIDS+=($!)
"$S" 35124 --codec avc420 --fps 59 --motion bar > "$OUT/server-flow59-1080.log" 2>&1 & PIDS+=($!)
sleep 5
for rep in $(seq 0 $((REPS - 1))); do
  for run in flow-1080 flow-4k flow59-1080 sparse-1080 sparse-4k; do
    locked && { echo "screen locked: stopping"; exit 3; }
    case $run in
      flow-1080)   args=(port=35120 seconds=6 batch=off@fast,auto@fast) ;;
      flow-4k)     args=(port=35121 seconds=6 batch=off@fast,auto@fast remote=3840x2160) ;;
      flow59-1080) args=(port=35124 seconds=8 batch=off@fast) ;;
      sparse-1080) args=(port=35122 seconds=10 batch=off@fast) ;;
      sparse-4k)   args=(port=35123 seconds=10 batch=off@fast remote=3840x2160) ;;
    esac
    log="$OUT/$run.$rep.log"
    ( exec "$BIN" "${args[@]}" warmup=2 codec=avc420 label="$run" tracelog="$OUT/$run.$rep.jsonl" > "$log" 2>&1 ) &
    w=$!; ( sleep 60; kill $w 2>/dev/null ) & k=$!
    wait $w; kill $k 2>/dev/null
    echo "$run #$rep: $(grep -c '^RESULT' "$log") results"
  done
done
python3 "$ROOT/scripts/bench/baseline/render_stages.py" "$OUT"
