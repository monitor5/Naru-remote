#!/bin/bash
# Multi-monitor test server: the private shadow test bench (patches/testbench/0001+0002+0003) in
# build/freerdp-testbench-mm, bound to 127.0.0.1.
#   mm-server.sh PORT [--single] [--max-monitors N] [--area-factor A] [--codec progressive|all] [--log LEVEL]
#   PFPS / PMOTION env: pattern fps (default 30) / motion (small|full)
#   --single: stock behaviour (follows only the primary) = the fallback case
set -euo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "$0")")/../../.." && pwd)"
BIN="$ROOT/build/freerdp-testbench-mm/server/shadow/cli/freerdp-shadow-cli"
PORT="$1"; shift
MULTI=1 MAXMON="" AREA="" CODEC=progressive LOG=INFO SIZE=1920x1080
while [ $# -gt 0 ]; do case "$1" in
  --single) MULTI=0; shift;; --max-monitors) MAXMON="$2"; shift 2;; --area-factor) AREA="$2"; shift 2;;
  --codec) CODEC="$2"; shift 2;; --log) LOG="$2"; shift 2;; --size) SIZE="$2"; shift 2;;
  *) echo "unknown $1"; exit 2;; esac; done
ARGS=(/port:"$PORT" /bind-address:127.0.0.1 /log-level:"$LOG" +may-interact -auth /sec:tls)
case "$CODEC" in
  progressive) ARGS+=(-gfx-avc444 -gfx-avc420 -gfx-rfx -gfx-planar);;
  all) ;;
esac
HOMEDIR="$ROOT/.build-harness/multimon-onscreen/home"; mkdir -p "$HOMEDIR/.config"; cd "$HOMEDIR"
export HOME="$HOMEDIR" XDG_CONFIG_HOME="$HOMEDIR/.config" WLOG_LEVEL="$LOG"
export SHADOW_PATTERN_SIZE="$SIZE" SHADOW_PATTERN_FPS=${PFPS:-30} SHADOW_PATTERN_MOTION=${PMOTION:-small} SHADOW_PATTERN_STATS=0
[ $MULTI = 1 ] && export SHADOW_PATTERN_MULTIMON=1
[ -n "$MAXMON" ] && export SHADOW_DISP_MAX_MONITORS="$MAXMON"
[ -n "$AREA" ] && export SHADOW_DISP_AREA_FACTOR="$AREA"
exec "$BIN" "${ARGS[@]}"
