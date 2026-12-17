#!/bin/bash
# Builds the AAC-capable shadow test server into build/audio-tests/server-build:
# tag 3.34.2 + patches/testbench/0001 + the AAC dsp patch + extra/testbench-aac-server.patch.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"
AAC="${AAC_PATCH:-$HERE/extra/aac.patch}"
SRC="$HERE/server-src"; BUILD="$HERE/server-build"
if [ "${1:-}" = --fresh ] || [ ! -d "$SRC/.git" ]; then
  rm -rf "$SRC"; mkdir -p "$SRC"
  git -C "$ROOT/vendor/FreeRDP" archive 3.34.2 | tar -x -C "$SRC"
  git -C "$SRC" init -q
  git -C "$SRC" apply "$ROOT/patches/testbench/0001-shadow-headless-pattern.patch"
  git -C "$SRC" apply "$AAC"
  git -C "$SRC" apply "$HERE/extra/testbench-aac-server.patch"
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
ninja -C "$BUILD" server/shadow/cli/freerdp-shadow-cli
grep WITH_AUDIOTOOLBOX_DSP "$BUILD/CMakeCache.txt"
