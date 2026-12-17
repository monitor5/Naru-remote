#!/bin/bash
# Interactive session against the real Windows host, driven through a FIFO.
#   remote.sh start [FreeRDP options…]   (takes the LOCK; runs until `remote.sh cmd quit`)
#   remote.sh cmd "<command>" ["<command>" …]
#   remote.sh log [n]
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"; DIR="$ROOT/build/winhost"
FIFO="$HERE/remote.fifo"; LOG="$HERE/logs/${LABEL:-remote}.log"; LOCK="$DIR/LOCK"
case "${1:-}" in
  start)
    shift; source "$DIR/winhost.env"; mkdir -p "$HERE/logs" "$DIR/share"
    until mkdir "$LOCK" 2>/dev/null; do
      [ -n "$(find "$LOCK" -maxdepth 0 -mmin +5 2>/dev/null)" ] && { rm -rf "$LOCK"; continue; }
      sleep 1
    done
    echo "audio remote.sh (audio agent) pid=$$ $(date +%H:%M:%S)" > "$LOCK/holder"
    ( while [ -d "$LOCK" ]; do touch "$LOCK"; sleep 30; done ) &
    KEEP=$!
    trap 'kill $KEEP 2>/dev/null; rm -rf "$LOCK" "$FIFO"' EXIT
    rm -f "$FIFO"
    NARU_PASS="$WIN_PASS" "${NARU_REMOTE:-$HERE/probe-dbg/pkg/.build/debug/naru-remote}" --user "$WIN_USER" --fifo "$FIFO" --log "$LOG" \
      --size "${SIZE:-1920x1080}" -- "/v:$WIN_HOST:$WIN_PORT" \
      "/gfx:AVC444:on,AVC420:on,HEVC:on,progressive:on,RFX:on" /network:auto "/multitransport:${MT:-udp}" \
      +dynamic-resolution -clipboard "/drive:NaruTest,$DIR/share" "$@" 2>>"$LOG.stderr"
    ;;
  cmd)
    shift; [ -p "$FIFO" ] || { echo "no session (fifo missing)"; exit 1; }
    printf '%s\n' "$@" > "$FIFO"
    ;;
  log) tail -n "${2:-15}" "$LOG" ;;
  *) echo "usage: remote.sh start|cmd|log"; exit 2 ;;
esac
