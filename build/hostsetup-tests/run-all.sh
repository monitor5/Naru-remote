#!/bin/bash
# Host setup runtime tests (hostsetup-runtime.md). Local servers only (ports 35310–35349); never a real host.
#   run-all.sh            unit + e2e (+ ASan e2e with --asan) ; on-screen checks with --onscreen (screen unlocked)
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"; T="$ROOT/build/hostsetup-tests"
cd "$T" && swift test --scratch-path "$ROOT/.build-hostsetup-tests" 2>&1 | grep -E "error:|Executed .* tests" | tail -2
swift build --scratch-path "$ROOT/.build-hostsetup-tests" --product hs-client 2>&1 | grep -E "error|Build complete"
( cd "$T/tests" && python3 e2e.py | grep -E "FAIL|SUMMARY" )
if [[ " $* " == *" --asan "* ]]; then
  swift build --scratch-path "$ROOT/.build-hostsetup-asan" --product hs-client --sanitize=address 2>&1 | grep -E "error|Build complete"
  ( cd "$T/tests" && ASAN_OPTIONS=halt_on_error=1 python3 e2e.py --client "$ROOT/.build-hostsetup-asan/debug/hs-client" --port 35350 | grep -E "FAIL|SUMMARY" )
fi
if [[ " $* " == *" --onscreen "* ]]; then
  [ "$("$ROOT/scripts/screen-locked.sh")" = "0" ] || { echo "screen locked: on-screen checks skipped"; exit 0; }
  O="$T/onscreen"; L="$O/logs"; mkdir -p "$L"; B="$ROOT/.build-hostsetup-onscreen/debug/HSTest"
  swift build --package-path "$O" --scratch-path "$ROOT/.build-hostsetup-onscreen" 2>&1 | grep -E "error|Build complete"
  "$ROOT/build/multimon-tests/phase2b/mm-server.sh" 35331 --log WARN > "$L/mm-server.log" 2>&1 & SP=$!
  sleep 3; WATCHDOG=60 "$B" timers 35331 > "$L/timers.log" 2>&1; kill $SP; grep -E "FAIL|RESULT" "$L/timers.log"
  (sleep 40; echo quit) | "$T/server/hs-server" --port 35334 --cert "$ROOT/build/testserver/naru-test.crt" --key "$ROOT/build/testserver/naru-test.key" > "$L/hs-server.log" 2>&1 & SP=$!
  sleep 2; HS_SCRATCH="${TMPDIR:-/tmp}" WATCHDOG=60 "$B" panel 35334 > "$L/panel.log" 2>&1; kill $SP 2>/dev/null; grep -E "FAIL|RESULT" "$L/panel.log"
fi
