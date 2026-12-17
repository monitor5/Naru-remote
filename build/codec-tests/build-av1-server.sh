#!/bin/bash
# Local AV1-sending test server: shadow from build/research-codec/srv-src (3.34.2 + 0001 +
# testbench pattern patches) with WITH_GFX_AV1 + libaom (scripts/build-deps.sh WITH_AOM=1).
set -euo pipefail
R="$(cd "$(dirname "$0")/../.." && pwd)"
WITH_AOM=1 "$R/scripts/build-deps.sh" >/dev/null
B="$R/build/codec-tests/av1-srv-build"
PKG_CONFIG_PATH="$R/build/deps/aom/lib/pkgconfig" cmake -GNinja -S "$R/build/research-codec/srv-src" -B "$B" \
  -DCMAKE_BUILD_TYPE=RelWithDebInfo -DCMAKE_OSX_ARCHITECTURES=arm64 -DBUILD_SHARED_LIBS=OFF \
  -DWITH_CLIENT=OFF -DWITH_CLIENT_SDL=OFF -DWITH_X11=OFF -DWITH_SERVER=ON -DWITH_SAMPLE=OFF -DWITH_PROXY=OFF \
  -DWITH_SHADOW=ON -DWITH_SHADOW_SUBSYSTEM=OFF \
  -DWITH_RDPEUDP=ON -DWITH_RDPEUDP_SERVER=ON -DWITH_APPLE_VIDEOTOOLBOX=ON \
  -DWITH_FFMPEG=OFF -DWITH_SWSCALE=OFF -DWITH_CAIRO=OFF -DWITH_MANPAGES=OFF -DWITH_WINPR_TOOLS=ON -DBUILD_TESTING=OFF \
  -DWITH_KRB5=OFF -DCHANNEL_URBDRC=OFF -DWITH_FUSE=OFF -DWITH_PCSC=OFF -DWITH_CCACHE=OFF -DWITH_GFX_AZURE=ON \
  -DWITH_GFX_AV1=ON -DWITH_AOM=ON -DWITH_DAV1D=OFF \
  -DWITH_INTERNAL_MD4=ON -DWITH_INTERNAL_RC4=ON -DWITH_VERBOSE_WINPR_ASSERT=OFF \
  -DOPENSSL_ROOT_DIR="$R/build/deps" -DOPENSSL_USE_STATIC_LIBS=ON -DCMAKE_PREFIX_PATH="$R/build/deps;$R/build/deps/aom" -DCMAKE_C_FLAGS="-I$R/build/deps/aom/include" \
  -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local;/opt/local"
ninja -C "$B" freerdp-shadow-cli
ls -l "$B/server/shadow/cli/freerdp-shadow-cli"
