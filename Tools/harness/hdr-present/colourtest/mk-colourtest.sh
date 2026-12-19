#!/bin/bash
# mk-colourtest.sh <engine> <out> [extra cflags]
#   <engine>: a FreeRDP.xcframework, or a cmake build dir (with <dir>-src or $SRC as its source)
set -e
D="$(cd "$(dirname "$0")" && pwd)"; ROOT="$D"; while [ "$ROOT" != / ] && [ ! -x "$ROOT/scripts/screen-locked.sh" ]; do ROOT="$(dirname "$ROOT")"; done
E=$1; OUT=$2; shift 2
FW="-framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreFoundation -framework Foundation
    -framework IOKit -framework Carbon -framework Metal -framework IOSurface -framework Security
    -framework SystemConfiguration -framework AudioToolbox -lm -lz"
if [ -d "$E/macos-arm64" ]; then
  INC=(-I"$E/macos-arm64/Headers"); LIBS=("$E/macos-arm64/libFreeRDPAll.a")
else
  SRC=${SRC:-$E-src}
  INC=(-I"$E/include" -I"$SRC/include" -I"$E/winpr/include" -I"$SRC/winpr/include")
  LIBS=("$E/libfreerdp/libfreerdp3.a" "$E/winpr/libwinpr/libwinpr3.a" "$ROOT/build/deps/lib/libssl.a"
        "$ROOT/build/deps/lib/libcrypto.a" "$ROOT/build/deps/lib/libjson-c.a")
fi
# FACADE=1: also the facade's naru_colour.c (test mode "facade")
EXTRA=(); [ "${FACADE:-0}" = 1 ] && EXTRA=(-DNARU_FACADE_TEST -I"$ROOT/Sources/NaruEngine" -I"$ROOT/Sources/NaruEngine/include" -I"$ROOT/Sources/NaruEngine/graphics" -I"$ROOT/Sources/NaruEngine/session" "$ROOT/Sources/NaruEngine/graphics/naru_colour.c")
clang -fobjc-arc -std=gnu11 -g -O2 -Wall -Wno-unused-result -Wno-deprecated-declarations -Wno-missing-braces "$@" \
  "${INC[@]}" "$D/colourtest.m" "${EXTRA[@]}" -o "$OUT" "${LIBS[@]}" $FW
