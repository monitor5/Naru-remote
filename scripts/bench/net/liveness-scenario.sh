#!/bin/bash
# One bad-network scenario against a local test server through relay2.py (no sudo).
#   scripts/bench/net/liveness-scenario.sh NAME SECONDS SERVER_PORT RELAY_PORT [EVENT…] -- [probe opts] -- [FreeRDP opts]
# EVENT is "T:ACTION", T in seconds after the probe starts:
#   T:{json}        merged into the relay's control file (keys: see relay2.py — tcp_stall,
#                   tcp_stall_s2c, tcp_stall_c2s, tcp_kill (counter), tcp_refuse, udp_drop,
#                   udp_loss, tcp_delay_ms, udp_delay_ms, tcp_jitter_ms, tcp_loss, rate_kbps)
#   T:SIGSTOP / T:SIGCONT   freeze / thaw the server (needs SERVER_PID in the environment)
#   T:flap:ON:OFF:UNTIL     toggle tcp_stall ON s stalled / OFF s flowing until UNTIL s
# Network / sleep events for the client are probe options: --net-at T up|down|changed|wake.
# Output: build/liveness/out/NAME/{probe.out,events,relay.json}; then analyze.py prints the
# fault → reconnecting → connected → first-frame timings.
# The server must already run on SERVER_PORT (scripts/test-gfx-server.sh PORT …); this script
# starts and stops only its own relay. Ports 35400-35499 are the liveness range.
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
HERE="$ROOT/scripts/bench/net"
NAME=$1 SECS=$2 SP=$3 RPORT=$4; shift 4
EVENTS=(); while [ $# -gt 0 ] && [ "$1" != "--" ]; do EVENTS+=("$1"); shift; done; [ $# -gt 0 ] && shift
POPTS=(); while [ $# -gt 0 ] && [ "$1" != "--" ]; do POPTS+=("$1"); shift; done; [ $# -gt 0 ] && shift
RDP=("$@")
PROBE="${PROBE:-$ROOT/.build/debug/naru-probe}"
D="$ROOT/build/liveness/out/$NAME"; rm -rf "$D"; mkdir -p "$D"
CTL="$D/ctl.json"; echo '{}' > "$CTL"
python3 "$HERE/relay2.py" "$RPORT" "$SP" "$CTL" "$D/relay.json" > "$D/relay.out" 2>&1 &
RP=$!
sleep 0.4
if ! kill -0 "$RP" 2>/dev/null; then echo "relay failed to start (port $RPORT busy?):"; cat "$D/relay.out"; exit 3; fi
setcfg() { python3 - "$CTL" "$1" <<'EOF'
import json,os,sys
c=json.load(open(sys.argv[1])); n=json.loads(sys.argv[2])
if "tcp_kill" in n: n["tcp_kill"]=c.get("tcp_kill",0)+1
c.update(n)
open(sys.argv[1]+'.tmp','w').write(json.dumps(c)); os.replace(sys.argv[1]+'.tmp',sys.argv[1])
EOF
}
START=$(python3 -c 'import time;print(time.time())')
echo "start $START" > "$D/events"
for ev in ${EVENTS[@]+"${EVENTS[@]}"}; do
  t="${ev%%:*}" a="${ev#*:}"
  ( sleep "$t"
    case "$a" in
      SIGSTOP|SIGCONT) kill -"${a#SIG}" "${SERVER_PID:?SERVER_PID}" ;;
      flap:*) IFS=: read -r _ on off until <<<"$a"
              now="$t"
              while python3 -c "import sys;sys.exit(0 if $now < $until else 1)"; do
                setcfg '{"tcp_stall": true}'; echo "$now stall" >> "$D/events"; sleep "$on"
                now=$(python3 -c "print($now+$on)")
                setcfg '{"tcp_stall": false}'; echo "$now heal" >> "$D/events"; sleep "$off"
                now=$(python3 -c "print($now+$off)")
              done ;;
      *) setcfg "$a" ;;
    esac
    echo "$t $a" >> "$D/events" ) &
done
"$PROBE" --user "${USER_NAME:-test}" --password "${USER_PASS:-test}" --seconds "$SECS" --trust --liveness \
  ${POPTS[@]+"${POPTS[@]}"} -- "/v:127.0.0.1:$RPORT" ${RDP[@]+"${RDP[@]}"} > "$D/probe.out" 2>&1
echo "probe exit $?" >> "$D/probe.out"
pkill -P $$ sleep 2>/dev/null; jobs -p | grep -v "^$RP$" | xargs kill 2>/dev/null
kill "$RP" 2>/dev/null; wait "$RP" 2>/dev/null
[ -n "${SERVER_PID:-}" ] && kill -CONT "$SERVER_PID" 2>/dev/null
python3 "$HERE/analyze.py" "$D"
