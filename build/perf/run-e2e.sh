#!/bin/bash
# A/B end-to-end full-motion runs: GPU path (default) and CPU path (FREERDP_H264_METAL=0) of the
# staged engine, server HW encoder and low-latency encoder.
R="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$R"
C="$R/build/perf/gpu1/bin/naru-bench"
for vt in hw ll; do
  for path in gpu cpu; do
    out="$R/build/perf/e2e-$path-$vt"; mkdir -p "$out"
    env FREERDP_H264_METAL=$([ $path = gpu ] && echo 1 || echo 0) FREERDP_H264_METAL_STATS=1 \
      $([ $vt = ll ] && echo NARU_BENCH_VT=lowlatency) NARU_BENCH_PORT=34400 NARU_BENCH_CLIENT="$C" \
      NARU_BENCH_OUT="$out" NARU_BENCH_CODECS=avc444,avc420 \
      python3 scripts/bench/bench.py --runs 3 --only motion > "$out/motion.log" 2>&1
  done
done
