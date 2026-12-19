#!/bin/bash
# Liveness test server (build-server.sh binary): server.sh PORT [--hb N] [--static] [--udp] [--fps N] [--motion M]
# TLS, no auth, AVC420 only, 1280x720. Log: build/liveness/server-PORT.log, pid: server-PORT.pid
R="$(cd "$(dirname "$0")/../../.." && pwd)"
BIN="$R/build/liveness/srv-build/server/shadow/cli/freerdp-shadow-cli"
PORT=$1; shift; HB=0 ST=0 UDP=0 FPS=30 MOTION=small
while [ $# -gt 0 ]; do case "$1" in --hb) HB=$2; shift 2;; --static) ST=1; shift;; --udp) UDP=1; shift;; --fps) FPS=$2; shift 2;; --motion) MOTION=$2; shift 2;; *) echo "?$1"; exit 2;; esac; done
H="$R/build/liveness/home"; mkdir -p "$H/.config"
ARGS=(/port:$PORT /bind-address:127.0.0.1 /log-level:WARN +may-interact -gfx-avc444 -gfx-progressive -gfx-rfx -gfx-planar /codec:h264:rate-control:vbr,h264:bitrate:4000 -auth /sec:tls)
[ $UDP = 1 ] && ARGS+=(+multitransport)
HOME="$H" XDG_CONFIG_HOME="$H/.config" FREERDP_VT_LOW_LATENCY=1 SHADOW_PATTERN_SIZE=1280x720 SHADOW_PATTERN_FPS=$FPS \
SHADOW_PATTERN_MOTION=$MOTION SHADOW_PATTERN_STATIC=$ST SHADOW_HEARTBEAT_PERIOD=$HB SHADOW_PATTERN_STATS=0 \
  nohup "$BIN" "${ARGS[@]}" > "$R/build/liveness/server-$PORT.log" 2>&1 &
echo $! > "$R/build/liveness/server-$PORT.pid"; sleep 1.5; echo "server $PORT pid $(cat "$R/build/liveness/server-$PORT.pid")"
