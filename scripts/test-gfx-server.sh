#!/bin/bash
# Headless GFX / H.264 / UDP test server for Naru: FreeRDP's shadow server (3.34.2 + the
# test-bench patch in patches/testbench/) with its "Sample" subsystem turned into a synthetic,
# machine-readable test pattern. No screen capture, no screen-recording permission, bound to
# 127.0.0.1 only. Built from vendor/FreeRDP-udp into build/freerdp-testbench on first use.
#
# Usage: scripts/test-gfx-server.sh [port] [options] [-- extra freerdp-shadow-cli options]
#   --size WxH        initial desktop size (default 1920x1080; Display Control resizes it)
#   --fps N           frames rendered per second, 1..240 (default 60)
#   --motion bar|small|full  bar: 16 px bar sweeping the full width (the shadow server encodes the
#                     bounding box, so ~half the screen per frame); small: bar inside 1024x256;
#                     full: the whole background animates (encoder stress)
#   --codec MODE      what the server may send:
#                       all (default: the client's best: AVC444 > AVC420 > ...),
#                       avc444, avc420, progressive, rfx, planar, legacy (no GFX, surface bits)
#   --bitrate KBIT    H.264 VBR bit rate (default 10000)      --qp N   H.264 constant QP instead
#   --udp             offer the UDP multitransport tunnel (RDPEUDP + Soft-Sync)
#   --nla             require NLA (NTLM) with user "bench" / password "bench" (SAM file)
#   --audio           440 Hz rdpsnd test tone
#   --log LEVEL       WLog level (default INFO; DEBUG shows the flow-control line every 5 s)
#   --logfile FILE    write the WLog output to FILE (flushed per line) instead of the console
#   --rebuild         rebuild the server first       --build-only   build, do not start
#   --vt-pipelined    VideoToolbox encoder in its default (pipelined) mode; the default here is
#                     its low-latency rate control, which keeps the encoder from capping the rate
# Environment: FREERDP_SHADOW_GFX_FRAMES_IN_FLIGHT (server-side GFX in-flight limit, default 8).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/vendor/FreeRDP-udp"
BUILD="$ROOT/build/freerdp-testbench"
BIN="$BUILD/server/shadow/cli/freerdp-shadow-cli"
HOMEDIR="$ROOT/build/testbench-home"

PORT=33930
if [[ "${1:-}" =~ ^[0-9]+$ ]]; then PORT="$1"; shift; fi
SIZE=1920x1080 FPS=60 MOTION=bar CODEC=all BITRATE=10000 QP="" UDP=0 NLA=0 AUDIO=0 LOG=INFO REBUILD=0 LOGFILE="" VTLL=1 BUILDONLY=0
EXTRA=()
while [ $# -gt 0 ]; do
  case "$1" in
    --size) SIZE="$2"; shift 2;;
    --fps) FPS="$2"; shift 2;;
    --motion) MOTION="$2"; shift 2;;
    --codec) CODEC="$2"; shift 2;;
    --bitrate) BITRATE="$2"; shift 2;;
    --qp) QP="$2"; shift 2;;
    --udp) UDP=1; shift;;
    --nla) NLA=1; shift;;
    --audio) AUDIO=1; shift;;
    --log) LOG="$2"; shift 2;;
    --logfile) LOGFILE="$2"; shift 2;;
    --rebuild) REBUILD=1; shift;;
    --build-only) BUILDONLY=1; shift;;
    --vt-pipelined) VTLL=0; shift;;
    --) shift; EXTRA+=("$@"); break;;
    *) echo "unknown option $1" >&2; exit 2;;
  esac
done

build() {
  # The test-bench source: a private copy of the pinned tag with the patch applied.
  if [ ! -d "$SRC" ]; then
    cp -R "$ROOT/vendor/FreeRDP" "$SRC"
    git -C "$SRC" checkout -q -- . 2>/dev/null || true
  fi
  if ! git -C "$SRC" apply --reverse --check "$ROOT/patches/testbench/0001-shadow-headless-pattern.patch" 2>/dev/null; then
    git -C "$SRC" apply "$ROOT/patches/testbench/0001-shadow-headless-pattern.patch"
  fi
  cmake -GNinja -S "$SRC" -B "$BUILD" \
    -DCMAKE_BUILD_TYPE=RelWithDebInfo -DCMAKE_OSX_ARCHITECTURES=arm64 -DBUILD_SHARED_LIBS=OFF \
    -DWITH_CLIENT=OFF -DWITH_CLIENT_SDL=OFF -DWITH_X11=OFF -DWITH_SERVER=ON -DWITH_SAMPLE=OFF -DWITH_PROXY=OFF \
    -DWITH_SHADOW=ON -DWITH_SHADOW_SUBSYSTEM=OFF \
    -DWITH_RDPEUDP=ON -DWITH_RDPEUDP_SERVER=ON -DWITH_APPLE_VIDEOTOOLBOX=ON \
    -DWITH_FFMPEG=OFF -DWITH_SWSCALE=OFF -DWITH_CAIRO=OFF -DWITH_MANPAGES=OFF -DWITH_WINPR_TOOLS=ON -DBUILD_TESTING=OFF \
    -DWITH_KRB5=OFF -DCHANNEL_URBDRC=OFF -DWITH_FUSE=OFF -DWITH_PCSC=OFF -DWITH_CCACHE=OFF -DWITH_GFX_AZURE=OFF \
    -DWITH_INTERNAL_MD4=ON -DWITH_INTERNAL_RC4=ON -DWITH_VERBOSE_WINPR_ASSERT=OFF \
    -DOPENSSL_ROOT_DIR="$ROOT/build/deps" -DOPENSSL_USE_STATIC_LIBS=ON -DCMAKE_PREFIX_PATH="$ROOT/build/deps" \
    -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local;/opt/local" >/dev/null
  ninja -C "$BUILD" server/shadow/cli/freerdp-shadow-cli winpr/tools/hash-cli/winpr-hash >/dev/null
}
if [ ! -x "$BIN" ] || [ $REBUILD = 1 ]; then
  [ -x "$ROOT/build/deps/lib/libssl.a" ] || [ -f "$ROOT/build/deps/lib/libssl.a" ] || "$ROOT/scripts/build-deps.sh"
  build
fi
[ $BUILDONLY = 1 ] && { echo "built $BIN"; exit 0; }

ARGS=(/port:"$PORT" /bind-address:127.0.0.1 /log-level:"$LOG" +may-interact)
case "$CODEC" in
  all) ;;
  avc444) ARGS+=(-gfx-avc420 -gfx-progressive -gfx-rfx -gfx-planar);;   # AVC444 still needs H.264
  avc420) ARGS+=(-gfx-avc444 -gfx-progressive -gfx-rfx -gfx-planar);;
  progressive) ARGS+=(-gfx-avc444 -gfx-avc420 -gfx-rfx -gfx-planar);;
  rfx) ARGS+=(-gfx-avc444 -gfx-avc420 -gfx-progressive -gfx-planar);;
  planar) ARGS+=(-gfx-avc444 -gfx-avc420 -gfx-progressive -gfx-rfx);;
  legacy) ARGS+=(-gfx);;
  *) echo "unknown codec $CODEC" >&2; exit 2;;
esac
if [ -n "$QP" ]; then ARGS+=(/codec:h264:rate-control:cqp,h264:qp:"$QP")
else ARGS+=(/codec:h264:rate-control:vbr,h264:bitrate:"$BITRATE"); fi
[ $UDP = 1 ] && ARGS+=(+multitransport)
mkdir -p "$HOMEDIR/.config"
if [ $NLA = 1 ]; then
  SAM="$HOMEDIR/SAM"
  "$BUILD/winpr/tools/hash-cli/winpr-hash" -u bench -p bench -f sam > "$SAM"
  ARGS+=(/sec:nla /sam-file:"$SAM")
else
  ARGS+=(-auth /sec:tls)
fi

if [ -n "$LOGFILE" ]; then
  mkdir -p "$(dirname "$LOGFILE")"
  export WLOG_APPENDER=FILE WLOG_FILEAPPENDER_OUTPUT_FILE_PATH="$(cd "$(dirname "$LOGFILE")" && pwd)" \
         WLOG_FILEAPPENDER_OUTPUT_FILE_NAME="$(basename "$LOGFILE")"
fi
cd "$HOMEDIR"
export FREERDP_VT_LOW_LATENCY="$VTLL"
export HOME="$HOMEDIR" XDG_CONFIG_HOME="$HOMEDIR/.config" WLOG_LEVEL="$LOG"
export SHADOW_PATTERN_SIZE="$SIZE" SHADOW_PATTERN_FPS="$FPS" SHADOW_PATTERN_MOTION="$MOTION" SHADOW_PATTERN_AUDIO="$AUDIO"
exec "$BIN" "${ARGS[@]}" ${EXTRA[@]+"${EXTRA[@]}"}
