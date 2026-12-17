#!/bin/bash
# 120 fps server (low-latency encoder), full motion, 720p / 1080p, GPU and CPU post-decode paths.
R="$(cd "$(dirname "$0")/../.." && pwd)"; cd "$R"
for mode in gpu cpu; do
  out="$R/build/perf/fps120-$mode"; mkdir -p "$out"
  env FREERDP_H264_METAL=$([ $mode = gpu ] && echo 1 || echo 0) NARU_BENCH_VT=lowlatency NARU_BENCH_FPS=120 \
    NARU_BENCH_SIZES=1280x720,1920x1080 NARU_BENCH_PORT=34400 NARU_BENCH_CLIENT="$R/build/perf/gpu1/bin/naru-bench" \
    NARU_BENCH_OUT="$out" NARU_BENCH_CODECS=avc420,avc444 python3 scripts/bench/bench.py --runs 3 --only motion > "$out/motion.log" 2>&1
done
