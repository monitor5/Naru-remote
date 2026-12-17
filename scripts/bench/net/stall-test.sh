#!/bin/bash
# Half-dead path test: the relay stops forwarding (without closing) at T_STALL, optionally
# restores at T_RESTORE. Watches naru-probe's state lines. Ports 35200 (server) / 35201 (relay).
# Usage: stall-test.sh NAME TRANSPORT(udp|tcp-only) SECONDS T_STALL T_RESTORE(0=never) UDPDROP(0|1)
set -u
# (scripts/bench/net copy of build/research-engine/stall-test.sh; the general runner with more
#  scenarios is liveness-scenario.sh)
R="$(cd "$(dirname "$0")/../../.." && pwd)"
E=$R/scripts/bench/net
NAME=$1 TR=$2 SECS=$3 TS=$4 TRS=$5 UD=$6
D=$R/build/net-bench/stall/$NAME; mkdir -p "$D"
CTL=$D/ctl.json
echo '{"tcp_stall": false, "udp_drop": false}' > "$CTL"
python3 "$E/relay2.py" 35201 35200 "$CTL" "$D/relay.json" > "$D/relay.out" 2>&1 &
RP=$!
sleep 0.5
setcfg() { python3 - "$CTL" "$1" <<'EOF'
import json,os,sys
c=json.load(open(sys.argv[1])); c.update(json.loads(sys.argv[2]))
open(sys.argv[1]+'.tmp','w').write(json.dumps(c)); os.replace(sys.argv[1]+'.tmp',sys.argv[1])
EOF
}
(
  sleep "$TS"; date +%s.%N > "$D/stall_at"
  if [ "$UD" = 1 ]; then setcfg '{"tcp_stall": true, "udp_drop": true}'; else setcfg "{\"tcp_stall\": true, \"tcp_kill\": ${KILL:-0}}"; fi
  if [ "$TRS" != 0 ]; then sleep $(echo "$TRS - $TS" | bc); setcfg '{"tcp_stall": false, "udp_drop": false}'; fi
) &
CP=$!
START=$(date +%s.%N)
"$R/.build/debug/naru-probe" --user test --password test --seconds "$SECS" --trust -- \
  /v:127.0.0.1:35201 /sec:tls /gfx:AVC444:on,AVC420:on /network:auto /multitransport:$TR \
  > "$D/probe.out" 2>&1
echo "probe exit $?" >> "$D/probe.out"
kill $CP 2>/dev/null; kill $RP 2>/dev/null; wait $RP 2>/dev/null
echo "start $START" > "$D/times"
grep -E "state:|econnect|isconnect|summary" "$D/probe.out" | grep -v "stats:" | head -40; grep "stats:" "$D/probe.out" | awk "NR%5==0" | cut -c1-60,200-330 | head -30
