#!/bin/bash
# Host setup runtime (docs/handoff/hostsetup-runtime.md §5). Local servers only; never a real host.
#   run.sh             e2e: hs-client (real facade) <-> server/hs-server, ports 35240-35254. No screen needed.
#   run.sh --asan      also the e2e with an ASan hs-client, ports 35270-35284
#   run.sh --onscreen  on-screen checks instead (HSTest timers + panel, ports 35255-35256); screen must be unlocked
# Build output and logs: <repo>/.build-harness/hostsetup/. Last line: PASS/FAIL hostsetup <passed>/<total>.
set -u
H="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$H/../../.." && pwd)"
OUT="$ROOT/.build-harness/hostsetup"; mkdir -p "$OUT"
export HS_OUT="$OUT"
cleanup() {   # only what this script started: its own binaries under $OUT
  [ -n "${SP:-}" ] && kill "$SP" 2>/dev/null
  pkill -f "^$OUT/hs-server" 2>/dev/null; pkill -f "^$OUT/(debug|asan)" 2>/dev/null
  pkill -f "^$OUT/onscreen" 2>/dev/null; pkill -f "multimon-onscreen/mm-server.sh 35255" 2>/dev/null
  pkill -f "freerdp-shadow-cli /port:35255" 2>/dev/null
  true
}
trap cleanup EXIT INT TERM

if [[ " $* " == *" --onscreen "* ]]; then
  [ "$("$ROOT/scripts/screen-locked.sh")" = "0" ] || { echo "The screen is locked (or the lock state is unknown): not running."; echo "FAIL hostsetup-onscreen screen locked"; exit 2; }
  L="$OUT/onscreen-logs"; mkdir -p "$L"; B="$OUT/onscreen/debug/HSTest"
  [ -x "$OUT/hs-server" ] || sh "$H/server/build.sh" "$OUT/hs-server" >/dev/null || { echo "FAIL hostsetup-onscreen hs-server build"; exit 1; }
  swift build --package-path "$H/onscreen" --scratch-path "$OUT/onscreen" 2>&1 | grep -E "error|Build complete" || { echo "FAIL hostsetup-onscreen build"; exit 1; }
  "$ROOT/Tools/harness/multimon-onscreen/mm-server.sh" 35255 --log WARN > "$L/mm-server.log" 2>&1 & SP=$!
  sleep 3; WATCHDOG=60 "$B" timers 35255 > "$L/timers.log" 2>&1; kill $SP 2>/dev/null
  (sleep 40; echo quit) | "$OUT/hs-server" --port 35256 --cert "$ROOT/build/testserver/naru-test.crt" --key "$ROOT/build/testserver/naru-test.key" > "$L/hs-server.log" 2>&1 & SP=$!
  sleep 2; HS_SCRATCH="$OUT/scratch" WATCHDOG=60 "$B" panel 35256 > "$L/panel.log" 2>&1; kill $SP 2>/dev/null
  grep -hE "FAIL|RESULT" "$L/timers.log" "$L/panel.log"
  bad=$(cat "$L/timers.log" "$L/panel.log" | grep -cE "FAIL")
  [ "$bad" = 0 ] && echo "PASS hostsetup-onscreen (logs $L)" || echo "FAIL hostsetup-onscreen (logs $L)"
  [ "$bad" = 0 ]; exit
fi

t0=$SECONDS
if [ ! -x "$OUT/hs-server" ] || [ "$H/server/hs-server.c" -nt "$OUT/hs-server" ]; then
  sh "$H/server/build.sh" "$OUT/hs-server" > "$OUT/hs-server-build.log" 2>&1 || { tail -5 "$OUT/hs-server-build.log"; echo "FAIL hostsetup hs-server build"; exit 1; }
fi
swift build --package-path "$H" --scratch-path "$OUT" --product hs-client > "$OUT/build.log" 2>&1 \
  || { grep -E "error" "$OUT/build.log" | head -5; echo "FAIL hostsetup build"; exit 1; }
( cd "$H/tests" && python3 e2e.py ) > "$OUT/e2e.log" 2>&1; rc=$?
grep -E "FAIL" "$OUT/e2e.log"
sum=$(grep "^SUMMARY" "$OUT/e2e.log" | tail -1 | awk '{print $2}')
if [[ " $* " == *" --asan "* ]]; then
  swift build --package-path "$H" --scratch-path "$OUT/asan" --product hs-client --sanitize=address > "$OUT/build-asan.log" 2>&1 || { echo "FAIL hostsetup asan build"; exit 1; }
  ( cd "$H/tests" && ASAN_OPTIONS=halt_on_error=1 python3 e2e.py --client "$OUT/asan/debug/hs-client" --port 35270 ) > "$OUT/e2e-asan.log" 2>&1 || rc=1
  grep -E "FAIL|SUMMARY" "$OUT/e2e-asan.log"
  sum="$sum asan $(grep "^SUMMARY" "$OUT/e2e-asan.log" | tail -1 | awk '{print $2}')"
fi
echo "e2e logs: $OUT/e2e.log, $OUT/logs/  ($((SECONDS - t0)) s)"
if [ $rc = 0 ] && [ -n "$sum" ]; then echo "PASS hostsetup $sum"; else echo "FAIL hostsetup ${sum:-no-summary}"; exit 1; fi
