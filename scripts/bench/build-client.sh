#!/bin/bash
# Builds build/bench/bin/naru-bench: scripts/bench/naru-bench.c + the app's own NaruEngine facade
# (Sources/NaruEngine, compiled from a snapshot so concurrent edits cannot break a run) + the app's
# Frameworks/FreeRDP.xcframework. Keeps the previous binary if the facade does not compile.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# NARU_BENCH_BIN (output dir, default build/bench/bin) and NARU_BENCH_XC (xcframework, default
# Frameworks/FreeRDP.xcframework) select a variant build, e.g. a staged engine for A/B runs; the
# snapshot then lives next to the binary (<bin>/../naru-src).
OUT="${NARU_BENCH_BIN:-$ROOT/build/bench/bin}"
SNAP="$(dirname "$OUT")/naru-src"
XC="${NARU_BENCH_XC:-$ROOT/Frameworks/FreeRDP.xcframework}/macos-arm64"
mkdir -p "$OUT" "$SNAP.new"
rm -rf "$SNAP.new"/*
# NARU_BENCH_SNAPSHOT=keep rebuilds from the existing snapshot (build/bench/naru-src) instead of
# re-copying the live Sources/NaruEngine, so numbers stay comparable while others edit the sources.
if [ "${NARU_BENCH_SNAPSHOT:-}" = keep ] && [ -d "$SNAP" ]; then
  cp -R "$SNAP/." "$SNAP.new/"
else
  cp -R "$ROOT/Sources/NaruEngine/." "$SNAP.new/"
fi
# The facade is grouped into sub-folders (session/, input/, graphics/, ...): flatten the snapshot.
find "$SNAP.new" -mindepth 2 -type f \( -name '*.c' -o -name '*.m' -o -name '*.h' \) -not -path '*/include/*' -exec mv {} "$SNAP.new/" \;
OBJ="$(dirname "$OUT")/obj"; rm -rf "$OBJ"; mkdir -p "$OBJ"
CFLAGS=(-O2 -g -arch arm64 -mmacosx-version-min=14.0 -Wno-deprecated-declarations
        -I"$SNAP.new/include" -I"$SNAP.new" -I"$XC/Headers")
ok=1
for f in "$SNAP.new"/*.c "$SNAP.new"/*.m; do
  [ -e "$f" ] || continue
  extra=(-fno-common); [[ "$f" == *.m ]] && extra=(-fobjc-arc)
  clang "${CFLAGS[@]}" "${extra[@]}" -c "$f" -o "$OBJ/$(basename "$f").o" || { ok=0; break; }
done
if [ $ok = 1 ]; then
  clang "${CFLAGS[@]}" -c "$ROOT/scripts/bench/naru-bench.c" -o "$OBJ/naru-bench.o" || ok=0
fi
if [ $ok = 1 ]; then
  clang -arch arm64 -mmacosx-version-min=14.0 -o "$OUT/naru-bench.new" "$OBJ"/*.o "$XC/libFreeRDPAll.a" \
    -lz -lcups -framework Accelerate -framework AppKit -framework AudioToolbox -framework AVFoundation \
    -framework Carbon -framework CoreAudio -framework CoreFoundation -framework CoreGraphics \
    -framework CoreMedia -framework CoreVideo -framework ImageIO -framework IOKit -framework PCSC \
    -framework Security -framework SystemConfiguration -framework UniformTypeIdentifiers \
    -framework VideoToolbox -framework Metal -framework IOSurface 2>&1 | grep -v "was built for newer" || true
  [ -x "$OUT/naru-bench.new" ] || ok=0
fi
if [ $ok = 1 ]; then
  mv "$OUT/naru-bench.new" "$OUT/naru-bench"
  rm -rf "$SNAP"; mv "$SNAP.new" "$SNAP"
  echo "built $OUT/naru-bench"
else
  rm -rf "$SNAP.new" "$OUT/naru-bench.new"
  if [ -x "$OUT/naru-bench" ]; then echo "WARNING: Sources/NaruEngine did not build; keeping the previous naru-bench" >&2
  else echo "ERROR: naru-bench could not be built" >&2; exit 1; fi
fi
