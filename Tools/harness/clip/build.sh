#!/bin/bash
# Builds the loopback harness (harness/harness) and the app-path test client (app/appclient)
# from the NaruRDP sources (one consistent snapshot, compiled here).
# appclient links app/gen/naru_session_hook.c (app/session-hook.sh: the proposed link-down hook,
# reconnect-storm guard off) instead of naru_session.o.
# SAN=address|thread: compiles the NaruRDP C/ObjC sources itself with that sanitizer
# (ASAN=1 is the old spelling of SAN=address). Outputs get a -asan / -tsan suffix.
# XC=<xcframework> SUFFIX=-staged: link another engine, outputs get that suffix.
# Paths are relative to the project root because it contains a space.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
bash "$HERE/../app/session-hook.sh" >/dev/null
cd "$HERE/../root"
H="build/clip-tests/harness"
XC="${XC:-Frameworks/FreeRDP.xcframework}"   # XC=build/xcframework-clip/FreeRDP.xcframework: staged engine
FW="$XC/$(ls "$XC" | grep macos | head -1)"
SRC="Sources/NaruRDP"
HOOK="build/clip-tests/app/gen/naru_session_hook.c"
LIBS=(-lz -lcups -framework Accelerate -framework AppKit -framework AudioToolbox -framework AVFoundation
      -framework Carbon -framework CoreAudio -framework CoreFoundation -framework CoreGraphics
      -framework CoreMedia -framework CoreVideo -framework ImageIO -framework IOKit -framework PCSC
      -framework Security -framework SystemConfiguration -framework UniformTypeIdentifiers
      -framework VideoToolbox -framework QuartzCore -framework Metal -framework IOSurface)
CF=(-g -fobjc-arc -Wno-deprecated-declarations -I"$SRC/include" -I"$SRC" -I"$FW/Headers")
SAN="${SAN:-}"
[ "${ASAN:-0}" = 1 ] && SAN=address
TAG="${SUFFIX:-}"; [ -n "$SAN" ] && TAG="$TAG-${SAN:0:1}san"
D="$H/obj${TAG:--plain}"; mkdir -p "$D"
# Every source is compiled here, every time: other agents edit naru_internal.h concurrently,
# and objects built against different versions of it disagree about struct naru_session.
compile() { # <src> <obj>
  if [ -n "$SAN" ]; then clang "${CF[@]}" -fsanitize="$SAN" -O1 -c "$1" -o "$2"
  else clang "${CF[@]}" -c "$1" -o "$2"; fi
}
lib=()
for f in "$SRC"/*.c "$SRC"/*.m; do b="$(basename "${f%.*}")"; compile "$f" "$D/$b.o" & 
  [ "$b" = naru_session ] || lib+=("$D/$b.o"); done
compile "$HOOK" "$D/naru_session_hook.o" &
wait
SANF=(); [ -n "$SAN" ] && SANF=(-fsanitize="$SAN")
clang "${CF[@]}" ${SANF[@]+"${SANF[@]}"} "$H/harness.m" "${lib[@]}" "$D/naru_session.o" "$FW/libFreeRDPAll.a" "${LIBS[@]}" -o "$H/harness$TAG"
clang "${CF[@]}" ${SANF[@]+"${SANF[@]}"} build/clip-tests/app/appclient.m "${lib[@]}" "$D/naru_session_hook.o" "$FW/libFreeRDPAll.a" "${LIBS[@]}" -o "build/clip-tests/app/appclient$TAG"
clang -fobjc-arc -framework AppKit "$H/pbtool.m" -o "$H/pbtool"
echo built
