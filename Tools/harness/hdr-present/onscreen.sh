#!/bin/bash
# HDR presentation, ON SCREEN (hdr.md §6.7 "pending on-screen"). Needs the screen UNLOCKED and the
# built-in XDR panel; an external SDR display is used for the move test if connected.
#
# BRIGHT CONTENT WARNING: this is the one test that shows real HDR. The window is small (about
# 336x188 pt on the built-in panel) and the bright part is smaller still: the top two patch rows of
# the synthetic stream (greys up to 10,000 nits, clipped by the panel to its headroom, ~1,000 nits
# here) cover about 336x94 pt. It stays up ~25 s (≤ 60 s watchdog), never takes keyboard focus.
#
# What it checks: the PQ layer gets EDR headroom from the system (maximumExtendedDynamicRange > 1),
# drawables reach the display, the presented drawable matches the float64 reference within 1 PQ code,
# a move to the SDR display switches the view to the sRGB layer and back. What it cannot check: the
# compositor's own tone mapping (not readable); look at the window during the 8-s hold.
# Results: <repo>/.build-harness/hdr-present/onscreen/run.log, onscreen-shot.png (an SDR screenshot, for eyes only).
set -u
H="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$H/../../.." && pwd)"
OUT="$ROOT/.build-harness/hdr-present"; O="$OUT/onscreen"; mkdir -p "$O"
locked=$("$ROOT/scripts/screen-locked.sh")
if [ "$locked" != "0" ]; then echo "The screen is locked (or the lock state is unknown): not running."; echo "FAIL hdr-present-onscreen screen locked"; exit 2; fi
trap 'pkill -f "^$OUT/harness/debug/HDRPresent" 2>/dev/null; rm -rf "$O/dump"' EXIT INT TERM
mkdir -p "$O/dump"; CT="$OUT/colourtest"
[ -x "$CT" ] || bash "$H/colourtest/mk-colourtest.sh" "$ROOT/Frameworks/FreeRDP.xcframework" "$CT" || exit 1
"$CT" dump "$O/dump" 640 360 > /dev/null || exit 1
swift build --package-path "$H/harness" --scratch-path "$OUT/harness" 2>&1 | grep -E "error:|Build complete" || exit 1
WATCHDOG=60 "$OUT/harness/debug/HDRPresent" "$O/dump" onscreen 2>&1 | grep -E "^\[" | tee "$O/run.log"
grep -q "RESULT [0-9]* passed, 0 failed" "$O/run.log" && echo "PASS hdr-present-onscreen" || { echo "FAIL hdr-present-onscreen"; exit 1; }
