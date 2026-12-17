#!/bin/bash
# Colour / HDR engine tests for FreeRDP patch 0011 (build/handoff/hdr.md). Reruns everything:
#   build/hdr-tests/run-colour.sh [quick]
# 1. SDR regression: 8-bit HEVC variants (Windows-like labels) decoded by the current engine
#    (Frameworks/) and the staged one, GPU and CPU post-decode path: per-stream hashes must match;
#    H.264 AVC420/444v1/444v2 (decbench streams, 3 rectangle layouts) likewise.
# 2. HDR suite on the staged engine, both paths: accuracy vs float64 reference (dither off),
#    patch dE00, banding (dither on), HDR plane.
# 3. render (offscreen HDR composite of the renderer spec), edge cases, facade (naru_colour.c).
# 4. leaks (20 cycles, both paths). 5. With NARU_COLOUR_ASAN=<instrumented build dir> (and SRC=
#    its source): the suite under ASan/UBSan.
# Env: NARU_COLOUR_XC (staged xcframework, default build/xcframework-colour/FreeRDP.xcframework).
# Logs: build/hdr-tests/logs/. Exit status != 0 on any failure.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$D/../.." && pwd)"
XC="${NARU_COLOUR_XC:-$ROOT/build/xcframework-colour/FreeRDP.xcframework}"
CUR="$ROOT/Frameworks/FreeRDP.xcframework"
L="$D/logs"; B="$D/bin"; mkdir -p "$L" "$B"
export WLOG_LEVEL=ERROR
fail=0
"$D/mk-colourtest.sh" "$CUR" "$B/ct-cur" 2>/dev/null || { echo "FAIL: build (current)"; exit 1; }
FACADE=1 "$D/mk-colourtest.sh" "$XC" "$B/ct-staged" 2>/dev/null || { echo "FAIL: build (staged)"; exit 1; }

sizes="1280 720"; [ "${1:-}" = quick ] || sizes="1280 720
1920 1080"
# both engines decode the same encoded bytes (kept here; small)
export COLOURTEST_STREAMS="$B/streams"; rm -rf "$COLOURTEST_STREAMS"; mkdir -p "$COLOURTEST_STREAMS"
echo "== 1. SDR regression (HEVC 8-bit, current vs staged engine)"
while read -r w h; do
  for g in 1 0; do
    FREERDP_H264_METAL=$g "$B/ct-cur" sdrhash $w $h > "$L/sdr-cur-${w}x$h-$g.txt" 2>&1
    FREERDP_H264_METAL=$g "$B/ct-staged" sdrhash $w $h > "$L/sdr-staged-${w}x$h-$g.txt" 2>&1 || fail=1
    a=$(grep -o 'hash [0-9a-f]* bgrx-hash [0-9a-f]*' "$L/sdr-cur-${w}x$h-$g.txt"); b=$(grep -o 'hash [0-9a-f]* bgrx-hash [0-9a-f]*' "$L/sdr-staged-${w}x$h-$g.txt")
    n=$(echo "$a" | grep -c hash)
    if [ -n "$a" ] && [ "$a" = "$b" ]; then echo "  ${w}x$h $([ $g = 1 ] && echo GPU || echo CPU): $n streams identical"; else echo "  ${w}x$h path $g: DIFFERENT"; fail=1; fi
  done
done <<< "$sizes"
echo "== 1b. SDR regression (H.264, decbench streams, current vs staged)"
DB="$B/decbench"
for n in cur staged; do X="$CUR/macos-arm64"; [ $n = staged ] && X="$XC/macos-arm64"
  clang -std=gnu11 -O2 -w -I"$X/Headers" "$ROOT/scripts/bench/decbench/decbench.c" -o "$DB-$n" "$X/libFreeRDPAll.a" \
    -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreFoundation -framework Foundation \
    -framework IOKit -framework Carbon -framework Metal -framework IOSurface -framework Security \
    -framework SystemConfiguration -framework AudioToolbox -lm -lz || { echo "FAIL: decbench build"; fail=1; }
done
ST="$ROOT/build/perf/streams"
[ -f "$ST/avc444v2_1920x1080.bin" ] || "$DB-cur" gen "$ST" 1920 1080 60 >/dev/null 2>&1
for mode in 0 1 2; do for g in 1 0; do
  a=$(FREERDP_H264_METAL=$g "$DB-cur" dec "$ST" 1920 1080 $mode 1 2>/dev/null | grep -o 'all-frames-hash [0-9a-f]*' | tr '\n' ' ')
  b=$(FREERDP_H264_METAL=$g "$DB-staged" dec "$ST" 1920 1080 $mode 1 2>/dev/null | grep -o 'all-frames-hash [0-9a-f]*' | tr '\n' ' ')
  if [ -n "$a" ] && [ "$a" = "$b" ]; then r="identical"; else r="DIFFERENT"; fail=1; fi
  echo "  1920x1080 layout $mode $([ $g = 1 ] && echo GPU || echo CPU): AVC420/444v1/444v2 $r"
done; done

echo "== 2. HDR suite (staged engine)"
for g in 1 0; do
  FREERDP_H264_COLOUR_DITHER=0 FREERDP_H264_METAL=$g "$B/ct-staged" hdr 1280 720 > "$L/hdr-nodither-$g.txt" 2>&1 || fail=1
  FREERDP_H264_METAL=$g "$B/ct-staged" hdr 1280 720 > "$L/hdr-dither-$g.txt" 2>&1 || fail=1
  echo "  $([ $g = 1 ] && echo GPU || echo CPU) path:"
  grep -E "^-- |reference|worst|banding|HDR plane" "$L/hdr-nodither-$g.txt" | sed 's/^/    [dither off] /' | grep -E "^.*(-- |reference|HDR plane)"
  grep -E "worst|banding" "$L/hdr-dither-$g.txt" | sed 's/^/    [dither on] /'
done
"$B/ct-cur" hdr 1280 720 > "$L/hdr-current-engine.txt" 2>&1
echo "  current engine on the same PQ stream: $(grep -m1 'worst patch' "$L/hdr-current-engine.txt")"

echo "== 3. render / edge / facade"
"$B/ct-staged" render 1280 720 > "$L/render.txt" 2>&1 || fail=1; grep -E "pixels|white" "$L/render.txt"
for g in 1 0; do FREERDP_H264_METAL=$g "$B/ct-staged" edge 642 362 > "$L/edge-$g.txt" 2>&1 || fail=1; done
grep -h "failure" "$L"/edge-*.txt | sed 's/^/  edge /'
"$B/ct-staged" facade 320 192 > "$L/facade.txt" 2>&1 || fail=1; sed 's/^/  /' "$L/facade.txt"

echo "== 4. leaks"
for g in 1 0; do
  FREERDP_H264_METAL=$g leaks --atExit -- "$B/ct-staged" leak 20 > "$L/leaks-$g.txt" 2>&1
  r=$(grep -E "^Process [0-9]+: [0-9]+ leaks" "$L/leaks-$g.txt"); echo "  $([ $g = 1 ] && echo GPU || echo CPU): $r"
  echo "$r" | grep -q ": 0 leaks" || fail=1
done

if [ -n "${NARU_COLOUR_ASAN:-}" ]; then
  echo "== 5. ASan/UBSan ($NARU_COLOUR_ASAN)"
  SRC="${SRC:-$NARU_COLOUR_ASAN-src}" "$D/mk-colourtest.sh" "$NARU_COLOUR_ASAN" "$B/ct-asan" -fsanitize=address,undefined -fno-omit-frame-pointer 2>/dev/null || fail=1
  export ASAN_OPTIONS=detect_leaks=0:halt_on_error=1 UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1
  for g in 1 0; do for m in "hdr 642 362" "sdrhash 642 362" "edge 642 362" "render 642 362"; do
    FREERDP_H264_METAL=$g "$B/ct-asan" $m > "$L/asan.txt" 2>&1 || { echo "  ASan FAIL: $m path $g"; grep -m5 -E "ERROR|runtime error" "$L/asan.txt"; fail=1; }
  done; done
  echo "  done"
fi

rm -rf "$B"/*.dSYM "$COLOURTEST_STREAMS"
[ $fail = 0 ] && echo "run-colour: PASS" || echo "run-colour: FAIL"
exit $fail
