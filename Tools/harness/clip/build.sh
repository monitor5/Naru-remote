#!/bin/bash
# Builds the loopback harness (harness), the app-path test client (appclient) and pbtool into
# $WORK/bin from the NaruEngine sources (one consistent snapshot, compiled here).
# appclient links $WORK/gen/<file>_hook.c (app/session-hook.sh: the facade file with the
# reconnect-storm guard, guard off) instead of <file>.o.
# SAN=address|thread: compiles the NaruEngine C/ObjC sources with that sanitizer
# (ASAN=1 is the old spelling of SAN=address). Outputs get a -asan / -tsan suffix.
# XC=<xcframework> SUFFIX=-staged: link another engine, outputs get that suffix.
set -euo pipefail
. "$(dirname "$0")/env.sh"
bash "$CLIP/app/session-hook.sh" >/dev/null
XC="${XC:-$ROOT/Frameworks/FreeRDP.xcframework}"
FW="$XC/$(ls "$XC" | grep macos | head -1)"
SRC="$ROOT/Sources/NaruEngine"
HOOKBASE="$(cat "$WORK/gen/hook-base")"
HOOK="$WORK/gen/${HOOKBASE}_hook.c"
LIBS=(-lz -lcups -framework Accelerate -framework AppKit -framework AudioToolbox -framework AVFoundation
      -framework Carbon -framework CoreAudio -framework CoreFoundation -framework CoreGraphics
      -framework CoreMedia -framework CoreVideo -framework ImageIO -framework IOKit -framework PCSC
      -framework Security -framework SystemConfiguration -framework UniformTypeIdentifiers
      -framework VideoToolbox -framework QuartzCore -framework Metal -framework IOSurface)
INC=()
for d in "$SRC"/include "$SRC"/*/; do INC+=(-I"${d%/}"); done
CF=(-g -fobjc-arc -Wno-deprecated-declarations "${INC[@]}" -I"$FW/Headers")
SAN="${SAN:-}"
[ "${ASAN:-0}" = 1 ] && SAN=address
TAG="${SUFFIX:-}"; [ -n "$SAN" ] && TAG="$TAG-${SAN:0:1}san"
D="$WORK/obj${TAG:--plain}"; mkdir -p "$D"
# Every source is compiled here, every time: objects built against different versions of
# naru_internal.h disagree about struct naru_session.
compile() { # <src> <obj>
  if [ -n "$SAN" ]; then clang "${CF[@]}" -fsanitize="$SAN" -O1 -c "$1" -o "$2"
  else clang "${CF[@]}" -c "$1" -o "$2"; fi
}
lib=(); pids=()
while IFS= read -r f; do b="$(basename "${f%.*}")"; compile "$f" "$D/$b.o" & pids+=($!)
  [ "$b" = "$HOOKBASE" ] || lib+=("$D/$b.o"); done < <(find "$SRC" \( -name '*.c' -o -name '*.m' \) | sort)
compile "$HOOK" "$D/${HOOKBASE}_hook.o" & pids+=($!)
for p in "${pids[@]}"; do wait "$p"; done   # fail the build if any compile failed
SANF=(); [ -n "$SAN" ] && SANF=(-fsanitize="$SAN")
clang "${CF[@]}" ${SANF[@]+"${SANF[@]}"} "$CLIP/harness/harness.m" "${lib[@]}" "$D/$HOOKBASE.o" "$FW/libFreeRDPAll.a" "${LIBS[@]}" -o "$BINDIR/harness$TAG"
clang "${CF[@]}" ${SANF[@]+"${SANF[@]}"} "$CLIP/app/appclient.m" "${lib[@]}" "$D/${HOOKBASE}_hook.o" "$FW/libFreeRDPAll.a" "${LIBS[@]}" -o "$BINDIR/appclient$TAG"
clang -fobjc-arc -framework AppKit "$CLIP/harness/pbtool.m" -o "$BINDIR/pbtool"
echo built
