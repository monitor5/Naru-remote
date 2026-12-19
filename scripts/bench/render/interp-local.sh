#!/bin/bash
# Frame-interpolation checks in the real session window (RenderHarness: 480x300 pt, alpha 0.2,
# bottom-right, never activated) against the local GFX test server. Writes RESULT lines to
# build/perf/render/interp-<tag>.txt. Usage: interp-local.sh [timing|exact|big|leaks|all]
set -uo pipefail
R="$(cd "$(dirname "$0")/../../.." && pwd)"; OUT="$R/build/perf/render"; H="$R/.build-harness/render/release/RenderHarness"  # Tools/harness/render (run.sh builds it)
what=${1:-all}
server() { # port size fps motion codec
  "$R/scripts/test-gfx-server.sh" $1 --size $2 --fps $3 --motion $4 --codec $5 --logfile "$OUT/srv-$1.log" > "$OUT/srv-$1.out" 2>&1 &
  echo $! > "$OUT/srv-$1.pid"
  for i in $(seq 100); do nc -z 127.0.0.1 $1 2>/dev/null && return 0; sleep 0.2; done; return 1
}
stop() { kill $(cat "$OUT/srv-$1.pid") 2>/dev/null; wait $(cat "$OUT/srv-$1.pid") 2>/dev/null; rm -f "$OUT/srv-$1.pid"; }
run() { perl -e 'alarm shift; exec @ARGV' "$@"; }
if [ $what = timing ] || [ $what = all ]; then
  server 33981 1920x1080 30 full avc420
  run 120 "$H" port=33981 remote=1920x1080 seconds=6 warmup=2 batch=off@fast,auto@fast,off@slow,auto@slow,x2@slow,auto@slow,auto@slow label=t30 2>&1 | grep -E "RESULT|FAIL" > "$OUT/interp-timing30.txt"
  stop 33981
  server 33982 1920x1080 60 full avc420
  run 60 "$H" port=33982 remote=1920x1080 seconds=6 warmup=2 batch=off@fast,auto@fast,x2@fast label=t60 2>&1 | grep -E "RESULT|FAIL" > "$OUT/interp-timing60.txt"
  stop 33982
fi
if [ $what = exact ] || [ $what = all ]; then
  server 33983 1920x1080 30 full avc420
  run 60 "$H" port=33983 remote=1920x1080 seconds=5 warmup=2 exact=12 batch=x2@slow,auto@fast label=ex30 2>&1 | grep -E "RESULT|FAIL" > "$OUT/interp-exact30.txt"
  stop 33983
fi
if [ $what = big ] || [ $what = all ]; then
  server 33984 2560x1600 28 full avc420
  run 60 "$H" port=33984 remote=2560x1600 seconds=6 warmup=2 batch=auto@fast,x2@slow label=full1600 2>&1 | grep -E "RESULT|FAIL" > "$OUT/interp-full1600.txt"
  stop 33984
fi
if [ $what = leaks ] || [ $what = all ]; then
  server 33985 1920x1080 30 full avc420
  run 150 "$H" port=33985 remote=1920x1080 cycles=10 interp=auto label=leaks10 leakslog="$OUT/interp-leaks.log" 2>&1 | grep -E "RESULT|FAIL|cycle" > "$OUT/interp-leaks.txt"
  stop 33985
fi
echo done
