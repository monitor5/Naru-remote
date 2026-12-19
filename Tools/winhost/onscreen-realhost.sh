#!/bin/bash
# Real-host checks that need a real session window (screen UNLOCKED): the display-mode
# reconnect across the H.264 envelope with `.nativeResolution`. No input is sent to Windows.
# The session changes the remote size (Windows re-layouts the user's windows) and ends by
# restoring 1920×1080 with a short read-only probe session.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$DIR/../.." && pwd)"
O="$ROOT/build/multimon-tests/onscreen"
locked=$(swift -e 'import CoreGraphics; import Foundation
let d = CGSessionCopyCurrentDictionary() as? [String: Any]; print((d?["CGSSessionScreenIsLocked"] as? Int) ?? 0)' 2>/dev/null | tail -1)
[ "$locked" = "0" ] || { echo "The screen is locked: not running."; exit 2; }
source "$DIR/winhost.env"
swift build --package-path "$O/harness" --scratch-path "$O/.build" 2>&1 | grep -E "error:|Build complete" || exit 1
LOCK="$DIR/LOCK"
until mkdir "$LOCK" 2>/dev/null; do
  [ -n "$(find "$LOCK" -maxdepth 0 -mmin +5 2>/dev/null)" ] && { rm -rf "$LOCK"; continue; }
  sleep 1
done
echo "onscreen-realhost.sh pid=$$ $(date +%H:%M:%S)" > "$LOCK/holder"
( while [ -d "$LOCK" ]; do touch "$LOCK"; sleep 30; done ) & KEEP=$!
trap 'kill $KEEP 2>/dev/null; rm -rf "$LOCK"' EXIT
mkdir -p "$DIR/logs"
MM_HOST="$WIN_HOST" MM_PORT="$WIN_PORT" MM_USER="$WIN_USER" NARU_PASS="$WIN_PASS" WATCHDOG=60 \
  "$O/.build/debug/MMTest" h264 0 2>&1 | sed "s/$WIN_PASS/****/g" > "$DIR/logs/onscreen-h264.log"
grep -E "^\[ *[0-9.]+\] (PASS|FAIL|RESULT)" "$DIR/logs/onscreen-h264.log" | cut -c1-260
kill $KEEP 2>/dev/null; rm -rf "$LOCK"; trap - EXIT
# put the Windows desktop back to 1920×1080
"$DIR/probe.sh" restore-1080 --seconds 3 --log 0 --no-stats --size 1920x1080 -- "/gfx:AVC444:on,AVC420:on" /multitransport:tcp-only -clipboard /audio-mode:none | tail -1
