#!/bin/bash
# Builds the codec test tools against a staged engine: build-tests.sh [xcframework] [extra cflags]
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"
XC="${1:-$ROOT/build/xcframework-audio/FreeRDP.xcframework}/macos-arm64"; shift || true
FW=(-lz -lcups -framework Accelerate -framework AppKit -framework AudioToolbox -framework AVFoundation
    -framework Carbon -framework CoreAudio -framework CoreFoundation -framework CoreGraphics
    -framework CoreMedia -framework CoreVideo -framework ImageIO -framework IOKit -framework PCSC
    -framework Security -framework SystemConfiguration -framework UniformTypeIdentifiers
    -framework VideoToolbox -framework Metal -framework IOSurface)
mkdir -p "$HERE/bin"
clang -O1 -g -arch arm64 -mmacosx-version-min=14.0 "$@" -I"$XC/Headers" "$HERE/codec_test.c" \
  "$XC/libFreeRDPAll.a" "${FW[@]}" -o "$HERE/bin/codec_test${SUFFIX:-}" 2>&1 | grep -v "built for newer" || true
