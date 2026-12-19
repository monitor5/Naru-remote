#!/bin/bash
# HDR presentation, OFFSCREEN (hdr.md §6.7) — works with the screen locked, nothing is shown.
#  1. colourtest dump: synthetic PQ / HLG / wide-gamut-SDR 10-bit HEVC + float64 references (1280x720)
#  2. HDRPresent: real engine decode + facade colour hook (fake session) → real MetalRenderer /
#     MetalDesktopView in hidden windows → drawables read back, compared with the references
#  3. SDRCheck base vs new: the same synthetic SDR desktop through the renderer before the HDR step
#     (baseline-src) and the tree; drawable hashes must be identical
# Logs: hdrpresent.log, sdrcheck-base.log, sdrcheck-new.log. Scratch output is deleted.
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
T="$ROOT/build/hdr-tests"; P="$T/present"; D="$(mktemp -d)"
trap 'rm -rf "$D"' EXIT
[ -x "$T/bin/colourtest-cur" ] || sh "$T/mk-colourtest.sh" "$ROOT/Frameworks/FreeRDP.xcframework" "$T/bin/colourtest-cur" || exit 1
"$T/bin/colourtest-cur" dump "$D" 1280 720 || exit 1
swift build --package-path "$P/harness" --scratch-path "$P/harness/.build" 2>&1 | grep -E "error:|Build complete" || exit 1
WATCHDOG=120 "$P/harness/.build/debug/HDRPresent" "$D" 2>&1 | grep -E "^\[" | tee "$P/hdrpresent.log"
for v in base new; do
  swift build --package-path "$P/sdrcheck-$v" --scratch-path "$P/sdrcheck-$v/.build" 2>&1 | grep -E "error:|Build complete" || exit 1
  "$P/sdrcheck-$v/.build/debug/SDRCheck" 2>&1 | grep -E "^hash|^1:1|RESULT|FAIL|WATCHDOG" > "$P/sdrcheck-$v.log"
done
cat "$P/sdrcheck-new.log"
diff "$P/sdrcheck-base.log" "$P/sdrcheck-new.log" > /dev/null && echo "SDR drawables before/after: IDENTICAL" || { echo "SDR drawables before/after: DIFFER"; exit 1; }
