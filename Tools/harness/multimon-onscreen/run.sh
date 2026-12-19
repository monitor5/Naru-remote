#!/bin/bash
# Multi-monitor phase 2b — the on-screen checks, in one batch (≤ 3.5 min). Needs the screen
# UNLOCKED, the built-in display and one external display connected. It never activates Naru's
# test process (no keyboard focus taken), windows are small and dimmed except the three short
# full-screen runs at the end (≤ 5 s each, both displays). Every window closes on exit; a
# watchdog kills each run after its budget. Results: build/multimon-tests/onscreen/logs/.
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
O="$ROOT/build/multimon-tests/onscreen"
LOGS="$O/logs"; mkdir -p "$LOGS"
locked=$("$ROOT/scripts/screen-locked.sh")
if [ "$locked" != "0" ]; then echo "The screen is locked (or the lock state is unknown): not running."; exit 2; fi
n=$(system_profiler SPDisplaysDataType 2>/dev/null | grep -c "Resolution:")
[ "$n" -ge 2 ] || { echo "Needs the built-in display plus one external display."; exit 2; }

echo "building the harness…"
swift build --package-path "$O/harness" --scratch-path "$O/.build" 2>&1 | grep -E "error:|Build complete" || exit 1
BIN="$O/.build/debug/MMTest"
SRV="$ROOT/build/multimon-tests/phase2b/mm-server.sh"
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; pkill -f "flap_relay.py 34043" 2>/dev/null; }
trap cleanup EXIT INT TERM
"$SRV" 34041 --log WARN > "$LOGS/server-34041.log" 2>&1 & PIDS+=($!)            # 30 fps, small motion: content checks
PFPS=120 PMOTION=full "$SRV" 34042 --log WARN > "$LOGS/server-34042.log" 2>&1 & PIDS+=($!)   # 120 fps full motion: per-view fps
/usr/bin/python3 "$ROOT/build/storm-test/flap_relay.py" 34043 34041 3 > "$LOGS/relay.log" 2>&1 & PIDS+=($!)
sleep 3

run() { local name=$1; shift; echo "== $name"; WATCHDOG=$1 "$BIN" "${@:2}" > "$LOGS/$name.log" 2>&1; grep -E "^\[ *[0-9.]+\] (PASS|FAIL|fps|RESULT)" "$LOGS/$name.log" | cut -c1-200; }
run windowed        60 windowed 34041          # pixel-exact views, pointer, resize, ⌃⌥⌘D, simulated unplug
run windowed-fps    40 windowed 34042          # per-view presented fps under 120 fps full motion (expect ~120 / ~60)
run windowed-swap   60 windowed 34041 swap     # external display as the remote primary
run flap            40 flap 34043              # reconnects: overlay on every window together
run h264            40 h264 34041              # display-mode reconnect across the H.264 envelope (wide, short window)
run fullscreen      20 fullscreen 34041 quick        # both displays full screen, notch off (≈ 5 s)
run fullscreen-notch 20 fullscreen 34041 notch quick # both displays full screen, notch on (≈ 5 s)
run all-displays    40 all 34041 quick              # "all displays": every display full screen, primary on the built-in (≈ 5 s)
echo "logs: $LOGS"
