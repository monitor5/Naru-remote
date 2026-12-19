#!/bin/bash
# Session chrome (connection bar + hint) on the real displays: screenshots light/dark × en/ko and the
# behaviour log (docs/handoff/chrome.md). Own borderless windows, a few seconds each; pointer put back.
# Not a pass/fail suite: the shots are for eyes, behaviour.log is read by a person.
#   run.sh             build only; nothing is shown
#   run.sh --onscreen  build and take the shots (+ behaviour: activates its own windows briefly); screen unlocked
# Build output and shots: <repo>/.build-harness/chrome-shots/ (shots/).
set -u
H="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$H/../../.." && pwd)"
OUT="$ROOT/.build-harness/chrome-shots"; mkdir -p "$OUT"
swift build --package-path "$H" --scratch-path "$OUT" > "$OUT/build.log" 2>&1 \
  || { grep error "$OUT/build.log" | head -5; echo "FAIL chrome-shots build"; exit 1; }
if [[ " $* " != *" --onscreen "* ]]; then echo "PASS chrome-shots build-only"; exit 0; fi
[ "$("$ROOT/scripts/screen-locked.sh")" = "0" ] || { echo "The screen is locked (or the lock state is unknown): not running."; echo "FAIL chrome-shots screen locked"; exit 2; }
B="$OUT/debug/ChromeHarness"; S="$OUT/shots"; mkdir -p "$S"
trap 'pkill -f "^$B" 2>/dev/null; true' EXIT INT TERM
rc=0
for a in light dark; do for l in en ko; do "$B" shots "$S" $a $l || rc=1; done; done
"$B" behaviour "$S" || rc=1
echo "shots and behaviour.log: $S"
[ $rc = 0 ] && echo "PASS chrome-shots (shots taken; look at them)" || { echo "FAIL chrome-shots"; exit 1; }
