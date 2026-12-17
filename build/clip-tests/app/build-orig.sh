#!/bin/bash
# Builds app/appclient-orig: the same client linked against the clipboard bridge as it was
# before the 2026-12-17 hardening (build/clip-tests/orig/), for before/after measurements.
set -euo pipefail
cd "$(dirname "$0")/../root"
H=build/clip-tests
FW="Frameworks/FreeRDP.xcframework/$(ls Frameworks/FreeRDP.xcframework | grep macos | head -1)"
OBJ="${SCRATCH:-.build-clip2}/out/Intermediates.noindex/Naru.build/Debug/NaruRDP-t.build/Objects-normal/arm64"
mkdir -p $H/obj-orig
for f in naru_clipboard.c naru_pasteboard.m; do
  clang -g -fobjc-arc -I$H/orig -ISources/NaruRDP/include -ISources/NaruRDP -I"$FW/Headers" -c $H/orig/$f -o $H/obj-orig/${f%.*}.o
done
objs=()
for o in "$OBJ"/*.o; do case "$o" in *naru_clipboard.o|*naru_pasteboard.o) ;; *) objs+=("$o");; esac; done
clang -g -fobjc-arc -Wno-deprecated-declarations -ISources/NaruRDP/include -I"$FW/Headers" $H/app/appclient.m "${objs[@]}" $H/obj-orig/*.o "$FW/libFreeRDPAll.a" \
  -lz -lcups -framework Accelerate -framework AppKit -framework AudioToolbox -framework AVFoundation -framework Carbon -framework CoreAudio -framework CoreFoundation -framework CoreGraphics -framework CoreMedia -framework CoreVideo -framework ImageIO -framework IOKit -framework PCSC -framework Security -framework SystemConfiguration -framework UniformTypeIdentifiers -framework VideoToolbox -framework QuartzCore -framework Metal -framework IOSurface \
  -o $H/app/appclient-orig
echo built-orig
