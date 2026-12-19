#!/bin/bash
# HDR presentation, OFFSCREEN (docs/handoff/hdr.md §6.7) — works with the screen locked, nothing visible
# (windows at alpha 0.02, never activated). No network.
#  1. colourtest dump: synthetic PQ / HLG / wide-gamut-SDR 10-bit HEVC + float64 references (1280x720)
#  2. HDRPresent: real engine decode + facade colour hook (fake session) → real MetalRenderer /
#     MetalDesktopView in hidden windows → drawables read back, compared with the references (doc: 31/31)
#  3. SDRCheck: a synthetic SDR desktop through the renderer; drawable hashes must equal
#     sdrcheck/expected-hashes.txt (recorded from the renderer before the HDR step, build/hdr-tests/present/sdrcheck-base)
#   run.sh --onscreen   the visible EDR check instead (onscreen.sh; screen must be unlocked, bright content)
# Build output and logs: <repo>/.build-harness/hdr-present/. Last line: PASS/FAIL hdr-present <passed>/<total>.
set -u
H="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$H/../../.." && pwd)"
[[ " $* " == *" --onscreen "* ]] && exec "$H/onscreen.sh"
OUT="$ROOT/.build-harness/hdr-present"; mkdir -p "$OUT"; D="$(mktemp -d)"
trap 'pkill -f "^$OUT/(harness|sdrcheck)/debug" 2>/dev/null; rm -rf "$D"' EXIT INT TERM
t0=$SECONDS
CT="$OUT/colourtest"
if [ ! -x "$CT" ] || [ "$H/colourtest/colourtest.m" -nt "$CT" ]; then
  bash "$H/colourtest/mk-colourtest.sh" "$ROOT/Frameworks/FreeRDP.xcframework" "$CT" > "$OUT/colourtest-build.log" 2>&1 \
    || { tail -5 "$OUT/colourtest-build.log"; echo "FAIL hdr-present colourtest build"; exit 1; }
fi
"$CT" dump "$D" 1280 720 > "$OUT/colourtest-dump.log" 2>&1 || { echo "FAIL hdr-present colourtest dump"; exit 1; }
for p in harness sdrcheck; do
  swift build --package-path "$H/$p" --scratch-path "$OUT/$p" > "$OUT/build-$p.log" 2>&1 \
    || { grep error "$OUT/build-$p.log" | head -5; echo "FAIL hdr-present build $p"; exit 1; }
done
WATCHDOG=120 "$OUT/harness/debug/HDRPresent" "$D" 2>&1 | grep -E "^\[" > "$OUT/hdrpresent.log"
grep -E "FAIL|RESULT" "$OUT/hdrpresent.log"
res=$(grep -E "RESULT [0-9]+ passed" "$OUT/hdrpresent.log" | tail -1)
pass=$(echo "$res" | sed -E 's/.*RESULT ([0-9]+) passed, ([0-9]+) failed.*/\1/'); fail=$(echo "$res" | sed -E 's/.*RESULT ([0-9]+) passed, ([0-9]+) failed.*/\2/')
[ -n "$res" ] || { pass=0; fail=1; echo "HDRPresent: no RESULT line"; }
WATCHDOG=60 "$OUT/sdrcheck/debug/SDRCheck" 2>&1 | grep -E "^hash|^1:1|RESULT|FAIL|WATCHDOG" > "$OUT/sdrcheck.log"
if diff "$H/sdrcheck/expected-hashes.txt" "$OUT/sdrcheck.log" > "$OUT/sdrcheck.diff"; then
  echo "SDR drawables vs recorded pre-HDR hashes: IDENTICAL"; pass=$((pass + 1))
else
  echo "SDR drawables vs recorded pre-HDR hashes: DIFFER"; cat "$OUT/sdrcheck.diff"; fail=$((fail + 1))
fi
echo "logs: $OUT/hdrpresent.log, $OUT/sdrcheck.log  ($((SECONDS - t0)) s)"
if [ "$fail" = 0 ]; then echo "PASS hdr-present $pass/$((pass + fail))"; else echo "FAIL hdr-present $pass/$((pass + fail))"; exit 1; fi
