#!/bin/bash
# Frame-acknowledgement policies against the REAL Windows host through a userspace delay relay
# (build/handoff/frame-ack.md §5). Rules of build/winhost/README.md: read-only (naru-probe sends
# no input), one LOCK hold, single monitor, -clipboard, password masked, no host settings.
#   build/frameack-tests/winhost-frameack.sh idle            # ~50 s: whatever moves (clock, cursor)
#   build/frameack-tests/winhost-frameack.sh scroll [since]  # ~60 s, while the orchestrator's
#        self-closing scrolling console runs (interpolation.md §7l); since = s since it started
# Each step is its own short connection: relay 127.0.0.1:35550 -> host, added RTT, policy via
# NARU_FRAMEACK. Output: build/frameack-tests/out/winhost-<mode>.txt (stats lines only).
set -uo pipefail
R="$(cd "$(dirname "$0")/../.." && pwd)"; W="$R/build/winhost"; D="$R/build/frameack-tests"
OUT="$D/out"; mkdir -p "$OUT"
MODE=${1:-idle}; since=${2:-5}
source "$W/winhost.env"
LOCK="$W/LOCK"; tries=0
until mkdir "$LOCK" 2>/dev/null; do
  tries=$((tries+1)); [ $tries -gt 300 ] && { echo "winhost busy: $(cat "$LOCK/holder" 2>/dev/null)"; exit 75; }
  sleep 1
done
echo "frameack $MODE pid=$$ $(date +%H:%M:%S)" > "$LOCK/holder"
RELAY=""
trap '[ -n "$RELAY" ] && kill $RELAY 2>/dev/null; rm -rf "$LOCK"' EXIT
TXT="$OUT/winhost-$MODE.txt"; : > "$TXT"

step() { # label rtt_added_ms policy seconds
  local label=$1 rtt=$2 pol=$3 secs=$4
  python3 "$D/relay_remote.py" 35550 "$WIN_HOST" "$WIN_PORT" $((rtt/2)) 0 "$OUT/winhost-$MODE-$label.relay.json" \
    > /dev/null 2>&1 & RELAY=$!
  sleep 0.4
  local log="$OUT/winhost-$MODE-$label.log"
  FA_PASS="$WIN_PASS" NARU_FRAMEACK=$pol WLOG_FILTER="com.naru.frameack:DEBUG" perl -e 'alarm shift; exec @ARGV' $((secs+25)) \
    "$D/bin/fa-probe" "$secs" "$WIN_USER" -- \
    /v:127.0.0.1:35550 /size:1920x1080 /multitransport:tcp-only -clipboard \
    /bpp:32 /gfx:AVC444:on,AVC420:on,progressive:on,RFX:on /network:auto 2>&1 \
    | sed "s/$WIN_PASS/****/g" > "$log"
  kill $RELAY 2>/dev/null; wait $RELAY 2>/dev/null; RELAY=""
  echo "== $label rtt+$rtt policy=$pol" >> "$TXT"
  grep -E "stats:|frameack.*(suspend|leaving|policy)|state:" "$log" | cut -c1-300 >> "$TXT"
}

if [ "$MODE" = idle ]; then
  step rtt0-off 0 off 10
  step rtt150-off 150 off 12
  step rtt150-ack 150 ack 12
  step rtt150-suspend 150 suspend 12
else
  # scroll phase of the console (~40 s from its start)
  step rtt150-off 150 off 10
  step rtt150-suspend 150 suspend 10
  step rtt150-auto 150 auto 10
  # flood phase
  step rtt300-off 300 off 10
  step rtt300-suspend 300 suspend 10
fi
grep -E "^==|stats:" "$TXT"
