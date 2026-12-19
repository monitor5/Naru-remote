#!/bin/bash
# builds build/frameack-tests/bin/fa-probe from the facade snapshot build/frameack-tests/naru-src
# (+ the current naru_frameack.c) and Frameworks/FreeRDP.xcframework
set -euo pipefail
D="$(cd "$(dirname "$0")" && pwd)"; R="$(cd "$D/../.." && pwd)"
XC="${FA_XC:-$R/Frameworks/FreeRDP.xcframework}/macos-arm64"
S="$D/probe-src"; O="$D/probe-obj"; rm -rf "$S" "$O"; mkdir -p "$S" "$O"
cp -R "$D/naru-src/." "$S/"; cp "$R/Sources/NaruRDP/session/naru_frameack.c" "$S/"
CF=(-O2 -g -arch arm64 -mmacosx-version-min=14.0 -Wno-deprecated-declarations -I"$S/include" -I"$S" -I"$XC/Headers")
for f in "$S"/*.c "$S"/*.m "$D/fa-probe.c"; do
  [ -e "$f" ] || continue; ex=(-fno-common); [[ "$f" == *.m ]] && ex=(-fobjc-arc)
  clang "${CF[@]}" "${ex[@]}" -c "$f" -o "$O/$(basename "$f").o"
done
clang -arch arm64 -mmacosx-version-min=14.0 -o "$D/bin/fa-probe" "$O"/*.o "$XC/libFreeRDPAll.a" \
  -lz -lcups -framework Accelerate -framework AppKit -framework AudioToolbox -framework AVFoundation \
  -framework Carbon -framework CoreAudio -framework CoreFoundation -framework CoreGraphics \
  -framework CoreMedia -framework CoreVideo -framework ImageIO -framework IOKit -framework PCSC \
  -framework Security -framework SystemConfiguration -framework UniformTypeIdentifiers \
  -framework VideoToolbox -framework Metal -framework IOSurface 2>&1 | grep -v "was built for newer" || true
echo built "$D/bin/fa-probe"
