#!/bin/bash
# Builds FreeRDP as static libraries for macOS and packages everything the app
# links against into Frameworks/FreeRDP.xcframework (one merged static archive
# plus headers). Re-run after changing FREERDP_TAG or the cmake options below.
#
# Requirements: Xcode, cmake, ninja (brew install cmake ninja). OpenSSL and json-c are
# built from source by scripts/build-deps.sh.
set -euo pipefail

#
# Environment overrides (to stage a build without touching the live framework):
#   FREERDP_OUT        output xcframework (default Frameworks/FreeRDP.xcframework)
#   FREERDP_BUILD_DIR  cmake build dir (default build/freerdp); the patched source copy,
#                      install prefix and staging dir are <dir>-src, <dir>-install, <dir>-stage
#   e.g. FREERDP_OUT=build/xcframework-next/FreeRDP.xcframework FREERDP_BUILD_DIR=build/freerdp-next
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
FREERDP_TAG="${FREERDP_TAG:-3.34.2}"
SRC="$ROOT/vendor/FreeRDP"
BUILD="${FREERDP_BUILD_DIR:-$ROOT/build/freerdp}"
case "$BUILD" in /*) ;; *) BUILD="$ROOT/$BUILD";; esac
PATCHED="$BUILD-src"
PREFIX="$BUILD-install"
OUT="${FREERDP_OUT:-$ROOT/Frameworks/FreeRDP.xcframework}"
case "$OUT" in /*) ;; *) OUT="$ROOT/$OUT";; esac
ARCH="${ARCH:-arm64}"
DEPLOYMENT_TARGET="${DEPLOYMENT_TARGET:-14.0}"
DEPS="$ROOT/build/deps"
# USB device redirection (MS-RDPEUSB, channel urbdrc). libusb (LGPL) is NOT linked: it is built
# as build/deps/libusb/lib/libusb-1.0.0.dylib, which make-app.sh puts into
# Contents/Frameworks, and urbdrc dlopen()s it (patches/0006). Export WITH_URBDRC=OFF to leave
# the channel out (then nothing below changes and libusb is not built).
WITH_URBDRC="${WITH_URBDRC:-ON}"
WITH_LIBUSB=0; [ "$WITH_URBDRC" = ON ] && WITH_LIBUSB=1
# AV1 in the graphics pipeline (FreeRDP's RDPGFX extension; only FreeRDP-based servers send it,
# Windows does not). Decoder: dav1d, static from build-deps.sh (WITH_AV1=1), plus VideoToolbox
# first on Macs with AV1 hardware (M3 and later). Export WITH_GFX_AV1=ON to build it in
# (default OFF until the orchestrator merges it; see build/handoff/codec-verification.md).
WITH_GFX_AV1="${WITH_GFX_AV1:-OFF}"
WITH_AV1_DEPS=0; [ "$WITH_GFX_AV1" = ON ] && WITH_AV1_DEPS=1
ARCH="$ARCH" DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" WITH_LIBUSB="$WITH_LIBUSB" WITH_AV1="$WITH_AV1_DEPS" "$ROOT/scripts/build-deps.sh" >/dev/null
OPENSSL_DIR="${OPENSSL_DIR:-$DEPS}"
JSONC_DIR="${JSONC_DIR:-$DEPS}"
# UDP transport (MS-RDPEUDP/RDPEUDP2 + multitransport). Upstream still labels it
# experimental; export WITH_RDPEUDP=OFF to build without it.
WITH_RDPEUDP="${WITH_RDPEUDP:-ON}"
# HEVC (H.265) in the graphics pipeline — the undocumented RDPGFX 11.x extension that
# Windows 11 24H2+ / AVD use. Upstream: experimental.
WITH_GFX_AZURE="${WITH_GFX_AZURE:-ON}"

if [ ! -d "$SRC/.git" ]; then
  mkdir -p "$ROOT/vendor"
  git clone --depth 1 --branch "$FREERDP_TAG" https://github.com/FreeRDP/FreeRDP.git "$SRC"
fi

# Local patches (patches/NNNN-*.patch, see patches/README.md) go onto a fresh copy of the pinned
# tag; vendor/FreeRDP itself is never modified. `git archive` takes the committed tree, so
# stray edits in vendor/FreeRDP's working tree cannot leak into the engine. Patches marked
# "Naru-Scope: test-server" (server-only) are skipped. A patch that does not apply is fatal.
# Assembled in a temp dir, then synced by checksum so unchanged files keep their mtimes
# (no full rebuild every run).
FRESH="$BUILD-src.new"
rm -rf "$FRESH"; mkdir -p "$FRESH"
git -C "$SRC" archive --format=tar "$FREERDP_TAG" | tar -x -C "$FRESH"
git -C "$FRESH" init -q  # so `git apply` resolves paths relative to the copy
for p in "$ROOT"/patches/[0-9][0-9][0-9][0-9]-*.patch; do
  [ -e "$p" ] || continue
  if grep -q '^Naru-Scope: test-server' "$p"; then
    echo "skipping server-only patch: $(basename "$p")"
    continue
  fi
  echo "applying patch: $(basename "$p")"
  if ! git -C "$FRESH" apply --check "$p" || ! git -C "$FRESH" apply "$p"; then
    echo "error: patch $(basename "$p") does not apply to FreeRDP $FREERDP_TAG" >&2
    exit 1
  fi
done
mkdir -p "$PATCHED"
rsync -rlc --delete --exclude=/.git "$FRESH/" "$PATCHED/"
rm -rf "$FRESH"

# A build dir configured from another source dir (e.g. vendor/FreeRDP before this script
# patched a copy) cannot be reused: drop its cache.
if [ -f "$BUILD/CMakeCache.txt" ] && ! grep -qxF "CMAKE_HOME_DIRECTORY:INTERNAL=$PATCHED" "$BUILD/CMakeCache.txt"; then
  rm -rf "$BUILD/CMakeCache.txt" "$BUILD/CMakeFiles"
fi

# dav1d is found through pkg-config: ours (build/deps) first (only when AV1 is on, so the
# default build's lookups are unchanged).
[ "$WITH_GFX_AV1" = ON ] && export PKG_CONFIG_PATH="$DEPS/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
cmake -GNinja -S "$PATCHED" -B "$BUILD" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" \
  -DBUILD_SHARED_LIBS=OFF -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF \
  -DWITH_CLIENT=OFF -DWITH_CLIENT_SDL=OFF -DWITH_X11=OFF \
  -DWITH_SERVER=OFF -DWITH_SAMPLE=OFF \
  -DWITH_MANPAGES=OFF -DWITH_WINPR_TOOLS=OFF -DWITH_CCACHE=OFF -DBUILD_TESTING=OFF \
  -DWITH_FFMPEG=OFF -DWITH_SWSCALE=OFF -DWITH_CAIRO=OFF \
  -DWITH_APPLE_VIDEOTOOLBOX=ON -DWITH_MACAUDIO=ON \
  -DWITH_FUSE=OFF -DWITH_CLIPRDR_FILE_APPLE=ON \
  -DCHANNEL_URBDRC="$WITH_URBDRC" -DCHANNEL_URBDRC_CLIENT="$WITH_URBDRC" \
  -DURBDRC_LIBUSB_DLOPEN=ON \
  -DLIBUSB_1_INCLUDE_DIRS="$DEPS/libusb/include/libusb-1.0" \
  -DLIBUSB_1_LIBRARIES="$DEPS/libusb/lib/libusb-1.0.0.dylib" \
  -DWITH_KRB5=OFF \
  -DCHANNEL_RDPECAM=ON -DCHANNEL_RDPECAM_CLIENT=ON \
  -DWITH_RDPEUDP="$WITH_RDPEUDP" -DWITH_RDPEUDP_SERVER=OFF \
  -DWITH_GFX_AZURE="$WITH_GFX_AZURE" \
  -DWITH_GFX_AV1="$WITH_GFX_AV1" -DWITH_DAV1D="$WITH_GFX_AV1" -DWITH_AOM=OFF \
  -DWITH_INTERNAL_MD4=ON -DWITH_INTERNAL_RC4=ON \
  -DWITH_VERBOSE_WINPR_ASSERT=OFF \
  -DOPENSSL_ROOT_DIR="$OPENSSL_DIR" -DOPENSSL_USE_STATIC_LIBS=ON \
  -DCMAKE_PREFIX_PATH="$JSONC_DIR" \
  -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local;/opt/local"

ninja -C "$BUILD"
rm -rf "$PREFIX"
ninja -C "$BUILD" install >/dev/null

# Merge FreeRDP + its static dependencies into a single archive.
STAGE="$BUILD-stage"
rm -rf "$STAGE" "$OUT"
mkdir -p "$STAGE/Headers" "$(dirname "$OUT")"
libtool -static -no_warning_for_no_symbols -o "$STAGE/libFreeRDPAll.a" \
  "$PREFIX/lib/libfreerdp-client3.a" \
  "$PREFIX/lib/libfreerdp3.a" \
  "$PREFIX/lib/libwinpr3.a" \
  "$PREFIX"/lib/freerdp3/*.a \
  "$OPENSSL_DIR/lib/libssl.a" \
  "$OPENSSL_DIR/lib/libcrypto.a" \
  "$JSONC_DIR/lib/libjson-c.a" \
  $( [ "$WITH_GFX_AV1" = ON ] && echo "$DEPS/lib/libdav1d.a" ) 2>&1 | grep -v "has no symbols" || true

# Headers: <freerdp/...> and <winpr/...> side by side.
cp -R "$PREFIX/include/freerdp3/freerdp" "$STAGE/Headers/freerdp"
cp -R "$PREFIX/include/winpr3/winpr" "$STAGE/Headers/winpr"

xcodebuild -create-xcframework \
  -library "$STAGE/libFreeRDPAll.a" -headers "$STAGE/Headers" \
  -output "$OUT" >/dev/null

echo "Built $OUT"
du -sh "$OUT"
