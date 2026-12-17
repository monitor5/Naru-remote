#!/bin/bash
# Colour / decode-equivalence regression check for the H.264 post-decode paths (hdr.md P0).
#
#   scripts/bench/decbench/colorcheck.sh [SIZES]     e.g. "1366x768 1920x1080 2560x1600"
#
# 1. `decbench formula`: FreeRDP's integer YUV->RGB against the ideal full-range BT.709 matrix over
#    all 16.7 M Y'CbCr triples (max per-channel diff must be <= 1 level; NEON == generic).
# 2. For each size, AVC420 / AVC444v1 / AVC444v2 streams (FreeRDP's own encoder, generated on first
#    use into build/perf/streams) decoded through avc420_decompress / avc444_decompress with the GPU
#    post-decode path (FREERDP_H264_METAL=1) and the CPU path (=0), in three rectangle layouts
#    (full frame, odd-sized rects, a server's 64x64 tile grid). Every frame's output must be
#    bit-identical; on a mismatch the frames are dumped and the max per-channel diff is printed.
# Also prints the per-frame decode cost of both paths (client capacity input, see perf.md).
# Env: NARU_BENCH_XC (xcframework, default Frameworks/FreeRDP.xcframework). Exit 1 on any failure.
set -uo pipefail
export WLOG_LEVEL=WARN   # the GPU path logs an INFO line into the hash output otherwise
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
XC="${NARU_BENCH_XC:-$ROOT/Frameworks/FreeRDP.xcframework}/macos-arm64"
OUT="$ROOT/build/perf/colorcheck"; STREAMS="$ROOT/build/perf/streams"
mkdir -p "$OUT" "$STREAMS"
BIN="$OUT/decbench"
clang -std=gnu11 -O2 -Wall -Wno-unused-result -Wno-deprecated-declarations -I"$XC/Headers" \
  "$ROOT/scripts/bench/decbench/decbench.c" -o "$BIN" "$XC/libFreeRDPAll.a" \
  -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreFoundation \
  -framework Foundation -framework IOKit -framework Carbon -framework Metal -framework IOSurface \
  -framework Security -framework SystemConfiguration -lm -lz || { echo "FAIL: build"; exit 1; }

fail=0
echo "== formula"
"$BIN" formula || fail=1

for size in ${1:-1366x768 1920x1080}; do
  w=${size%x*}; h=${size#*x}
  [ -f "$STREAMS/avc444v2_${size}.bin" ] || "$BIN" gen "$STREAMS" "$w" "$h" 60 >/dev/null 2>&1
  for mode in 0 1 2; do
    for g in 0 1; do
      FREERDP_H264_METAL=$g "$BIN" dec "$STREAMS" "$w" "$h" $mode 4 2>/dev/null > "$OUT/dec-$size-$mode-$g.txt"
    done
    for codec in avc420 avc444v1 avc444v2; do
      hc=$(grep -A1 "^$codec " "$OUT/dec-$size-$mode-0.txt" | grep -o 'all-frames-hash [0-9a-f]*')
      hg=$(grep -A1 "^$codec " "$OUT/dec-$size-$mode-1.txt" | grep -o 'all-frames-hash [0-9a-f]*')
      tc=$(grep -A1 "^$codec " "$OUT/dec-$size-$mode-0.txt" | grep -o 'wall p50 [0-9.]*.*CPU [0-9.]*' | sed 's/ ms\/frame, process//')
      tg=$(grep -A1 "^$codec " "$OUT/dec-$size-$mode-1.txt" | grep -o 'wall p50 [0-9.]*.*CPU [0-9.]*' | sed 's/ ms\/frame, process//')
      if [ -n "$hc" ] && [ "$hc" = "$hg" ]; then res="bit-exact"; else
        res="DIFFERENT"; fail=1
        d0="$OUT/dump-$codec-$size-$mode-cpu"; d1="$OUT/dump-$codec-$size-$mode-gpu"; mkdir -p "$d0" "$d1"
        DECBENCH_DUMP="$d0" FREERDP_H264_METAL=0 "$BIN" dec "$STREAMS" "$w" "$h" $mode 1 >/dev/null 2>&1
        DECBENCH_DUMP="$d1" FREERDP_H264_METAL=1 "$BIN" dec "$STREAMS" "$w" "$h" $mode 1 >/dev/null 2>&1
        res="$res $(python3 -I - "$d0" "$d1" "$codec" <<'EOF'
import sys, os
a, b, c = sys.argv[1:4]; m = [0, 0, 0]; n = 0
for f in sorted(os.listdir(a)):
    if not f.startswith(c + "_"): continue
    x = open(os.path.join(a, f), "rb").read(); y = open(os.path.join(b, f), "rb").read()
    for i in range(0, min(len(x), len(y)), 4):
        if x[i:i+3] != y[i:i+3]:
            n += 1
            for k in range(3): m[k] = max(m[k], abs(x[i+k] - y[i+k]))
print(f"max |diff| B {m[0]} G {m[1]} R {m[2]}, {n} px differ")
EOF
) (first 8 frames)"
        rm -rf "$d0" "$d1"   # up to 2 x 8 x 33 MB at 4K: never leave them behind
      fi
      printf "%-9s %-10s mode %d  %-26s cpu-path: %-40s gpu-path: %s\n" "$codec" "$size" $mode "$res" "$tc" "$tg"
    done
  done
done
[ $fail = 0 ] && echo "colorcheck: PASS" || echo "colorcheck: FAIL"
exit $fail
