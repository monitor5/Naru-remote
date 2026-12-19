#!/bin/bash
# Multi-monitor engine memory (docs/refactor/baseline.md row 8, headless part): the multi-monitor
# test bench (Tools/harness/multimon-onscreen/mm-server.sh, progressive, 30 fps small motion) and
# naru-probe with two 4K monitors side by side (7680x2160 framebuffer) or one 4K monitor.
# Peak RSS / footprint from /usr/bin/time -l. Port 35150.
#   multimon.sh OUTDIR LABEL=naru-probe [LABEL=naru-probe ...]     (REPS=3, 10 s per run)
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
OUT=$1; shift; mkdir -p "$OUT"
REPS=${REPS:-3}
# A fresh server per run: the test bench keeps the last layout, so a 1-monitor run after a
# 2-monitor run would still get the 7680x2160 desktop.
SRV=""
trap '[ -n "$SRV" ] && kill $SRV 2>/dev/null' EXIT INT TERM
for rep in $(seq 0 $((REPS - 1))); do
  for spec in "$@"; do
    label=${spec%%=*} bin=${spec#*=}
    for c in "1x4k:3840x2160@0,0*" "2x4k:3840x2160@0,0*;3840x2160@3840,0"; do
      name=${c%%:*} mons=${c#*:} s="$OUT/$name.$label.$rep"
      "$ROOT/Tools/harness/multimon-onscreen/mm-server.sh" 35150 --log WARN > "$s.server.log" 2>&1 & SRV=$!
      sleep 3
      /usr/bin/time -l -o "$s.time" "$bin" --user test --password test --seconds 10 --trust --monitors "$mons" \
        -- /v:127.0.0.1:35150 /sec:tls /gfx /network:auto /multitransport:tcp-only > "$s.log" 2>&1
      rss=$(awk '/maximum resident set size/ {printf "%.0f", $1/1e6}' "$s.time")
      fp=$(awk '/peak memory footprint/ {printf "%.0f", $1/1e6}' "$s.time")
      kill $SRV 2>/dev/null; wait $SRV 2>/dev/null; SRV=""
      echo "$name $label #$rep: $(grep -m1 '^desktop:' "$s.log" | cut -c1-40) | $(grep -m1 '^frames:' "$s.log") | RSS $rss MB footprint $fp MB"
    done
  done
done
