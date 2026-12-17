#!/bin/bash
# Local codec end-to-end: starts a test shadow server, runs naru-probe against it, stops the server.
#   build/codec-tests/local.sh <label> <port 35100-35199> <server gfx option> <size> [probe opts…] -- [FreeRDP opts…]
# env: SERVER (shadow binary, default HEVC test server), PROBE (naru-probe), MOTION (1), FPS (60)
# Logs: build/codec-tests/logs/<label>.{srv,cli}.log
set -uo pipefail
R="$(cd "$(dirname "$0")/../.." && pwd)"
SERVER="${SERVER:-$R/build/research-codec/srv-build/server/shadow/cli/freerdp-shadow-cli}"
PROBE="${PROBE:-/private/tmp/claude-501/s/040464070820/scratchpad/codec/pkg/.build/debug/naru-probe}"
LABEL=$1 PORT=$2 SOPT=$3 SIZE=$4; shift 4
PRE=(); while [ $# -gt 0 ] && [ "$1" != "--" ]; do PRE+=("$1"); shift; done; [ $# -gt 0 ] && shift
mkdir -p "$R/build/codec-tests/logs" "$R/build/codec-tests/home"
L="$R/build/codec-tests/logs/$LABEL"
HOME="$R/build/codec-tests/home" SHADOW_PATTERN_SIZE=$SIZE SHADOW_PATTERN_MOTION=${MOTION:-1} SHADOW_PATTERN_FPS=${FPS:-60} \
  "$SERVER" /port:$PORT /bind-address:127.0.0.1 -auth /sec:tls $SOPT > "$L.srv.log" 2>&1 &
SPID=$!
sleep 1.5
"$PROBE" --trust --user x --password x --size $SIZE "${PRE[@]}" -- /v:127.0.0.1:$PORT /sec:tls "$@" > "$L.cli.log" 2>&1
RC=$?
kill $SPID 2>/dev/null; wait $SPID 2>/dev/null
grep -E "stats:|frames:|disconnect:|confirmed|failure" "$L.cli.log" | cut -c1-400 | tail -${TAILN:-8}
exit $RC
