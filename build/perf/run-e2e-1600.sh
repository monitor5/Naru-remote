#!/bin/bash
# GPU vs CPU post-decode path, 2560x1600 full motion, server HW encoder, current Frameworks engine.
R="$(cd "$(dirname "$0")/../.." && pwd)"; cd "$R"
for path in gpu cpu; do
  out="$R/build/perf/e2e1600-$path"; mkdir -p "$out"
  env FREERDP_H264_METAL=$([ $path = gpu ] && echo 1 || echo 0) NARU_BENCH_PORT=33975 \
    NARU_BENCH_CLIENT="$R/build/perf/cur/bin/naru-bench" NARU_BENCH_SIZES=2560x1600 \
    NARU_BENCH_OUT="$out" NARU_BENCH_CODECS=avc444,avc420 \
    python3 scripts/bench/bench.py --runs 3 --only motion > "$out/motion.log" 2>&1
done
