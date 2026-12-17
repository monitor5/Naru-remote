#!/bin/bash
# Builds the static third-party libraries FreeRDP needs (OpenSSL, json-c) from source for
# the app's deployment target, into build/deps. Homebrew's copies target the build
# machine's OS only, so a distributable app must not link them.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARCH="${ARCH:-arm64}"
DEPLOYMENT_TARGET="${DEPLOYMENT_TARGET:-14.0}"
OPENSSL_TAG="${OPENSSL_TAG:-openssl-3.6.5}"
JSONC_TAG="${JSONC_TAG:-json-c-0.19-20260627}"
SRC="$ROOT/vendor"
PREFIX="$ROOT/build/deps"
JOBS="$(sysctl -n hw.ncpu)"
mkdir -p "$SRC" "$PREFIX"

# OpenSSL's Makefile cannot cope with spaces in paths: go through a space-free symlink.
LINK_DIR=""
NS="$ROOT"
case "$ROOT" in
  *" "*)
    LINK_DIR="$(mktemp -d /tmp/naru-deps.XXXXXX)"
    ln -s "$ROOT" "$LINK_DIR/root"
    NS="$LINK_DIR/root"
    trap 'rm -rf "$LINK_DIR"' EXIT
    ;;
esac

# --- OpenSSL -------------------------------------------------------------------------
if [ ! -f "$PREFIX/lib/libssl.a" ] || [ "$(cat "$PREFIX/.openssl-tag" 2>/dev/null)" != "$OPENSSL_TAG-$DEPLOYMENT_TARGET" ]; then
  [ -d "$SRC/openssl/.git" ] || git clone --depth 1 --branch "$OPENSSL_TAG" https://github.com/openssl/openssl.git "$SRC/openssl"
  B="$NS/build/openssl"
  rm -rf "$ROOT/build/openssl"; mkdir -p "$ROOT/build/openssl"
  # no-module: the legacy provider (MD4/RC4, needed by NTLM) is compiled into libcrypto
  # instead of being a loadable .dylib at a build-machine path.
  ( cd "$B" && "$NS/vendor/openssl/Configure" "darwin64-$ARCH-cc" no-shared no-module no-tests no-docs no-apps \
        --prefix="$NS/build/deps" --openssldir="/etc/ssl" "-mmacosx-version-min=$DEPLOYMENT_TARGET" >/dev/null \
    && make -j"$JOBS" build_libs >/dev/null && make install_dev >/dev/null )
  echo "$OPENSSL_TAG-$DEPLOYMENT_TARGET" > "$PREFIX/.openssl-tag"
fi

# --- json-c --------------------------------------------------------------------------
if [ ! -f "$PREFIX/lib/libjson-c.a" ] || [ "$(cat "$PREFIX/.jsonc-tag" 2>/dev/null)" != "$JSONC_TAG-$DEPLOYMENT_TARGET" ]; then
  [ -d "$SRC/json-c/.git" ] || git clone --depth 1 --branch "$JSONC_TAG" https://github.com/json-c/json-c.git "$SRC/json-c"
  cmake -GNinja -S "$SRC/json-c" -B "$ROOT/build/json-c" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES="$ARCH" -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON \
    -DBUILD_TESTING=OFF -DBUILD_APPS=OFF -DDISABLE_WERROR=ON -DCMAKE_POLICY_VERSION_MINIMUM=3.5 >/dev/null
  ninja -C "$ROOT/build/json-c" install >/dev/null
  echo "$JSONC_TAG-$DEPLOYMENT_TARGET" > "$PREFIX/.jsonc-tag"
fi

# --- libusb (only with WITH_LIBUSB=1, i.e. USB redirection) ---------------------------
# LGPL-2.1: built as a *shared* library into its own prefix (build/deps/libusb) and shipped
# as Contents/Frameworks/libusb-1.0.0.dylib; the engine never links it, it dlopen()s it
# when a session actually uses /usb (patches/0006). Release tarball, pinned by SHA-256
# (the digest GitHub publishes for the release asset).
LIBUSB_VERSION="${LIBUSB_VERSION:-1.0.30}"
LIBUSB_SHA256="${LIBUSB_SHA256:-fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf}"
LIBUSB_PREFIX="$PREFIX/libusb"
if [ "${WITH_LIBUSB:-0}" = 1 ] && { [ ! -f "$LIBUSB_PREFIX/lib/libusb-1.0.0.dylib" ] || [ "$(cat "$LIBUSB_PREFIX/.libusb-tag" 2>/dev/null)" != "$LIBUSB_VERSION-$DEPLOYMENT_TARGET-$ARCH" ]; }; then
  TARBALL="$SRC/libusb-$LIBUSB_VERSION.tar.bz2"
  if [ ! -f "$TARBALL" ] || [ "$(shasum -a 256 "$TARBALL" | cut -d' ' -f1)" != "$LIBUSB_SHA256" ]; then
    curl -fsSL -o "$TARBALL.part" "https://github.com/libusb/libusb/releases/download/v$LIBUSB_VERSION/libusb-$LIBUSB_VERSION.tar.bz2"
    if [ "$(shasum -a 256 "$TARBALL.part" | cut -d' ' -f1)" != "$LIBUSB_SHA256" ]; then
      echo "error: libusb-$LIBUSB_VERSION.tar.bz2 checksum mismatch" >&2; rm -f "$TARBALL.part"; exit 1
    fi
    mv "$TARBALL.part" "$TARBALL"
  fi
  rm -rf "$SRC/libusb-$LIBUSB_VERSION" "$ROOT/build/libusb" "$LIBUSB_PREFIX"
  tar -xjf "$TARBALL" -C "$SRC"
  mkdir -p "$ROOT/build/libusb"
  # autotools cannot cope with spaces either: configure through the space-free path.
  ( cd "$NS/build/libusb" && "$NS/vendor/libusb-$LIBUSB_VERSION/configure" --prefix="$NS/build/deps/libusb" \
        --enable-shared --disable-static --disable-examples-build --disable-tests-build \
        CC="cc -arch $ARCH" CFLAGS="-O2 -mmacosx-version-min=$DEPLOYMENT_TARGET" \
        LDFLAGS="-mmacosx-version-min=$DEPLOYMENT_TARGET" >/dev/null \
    && make -j"$JOBS" >/dev/null && make install >/dev/null )
  # No build-machine path in the image: it is loaded by full path from the bundle.
  install_name_tool -id @rpath/libusb-1.0.0.dylib "$LIBUSB_PREFIX/lib/libusb-1.0.0.dylib"
  rm -f "$LIBUSB_PREFIX"/lib/*.la
  echo "$LIBUSB_VERSION-$DEPLOYMENT_TARGET-$ARCH" > "$LIBUSB_PREFIX/.libusb-tag"
fi

# --- AV1 (only with WITH_AV1=1; codec-verification.md) ---------------------------------
# dav1d (BSD-2-Clause): the AV1 software decoder the engine links when build-freerdp.sh runs
# with WITH_GFX_AV1=ON (static, into build/deps). It builds with meson, which is NOT installed:
# its release tarball is unpacked next to the sources and run in place with python3.
# Tarballs live in build/deps-src, pinned by SHA-256: dav1d = the .sha256 VideoLAN publishes
# next to the tarball, meson = the digest GitHub publishes for the release asset.
DAV1D_VERSION="${DAV1D_VERSION:-1.5.5}"
DAV1D_SHA256="${DAV1D_SHA256:-ca96b1d0ba3f01f55de7231d775892b64994ba061aaeeaaa4f662a390b3abf9e}"
MESON_VERSION="${MESON_VERSION:-1.12.1}"
MESON_SHA256="${MESON_SHA256:-ab0a6ca09f8ef70c564c8241fb5a23957886a0b53fb58412b5e07eaf07dba743}"
# libaom (BSD-2-Clause + AOM patent licence): only for the local AV1 *test server*
# (build/codec-tests/av1-server.sh, WITH_AOM=1); never linked into the app. aom-releases
# publishes no .sha256 (only a .asc signature): the digest below is the one recorded at the
# first download (2026-12-17).
AOM_VERSION="${AOM_VERSION:-3.15.3}"
AOM_SHA256="${AOM_SHA256:-12c01dc731ed7b5a999e28120b45bf58a002ba3435a4ba2cfbc1e084a27c9c04}"
DEPSRC="$ROOT/build/deps-src"

# fetch <file> <url> <sha256>: downloads into build/deps-src/dl unless a verified copy exists.
fetch_verified() {
  local f="$DEPSRC/dl/$1"
  mkdir -p "$DEPSRC/dl"
  if [ ! -f "$f" ] || [ "$(shasum -a 256 "$f" | cut -d' ' -f1)" != "$3" ]; then
    curl -fsSL -o "$f.part" "$2"
    if [ "$(shasum -a 256 "$f.part" | cut -d' ' -f1)" != "$3" ]; then
      echo "error: $1 checksum mismatch" >&2; rm -f "$f.part"; exit 1
    fi
    mv "$f.part" "$f"
  fi
}

if [ "${WITH_AV1:-0}" = 1 ] && { [ ! -f "$PREFIX/lib/libdav1d.a" ] || [ "$(cat "$PREFIX/.dav1d-tag" 2>/dev/null)" != "$DAV1D_VERSION-$DEPLOYMENT_TARGET-$ARCH" ]; }; then
  fetch_verified "meson-$MESON_VERSION.tar.gz" \
    "https://github.com/mesonbuild/meson/releases/download/$MESON_VERSION/meson-$MESON_VERSION.tar.gz" "$MESON_SHA256"
  fetch_verified "dav1d-$DAV1D_VERSION.tar.xz" \
    "https://downloads.videolan.org/pub/videolan/dav1d/$DAV1D_VERSION/dav1d-$DAV1D_VERSION.tar.xz" "$DAV1D_SHA256"
  rm -rf "$DEPSRC/meson-$MESON_VERSION" "$DEPSRC/dav1d-$DAV1D_VERSION" "$ROOT/build/dav1d"
  tar -xzf "$DEPSRC/dl/meson-$MESON_VERSION.tar.gz" -C "$DEPSRC"
  tar -xJf "$DEPSRC/dl/dav1d-$DAV1D_VERSION.tar.xz" -C "$DEPSRC"
  # 8- and 16-bit pixel paths (FreeRDP asks dav1d for 8-bit RDP streams; 10-bit costs ~0.5 MB),
  # NEON assembly (no nasm on arm64), no tools / tests.
  python3 "$DEPSRC/meson-$MESON_VERSION/meson.py" setup "$ROOT/build/dav1d" "$DEPSRC/dav1d-$DAV1D_VERSION" \
    --prefix="$PREFIX" --libdir=lib --buildtype=release -Db_ndebug=true \
    -Ddefault_library=static -Denable_tools=false -Denable_tests=false -Denable_examples=false \
    -Dc_args="-arch $ARCH -mmacosx-version-min=$DEPLOYMENT_TARGET" \
    -Dc_link_args="-arch $ARCH -mmacosx-version-min=$DEPLOYMENT_TARGET" >/dev/null
  ninja -C "$ROOT/build/dav1d" install >/dev/null
  echo "$DAV1D_VERSION-$DEPLOYMENT_TARGET-$ARCH" > "$PREFIX/.dav1d-tag"
fi

AOM_PREFIX="$PREFIX/aom"
if [ "${WITH_AOM:-0}" = 1 ] && { [ ! -f "$AOM_PREFIX/lib/libaom.a" ] || [ "$(cat "$AOM_PREFIX/.aom-tag" 2>/dev/null)" != "$AOM_VERSION-$ARCH" ]; }; then
  fetch_verified "libaom-$AOM_VERSION.tar.gz" \
    "https://storage.googleapis.com/aom-releases/libaom-$AOM_VERSION.tar.gz" "$AOM_SHA256"
  rm -rf "$DEPSRC/libaom-$AOM_VERSION" "$ROOT/build/aom"
  tar -xzf "$DEPSRC/dl/libaom-$AOM_VERSION.tar.gz" -C "$DEPSRC"
  cmake -GNinja -S "$DEPSRC/libaom-$AOM_VERSION" -B "$ROOT/build/aom" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES="$ARCH" -DCMAKE_INSTALL_PREFIX="$AOM_PREFIX" -DBUILD_SHARED_LIBS=OFF \
    -DENABLE_DOCS=OFF -DENABLE_EXAMPLES=OFF -DENABLE_TESTS=OFF -DENABLE_TOOLS=OFF \
    -DCONFIG_AV1_DECODER=1 -DCONFIG_AV1_ENCODER=1 -DCMAKE_INSTALL_LIBDIR=lib >/dev/null
  ninja -C "$ROOT/build/aom" install >/dev/null
  echo "$AOM_VERSION-$ARCH" > "$AOM_PREFIX/.aom-tag"
fi

echo "deps ready in $PREFIX"
ls "$PREFIX/lib"/*.a
