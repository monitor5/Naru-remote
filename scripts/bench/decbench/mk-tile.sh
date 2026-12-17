#!/bin/bash
# mk-tile.sh <FreeRDP.xcframework> <out> [extra cflags]  -- builds tilebench against a merged engine
R="$(cd "$(dirname "$0")/../../.." && pwd -P)"
XC=$1; OUT=$2; shift 2; H="$XC/macos-arm64/Headers"
clang -std=gnu11 -g -O2 -Wall -Wno-deprecated-declarations "$@" -I"$H" \
  "$R/scripts/bench/decbench/tilebench.c" -o "$OUT" "$XC/macos-arm64/libFreeRDPAll.a" \
  -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreFoundation \
  -framework Foundation -framework IOKit -framework Carbon -framework Metal -framework IOSurface \
  -framework Security -framework AudioToolbox -framework CoreAudio -framework SystemConfiguration -lm -lz -lc++
