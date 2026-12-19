#!/bin/bash
# Multi-monitor phase 2b — the on-screen checks, in one batch (≤ 3.5 min). Needs the screen
# UNLOCKED, the built-in display and one external display connected. It never activates Naru's
# test process (no keyboard focus taken), windows are small and dimmed except the three short
# full-screen runs at the end (≤ 5 s each, both displays). Every window closes on exit; a
# watchdog kills each run after its budget. Doc: docs/handoff/multimon.md.
#   run.sh             build only (MMTest); nothing is shown
#   run.sh --onscreen  build and run the checks; servers on ports 35260-35262
# Build output and logs: <repo>/.build-harness/multimon-onscreen/.
set -u
H="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$H/../../.." && pwd)"
OUT="$ROOT/.build-harness/multimon-onscreen"
LOGS="$OUT/logs"; mkdir -p "$LOGS"
if [[ " $* " != *" --onscreen "* ]]; then
  swift build --package-path "$H/harness" --scratch-path "$OUT" 2>&1 | grep -E "error:|Build complete" \
    && echo "PASS multimon-onscreen build-only" || { echo "FAIL multimon-onscreen build"; exit 1; }
  exit 0
fi
locked=$("$ROOT/scripts/screen-locked.sh")
if [ "$locked" != "0" ]; then echo "The screen is locked (or the lock state is unknown): not running."; exit 2; fi
n=$(system_profiler SPDisplaysDataType 2>/dev/null | grep -c "Resolution:")
[ "$n" -ge 2 ] || { echo "Needs the built-in display plus one external display."; exit 2; }

rm -f "$LOGS"/*.log
echo "building the harness…"
swift build --package-path "$H/harness" --scratch-path "$OUT" 2>&1 | grep -E "error:|Build complete" || exit 1
BIN="$OUT/debug/MMTest"
SRV="$H/mm-server.sh"
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; pkill -f "flap_relay.py 35262" 2>/dev/null; }
trap cleanup EXIT INT TERM
"$SRV" 35260 --log WARN > "$LOGS/server-35260.log" 2>&1 & PIDS+=($!)            # 30 fps, small motion: content checks
PFPS=120 PMOTION=full "$SRV" 35261 --log WARN > "$LOGS/server-35261.log" 2>&1 & PIDS+=($!)   # 120 fps full motion: per-view fps
/usr/bin/python3 "$ROOT/build/storm-test/flap_relay.py" 35262 35260 3 > "$LOGS/relay.log" 2>&1 & PIDS+=($!)
sleep 3

run() { local name=$1; shift; echo "== $name"; WATCHDOG=$1 "$BIN" "${@:2}" > "$LOGS/$name.log" 2>&1; grep -E "^\[ *[0-9.]+\] (PASS|FAIL|fps|RESULT)" "$LOGS/$name.log" | cut -c1-200; }
run windowed        60 windowed 35260          # pixel-exact views, pointer, resize, ⌃⌥⌘D, simulated unplug
run windowed-fps    40 windowed 35261          # per-view presented fps under 120 fps full motion (expect ~120 / ~60)
run windowed-swap   60 windowed 35260 swap     # external display as the remote primary
run flap            40 flap 35262              # reconnects: overlay on every window together
run h264            40 h264 35260              # display-mode reconnect across the H.264 envelope (wide, short window)
run fullscreen      20 fullscreen 35260 quick        # both displays full screen, notch off (≈ 5 s)
run fullscreen-notch 20 fullscreen 35260 notch quick # both displays full screen, notch on (≈ 5 s)
run all-displays    40 all 35260 quick              # "all displays": every display full screen, primary on the built-in (≈ 5 s)
echo "logs: $LOGS"
bad=$(cat "$LOGS"/*.log | grep -cE "^\[ *[0-9.]+\] FAIL")
[ "$bad" = 0 ] && echo "PASS multimon-onscreen" || { echo "FAIL multimon-onscreen $bad failure line(s)"; exit 1; }
