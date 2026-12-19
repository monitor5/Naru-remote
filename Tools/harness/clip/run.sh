#!/bin/bash
# Clipboard loopback suite: builds clip-server, harness, appclient, pbtool (into
# .build-harness/clip/) and runs the scenarios that need no screen, on ports 35200-35239.
# usage: run.sh [--general] [--long] [--no-build]
#   default    loop 19, mask 8, stress 6, cycles 1 (30 connect/free cycles),
#              app/two 10, app/reconnect 9 (all on named pasteboards)
#   --general  also files 3, app/files2 7, app/realapps 6: these use the user's GENERAL
#              pasteboard (saved and restored, but a clipboard in use is disturbed meanwhile)
#   --long     also an ASan build and loop/mask/stress/cycles under ASan
# Last line: PASS clip <passed>/<total> or FAIL clip <passed>/<total>.
set -u
. "$(dirname "$0")/env.sh"
GENERAL=0; LONG=0; BUILD=1
for a in "$@"; do case "$a" in
  --general) GENERAL=1;; --long) LONG=1;; --no-build) BUILD=0;;
  *) echo "usage: $0 [--general] [--long] [--no-build]"; exit 2;; esac; done
LOG="$WORK/logs"; mkdir -p "$LOG"

# Stop everything this run started: our descendants, plus any binary run from $BINDIR.
kill_tree() { local p c; for c in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$c"; done; kill -9 "$1" 2>/dev/null; }
cleanup() {
  for c in $(pgrep -P $$ 2>/dev/null); do kill_tree "$c"; done
  pkill -9 -f "^$BINDIR/" 2>/dev/null
  rm -f "$WORK"/*.fifo "$WORK"/out/app/*.fifo 2>/dev/null
}
trap cleanup EXIT
trap 'exit 130' INT TERM

PASSED=0; TOTAL=0; BAD=0
# scenario <name> <expected passes> <timeout s> <command...>
scenario() {
  local name=$1 want=$2 tmo=$3; shift 3
  local out="$LOG/$name.log" t0=$SECONDS
  ( "$@" ) > "$out" 2>&1 &
  local pid=$! w=0
  while kill -0 $pid 2>/dev/null && [ $w -lt $((tmo*10)) ]; do sleep 0.1; w=$((w+1)); done
  local timed=0; kill -0 $pid 2>/dev/null && { timed=1; kill_tree $pid; }
  wait $pid 2>/dev/null
  local p f; p=$(grep -c '^PASS ' "$out"); f=$(grep -c '^FAIL ' "$out")
  [ "$p" -gt "$want" ] && p=$want
  TOTAL=$((TOTAL+want)); PASSED=$((PASSED+p))
  if [ $timed = 0 ] && [ "$f" = 0 ] && [ "$p" = "$want" ]; then
    printf '  ok   %-16s %3d/%-3d %4ds\n' "$name" "$p" "$want" $((SECONDS-t0))
  else
    BAD=1
    printf '  FAIL %-16s %3d/%-3d %4ds%s  (log: %s)\n' "$name" "$p" "$want" $((SECONDS-t0)) \
      "$([ $timed = 1 ] && echo " timeout")" "$out"
    grep '^FAIL ' "$out" | head -5 | sed 's/^/         /'
  fi
}

if [ $BUILD = 1 ]; then
  echo "== build"
  { bash "$CLIP/server/build.sh" && bash "$CLIP/build.sh"; } > "$LOG/build.log" 2>&1 \
    || { tail -20 "$LOG/build.log"; echo "FAIL clip 0/0"; exit 1; }
  if [ $LONG = 1 ]; then
    SAN=address bash "$CLIP/build.sh" > "$LOG/build-asan.log" 2>&1 \
      || { tail -20 "$LOG/build-asan.log"; echo "FAIL clip 0/0"; exit 1; }
  fi
fi
[ -f "$CERT" ] || { echo "missing test certificate $CERT"; echo "FAIL clip 0/0"; exit 1; }
mkdir -p "$WORK/t"; python3 "$CLIP/gen.py" "$WORK/t" || { echo "FAIL clip 0/0"; exit 1; }

echo "== scenarios (logs: $LOG)"
S="$CLIP/scenarios"; A="$CLIP/app"
scenario loop      19  60 bash "$S/loop.sh"
scenario mask       8  60 bash "$S/mask.sh"
scenario stress     6  90 bash "$S/stress.sh"
scenario cycles     1 150 bash "$S/cycles.sh" "$BINDIR/harness" 30
scenario app-two   10  90 bash "$A/two.sh"
scenario app-reconnect 9 240 bash "$A/reconnect.sh"
if [ $GENERAL = 1 ]; then
  scenario files      3  60 bash "$S/files.sh"
  scenario app-files2 7  90 bash "$A/files2.sh"
  scenario app-realapps 6 90 bash "$A/realapps.sh"
fi
if [ $LONG = 1 ]; then
  scenario loop-asan   19  90 bash "$S/loop.sh" "$BINDIR/harness-asan"
  scenario mask-asan    8  90 bash "$S/mask.sh" "$BINDIR/harness-asan"
  scenario stress-asan  6 150 bash "$S/stress.sh" "$BINDIR/harness-asan"
  scenario cycles-asan  1 240 bash "$S/cycles.sh" "$BINDIR/harness-asan" 40
fi
cleanup
[ $BAD = 0 ] && { echo "PASS clip $PASSED/$TOTAL"; exit 0; }
echo "FAIL clip $PASSED/$TOTAL"; exit 1
