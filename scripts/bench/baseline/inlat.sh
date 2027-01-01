#!/bin/bash
# Input -> socket write latency (docs/refactor/baseline.md row 9a): naru-probe --input-lat sends
# one key down+up every 50-100 ms; wlog.dylib (built here from wlog.c) records socket writes on
# the same clock; inlat.py matches them. Local test server only, ports 35140-35142.
#   inlat.sh OUTDIR LABEL=naru-probe [LABEL=naru-probe ...]     (REPS=3, 10 s per run)
# Conditions: idle (1 fps), 1080p60 AVC420, 4K60 AVC420.
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
HERE="$ROOT/scripts/bench/baseline"
OUT=$1; shift; mkdir -p "$OUT"
REPS=${REPS:-3}
clang -dynamiclib -O2 -o "$OUT/wlog.dylib" "$HERE/wlog.c" || exit 1
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do pkill -P "$p" 2>/dev/null; kill "$p" 2>/dev/null; done; }
trap cleanup EXIT INT TERM
"$ROOT/scripts/test-gfx-server.sh" 35140 --codec avc420 --fps 1 > "$OUT/server-idle.log" 2>&1 & PIDS+=($!)
"$ROOT/scripts/test-gfx-server.sh" 35141 --codec avc420 > "$OUT/server-1080.log" 2>&1 & PIDS+=($!)
"$ROOT/scripts/test-gfx-server.sh" 35142 --codec avc420 --size 3840x2160 > "$OUT/server-4k.log" 2>&1 & PIDS+=($!)
sleep 4
for rep in $(seq 0 $((REPS - 1))); do
  for spec in "$@"; do
    label=${spec%%=*} bin=${spec#*=}
    for c in idle:35140 1080p60:35141 4k60:35142; do
      name=${c%%:*} port=${c#*:} s="$OUT/$name.$label.$rep"
      size=(); [ $name = 4k60 ] && size=(--size 3840x2160)
      DYLD_INSERT_LIBRARIES="$OUT/wlog.dylib" WLOG_FILE="$s.writes" "$bin" --user test --password test --seconds 10 \
        --trust ${size[@]+"${size[@]}"} --input-lat "$s.sends" -- /v:127.0.0.1:$port /sec:tls /gfx:AVC444:on,AVC420:on \
        /network:auto /multitransport:tcp-only > "$s.log" 2>&1
      echo "$name $label #$rep: $(python3 "$HERE/inlat.py" "$s.sends" "$s.writes" --size 27 2>&1)"
    done
  done
done
