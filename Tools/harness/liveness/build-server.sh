#!/bin/bash
# Liveness test server: the test-bench shadow server (vendor/FreeRDP-udp = 3.34.2 + testbench
# patch) + build/liveness/srv-liveness.patch: SHADOW_HEARTBEAT_PERIOD=N (Heartbeat PDUs like
# Windows 11: period 1 s, count1 8, count2 12) and SHADOW_PATTERN_STATIC=1 (desktop never changes
# after its first paint). Test-only; the shared build/freerdp-testbench is not touched.
set -euo pipefail
R="$(cd "$(dirname "$0")/../../.." && pwd)"
S="$R/build/liveness/srv-src"; B="$R/build/liveness/srv-build"
if [ ! -d "$S" ]; then cp -R "$R/vendor/FreeRDP-udp" "$S"; (cd "$S" && patch -p1 < "$R/Tools/harness/liveness/srv-liveness.patch"); fi
cmake -GNinja -S "$S" -B "$B" \
  -DCMAKE_BUILD_TYPE=RelWithDebInfo -DCMAKE_OSX_ARCHITECTURES=arm64 -DBUILD_SHARED_LIBS=OFF \
  -DWITH_CLIENT=OFF -DWITH_CLIENT_SDL=OFF -DWITH_X11=OFF -DWITH_SERVER=ON -DWITH_SAMPLE=OFF -DWITH_PROXY=OFF \
  -DWITH_SHADOW=ON -DWITH_SHADOW_SUBSYSTEM=OFF \
  -DWITH_RDPEUDP=ON -DWITH_RDPEUDP_SERVER=ON -DWITH_APPLE_VIDEOTOOLBOX=ON \
  -DWITH_FFMPEG=OFF -DWITH_SWSCALE=OFF -DWITH_CAIRO=OFF -DWITH_MANPAGES=OFF -DWITH_WINPR_TOOLS=ON -DBUILD_TESTING=OFF \
  -DWITH_KRB5=OFF -DCHANNEL_URBDRC=OFF -DWITH_FUSE=OFF -DWITH_PCSC=OFF -DWITH_CCACHE=OFF -DWITH_GFX_AZURE=OFF \
  -DWITH_INTERNAL_MD4=ON -DWITH_INTERNAL_RC4=ON -DWITH_VERBOSE_WINPR_ASSERT=OFF \
  -DOPENSSL_ROOT_DIR="$R/build/deps" -DOPENSSL_USE_STATIC_LIBS=ON -DCMAKE_PREFIX_PATH="$R/build/deps" \
  -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local;/opt/local" >/dev/null
ninja -C "$B" server/shadow/cli/freerdp-shadow-cli winpr/tools/hash-cli/winpr-hash >/dev/null
ls -l "$B/server/shadow/cli/freerdp-shadow-cli"
