#!/bin/bash
# Builds Naru in release mode and assembles dist/Naru.app (ad-hoc signed).
# Usage: scripts/make-app.sh [--debug]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
CONFIG=release
[ "${1:-}" = "--debug" ] && CONFIG=debug
VERSION="${VERSION:-1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date +%Y%m%d%H%M)}"

if [ ! -d Frameworks/FreeRDP.xcframework ]; then
  echo "FreeRDP.xcframework missing — running scripts/build-freerdp.sh first"
  scripts/build-freerdp.sh
fi

swift build -c "$CONFIG" --product Naru 2>&1 | grep -v "was built for newer" | grep -E "error|warning: unre|Compiling|Build complete" | tail -5
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Naru"
[ -x "$BIN" ] || { echo "build failed: $BIN not found"; exit 1; }

APP="$ROOT/dist/Naru.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Naru"
[ "$CONFIG" = release ] && strip -x "$APP/Contents/MacOS/Naru"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD_NUMBER/" Resources/Info.plist > "$APP/Contents/Info.plist"
cp Resources/Naru.icns "$APP/Contents/Resources/Naru.icns"
for l in Resources/*.lproj; do [ -d "$l" ] && cp -R "$l" "$APP/Contents/Resources/"; done
[ -f THIRD_PARTY_NOTICES.md ] && cp THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"
# Full licence texts of everything linked or shipped (THIRD_PARTY_NOTICES.md refers to them).
if [ -d LICENSES ]; then mkdir -p "$APP/Contents/Resources/Licenses" && cp LICENSES/*.txt "$APP/Contents/Resources/Licenses/"; fi
# SwiftPM resource bundles (if any target declares resources).
for b in "$(dirname "$BIN")"/*.bundle; do [ -e "$b" ] && cp -R "$b" "$APP/Contents/Resources/"; done
printf 'APPL????' > "$APP/Contents/PkgInfo"

# USB redirection: libusb (LGPL-2.1) ships as a separate, replaceable dylib that the engine
# dlopen()s from Contents/Frameworks (patches/0006). Only when the linked engine has urbdrc
# (scripts/build-freerdp.sh WITH_URBDRC=ON); without the file USB redirection is just off.
LIBUSB_DYLIB="$ROOT/build/deps/libusb/lib/libusb-1.0.0.dylib"
# (count instead of `grep -q`: with pipefail, grep -q closing the pipe early makes nm fail.)
if [ "$(nm -U Frameworks/FreeRDP.xcframework/macos-*/libFreeRDPAll.a 2>/dev/null | grep -c " T _urbdrc_DVCPluginEntry$")" -gt 0 ]; then
  if [ -f "$LIBUSB_DYLIB" ]; then
    mkdir -p "$APP/Contents/Frameworks"
    cp "$LIBUSB_DYLIB" "$APP/Contents/Frameworks/libusb-1.0.0.dylib"
    codesign --force --sign - "$APP/Contents/Frameworks/libusb-1.0.0.dylib" 2>&1 | tail -1
    # LGPL-2.1 text next to the notices.
    for c in "$ROOT"/vendor/libusb-*/COPYING; do [ -f "$c" ] && cp "$c" "$APP/Contents/Resources/libusb-COPYING.txt"; done
  else
    echo "warning: engine has USB redirection but $LIBUSB_DYLIB is missing (WITH_LIBUSB=1 scripts/build-deps.sh)"
  fi
fi

codesign --force --sign - --entitlements Resources/Naru.entitlements "$APP" 2>&1 | tail -1
echo "Built $APP"
du -sh "$APP" | cut -f1
