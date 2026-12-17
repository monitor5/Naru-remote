#!/bin/bash
# mk.sh <builddir> <out> [extra cflags]
R="/Users/gim-uhyeon/Documents/projectfolder/2025-2026/Naru-remote"
B=$1; OUT=$2; shift 2; SRC="$B-src"
clang -std=gnu11 -g -O2 -Wall -Wno-unused-result -Wno-deprecated-declarations "$@" \
  -I"$B/include" -I"$SRC/include" -I"$B/winpr/include" -I"$SRC/winpr/include" \
  /private/tmp/claude-501/s/040464070820/scratchpad/perf/decbench/decbench.c -o "$OUT" \
  "${LIBF:-$B/libfreerdp/libfreerdp3.a}" "$B/winpr/libwinpr/libwinpr3.a" \
  "$R/build/deps/lib/libssl.a" "$R/build/deps/lib/libcrypto.a" "$R/build/deps/lib/libjson-c.a" \
  -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreFoundation \
  -framework Foundation -framework IOKit -framework Carbon -framework Metal -framework IOSurface -lm -lz
