#!/bin/bash
# Render / present baseline (docs/refactor/baseline.md rows 8 and 9b): the real session window
# (RenderHarness, Tools/harness/render: SessionWindowController + MetalDesktopView + MetalRenderer +
# FrameInterpolator) against the local test server, 1080p60 and 4K60 AVC420, interpolation off
# and auto in one session. The window is 480x300 points, alpha 0.2, bottom-right, never
# activated; nothing runs while the screen is locked.
#   render.sh OUTDIR LABEL=RenderHarness-binary [LABEL=binary ...]   (REPS=3, ports 35120/35121)
# Build: Tools/harness/render/run.sh, or swift build -c release -Xswiftc -enable-testing
#   --package-path Tools/harness/render --scratch-path .build-harness/render
#   -> .build-harness/render/release/RenderHarness (its Sources/Naru* are symlinks to the app's Sources).
# For a before/after pair, build each tree's harness in its own git worktree.
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
OUT=$1; shift; mkdir -p "$OUT"
REPS=${REPS:-3}
[ "$("$ROOT/scripts/screen-locked.sh")" = 0 ] || { echo "screen locked (or unknown): not running"; exit 2; }
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do pkill -P "$p" 2>/dev/null; kill "$p" 2>/dev/null; done; }
trap cleanup EXIT INT TERM
"$ROOT/scripts/test-gfx-server.sh" 35120 --codec avc420 > "$OUT/server-1080.log" 2>&1 & PIDS+=($!)
"$ROOT/scripts/test-gfx-server.sh" 35121 --codec avc420 --size 3840x2160 > "$OUT/server-4k.log" 2>&1 & PIDS+=($!)
sleep 4
for rep in $(seq 0 $((REPS - 1))); do
  for spec in "$@"; do
    label=${spec%%=*} bin=${spec#*=}
    for res in 1080 4k; do
      if [ $res = 1080 ]; then port=35120 extra=(); else port=35121 extra=(remote=3840x2160); fi
      log="$OUT/$res.$label.$rep.log"
      # watchdog: a run never takes more than 60 s
      ( exec "$bin" port=$port seconds=6 warmup=2 batch=off@fast,auto@fast label="$label-$res" ${extra[@]+"${extra[@]}"} > "$log" 2>&1 ) &
      w=$!; ( sleep 60; kill $w 2>/dev/null ) & k=$!
      wait $w; kill $k 2>/dev/null
      echo "$res $label #$rep: $(grep -c '^RESULT' "$log") results"
    done
  done
done
python3 "$ROOT/scripts/bench/baseline/render_report.py" "$OUT"
