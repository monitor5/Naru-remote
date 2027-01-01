#!/bin/bash
# Real Windows host, multi-monitor full screen in real session windows (screen UNLOCKED).
# No input is sent. The remote layout changes (Windows re-layouts the user's windows) — only
# run it when the user has agreed. Ends by restoring 1920×1080 with a read-only probe session.
#   onscreen-multimon.sh [seconds per run, default 5] [modes…, default: two all]
#   modes: two = built-in (primary) + one external; all = every display (MonitorMode.all)
# Windows are dimmed (alpha 0.3), never activated, closed after each run (watchdog 45 s).
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$DIR/../.." && pwd)"
O="$ROOT/build/multimon-tests/onscreen"
[ "$("$ROOT/scripts/screen-locked.sh")" = "0" ] || { echo "The screen is locked: not running."; exit 2; }
secs=${1:-5}; shift 2>/dev/null || true
modes=("$@"); [ ${#modes[@]} -eq 0 ] && modes=(two all)
source "$DIR/winhost.env"
swift build --package-path "$O/harness" --scratch-path "$O/.build" 2>&1 | grep -E "error:|Build complete" || exit 1
LOCK="$DIR/LOCK"
until mkdir "$LOCK" 2>/dev/null; do
  [ -n "$(find "$LOCK" -maxdepth 0 -mmin +5 2>/dev/null)" ] && { rm -rf "$LOCK"; continue; }
  sleep 1
done
echo "onscreen-multimon.sh pid=$$ $(date +%H:%M:%S)" > "$LOCK/holder"
( while [ -d "$LOCK" ]; do touch "$LOCK"; sleep 30; done ) & KEEP=$!
trap 'kill $KEEP 2>/dev/null; rm -rf "$LOCK"' EXIT
mkdir -p "$DIR/logs"
for m in "${modes[@]}"; do
  echo "== $m"
  # a mode may carry options after a comma: "two,tcp"
  ( sleep 4; for i in $(seq $(( secs / 2 ))); do ps -o %cpu= -p "$(pgrep -n -f 'MMTest realhost')" 2>/dev/null | sed 's/^/MMTest cpu %: /'; sleep 2; done ) > "$DIR/logs/onscreen-multimon-$m.cpu" &
  CPUPID=$!
  MM_HOST="$WIN_HOST" MM_PORT="$WIN_PORT" MM_USER="$WIN_USER" NARU_PASS="$WIN_PASS" WATCHDOG=$(( secs + 30 )) \
    "$O/.build/debug/MMTest" realhost 0 ${m//,/ } "seconds=$secs" 2>&1 | sed "s/$WIN_PASS/****/g" > "$DIR/logs/onscreen-multimon-$m.log"
  wait $CPUPID
  grep -E "^\[ *[0-9.]+\] " "$DIR/logs/onscreen-multimon-$m.log" | grep -v "HUD \(View\|Display\|State\|Interp\|Security\|Audio\|RTT\|Remote size\|Desktop\|HW\|Monitors\)" | cut -c1-300
  tr '\n' ' ' < "$DIR/logs/onscreen-multimon-$m.cpu"; echo
done
kill $KEEP 2>/dev/null; rm -rf "$LOCK"; trap - EXIT
"$DIR/probe.sh" restore-1080 --seconds 3 --log 0 --no-stats --size 1920x1080 -- "/gfx:AVC444:on,AVC420:on" /multitransport:tcp-only -clipboard /audio-mode:none | tail -1
