#!/bin/bash
# Local end-to-end audio run: AAC test server (server-build) <- relay.py <- naru-probe (staged
# debug engine). Nothing is played: NARUDBG_NULLSINK=1 decodes and drops (unless SINK=mac).
#   LABEL=x SECONDS_=20 FORMATS=windows|pcm INDEX=3 SWITCH=0 KILL_EVERY=0 CLIENT_OPTS="…" local-e2e.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"
LABEL="${LABEL:-local}"; SECS="${SECONDS_:-20}"; SPORT="${SPORT:-34021}"; RPORT="${RPORT:-34022}"
OUT="$HERE/logs/$LABEL"; mkdir -p "$OUT"; rm -f "$OUT"/*
PROBE="${PROBE:-$HERE/probe-dbg/pkg/.build/debug/naru-probe}"
HOMEDIR="$HERE/server-home"; mkdir -p "$HOMEDIR/.config"
( cd "$HOMEDIR" && exec env HOME="$HOMEDIR" XDG_CONFIG_HOME="$HOMEDIR/.config" WLOG_LEVEL=INFO \
  SHADOW_PATTERN_SIZE=640x360 SHADOW_PATTERN_FPS=10 SHADOW_PATTERN_AUDIO=1 \
  SHADOW_PATTERN_AUDIO_FORMATS="${FORMATS:-windows}" ${INDEX:+SHADOW_AUDIO_FORMAT_INDEX=$INDEX} \
  ${SWITCH:+SHADOW_AUDIO_SWITCH_EVERY=$SWITCH} \
  "$HERE/server-build/server/shadow/cli/freerdp-shadow-cli" /port:$SPORT /bind-address:127.0.0.1 \
    /log-level:INFO +may-interact -auth /sec:tls ) > "$OUT/server.log" 2>&1 &
SPID=$!
echo '{"tcp_kill": 0}' > "$OUT/relay.json"
python3 "$ROOT/scripts/bench/relay.py" $RPORT $SPORT "$OUT/relay.json" "$OUT/relay-stats.json" > "$OUT/relay.log" 2>&1 &
RLPID=$!
cleanup() { kill $SPID $RLPID 2>/dev/null; wait $SPID $RLPID 2>/dev/null; }
trap cleanup EXIT
sleep 1.5
if [ "${KILL_EVERY:-0}" -gt 0 ]; then
  ( n=0; while sleep "$KILL_EVERY"; do n=$((n+1)); echo "{\"tcp_kill\": $n}" > "$OUT/relay.json"; done ) &
  KPID=$!
fi
SINKENV=(NARUDBG_NULLSINK=1); [ "${SINK:-null}" = mac ] && SINKENV=()
env ${SINKENV[@]+"${SINKENV[@]}"} ${PROBE_ENV:-} "$PROBE" --user test --password test --trust --seconds "$SECS" --log 3 ${PROBE_OPTS:-} -- \
  /v:127.0.0.1:$RPORT /sec:tls -clipboard /gfx ${SOUND_OPTS-/sound:sys:mac /audio-mode:redirect} ${CLIENT_OPTS:-} \
  > "$OUT/client.log" 2>&1
RC=$?
[ -n "${KPID:-}" ] && kill $KPID 2>/dev/null
sleep 1
echo "client rc=$RC"
grep -h "Opening device\|same stream\|NARUDBG wave\|reconnect\|dsp.audiotoolbox\|dropped" "$OUT/client.log" | sed 's/^.*\] - //' | tail -${TAILN:-12} | cut -c1-230
grep -h "audio:\|rdpsnd" "$OUT/server.log" | sed 's/^.*\] - //' | tail -4 | cut -c1-200
grep -o '"tcp_s2c_bytes": [0-9]*' "$OUT/relay-stats.json"
