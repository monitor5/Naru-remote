#!/bin/bash
# sc.sh NAME SECS SERVERPORT RELAYPORT TRANSPORT(tcp-only|udp) [EVENT…] [-- probe opts]
R="$(cd "$(dirname "$0")/../../.." && pwd)"
N=$1 S=$2 SP=$3 RP=$4 TR=$5; shift 5
EV=(); while [ $# -gt 0 ] && [ "$1" != "--" ]; do EV+=("$1"); shift; done; [ $# -gt 0 ] && shift
exec "$R/scripts/bench/net/liveness-scenario.sh" "$N" "$S" "$SP" "$RP" ${EV[@]+"${EV[@]}"} -- "$@" -- \
  /sec:tls /gfx:AVC444:on,AVC420:on /network:auto /multitransport:$TR ${EXTRA_RDP:-}
