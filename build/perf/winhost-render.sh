#!/bin/bash
# Renderer track on the real Windows host (build/winhost/README.md rules): one LOCK hold, no
# settings changes, input only to open our own self-closing console via Win+R.
#  1. naru-remote (headless) opens a scrolling console that closes itself after ~100 s, then quits;
#  2. RenderHarness (real session window, small, dimmed, bottom-right, never activated) reconnects to
#     the same session at a fixed 1920x1080 (no re-layout of the user's windows) over UDP and measures
#     presentation off / auto on the 120 Hz and 60 Hz panels, with exactness readback;
#  3. the same with the CPU post-decode path (FREERDP_H264_METAL=0).
set -uo pipefail
R="$(cd "$(dirname "$0")/../.." && pwd)"; W="$R/build/winhost"; OUT="$R/build/perf/render"
LOCK="$W/LOCK"; FIFO="$OUT/winhost.fifo"; mkdir -p "$OUT"
source "$W/winhost.env"
until mkdir "$LOCK" 2>/dev/null; do
  [ -n "$(find "$LOCK" -maxdepth 0 -mmin +5 2>/dev/null)" ] && { rm -rf "$LOCK"; continue; }
  sleep 1
done
echo "winhost-render.sh (renderer track) pid=$$ $(date +%H:%M:%S)" > "$LOCK/holder"
( while [ -d "$LOCK" ]; do touch "$LOCK"; sleep 30; done ) & KEEP=$!
trap 'kill $KEEP 2>/dev/null; rm -rf "$LOCK" "$FIFO"' EXIT
rm -f "$FIFO"
NARU_PASS="$WIN_PASS" "$R/.build-remote/debug/naru-remote" --user "$WIN_USER" --fifo "$FIFO" --log "$OUT/winhost-remote.log" \
  --size 1920x1080 -- "/v:$WIN_HOST:$WIN_PORT" "/gfx:AVC444:on,AVC420:on,progressive:on,RFX:on" /network:auto \
  /multitransport:udp -clipboard /audio-mode:none /kbd:unicode:on -auto-reconnect 2>>"$OUT/winhost-remote.err" &
RP=$!
for i in $(seq 60); do [ -p "$FIFO" ] && grep -q "ready:" "$OUT/winhost-remote.log" 2>/dev/null && break; sleep 0.5; done
printf '%s\n' "wait 3" "key win+r" "wait 1.5" 'type cmd /c "for /l %i in (1,1,1200000) do @echo NARU-FPS-TEST %i %i %i %i %i %i %i %i %i %i"' \
  "key enter" "wait 2" "fps 3" "quit" > "$FIFO"
wait $RP
H="$R/build/perf/harness/.build/release/RenderHarness"
common=(host="$WIN_HOST" port="$WIN_PORT" user="$WIN_USER" udp=1 remote=1920x1080 seconds=6 warmup=2)
NARU_PASS="$WIN_PASS" perl -e 'alarm shift; exec @ARGV' 90 "$H" "${common[@]}" exact=10 \
  batch=off@fast,auto@fast,off@slow,auto@slow label=win-gpu 2>&1 | grep -E "RESULT|FAIL" > "$OUT/winhost-gpu.txt"
FREERDP_H264_METAL=0 NARU_PASS="$WIN_PASS" perl -e 'alarm shift; exec @ARGV' 40 "$H" "${common[@]}" \
  batch=off@fast label=win-cpu 2>&1 | grep -E "RESULT|FAIL" > "$OUT/winhost-cpu.txt"
echo done
