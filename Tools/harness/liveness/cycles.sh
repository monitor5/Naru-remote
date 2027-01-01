#!/bin/bash
# 30 blackhole/heal cycles in one session; samples threads / fds / RSS of the probe every 10 s.
cd "$(dirname "$0")/../../.."
export NARU_LIVENESS=1 MallocStackLogging=lite
OUT=build/liveness/out/cycles30-samples.txt; : > $OUT
( sleep 3
  while true; do
    P=$(pgrep -f "^[^ ]*naru-probe .*127.0.0.1:35417" | head -1)
    [ -z "$P" ] && { sleep 2; P=$(pgrep -f "^[^ ]*naru-probe .*127.0.0.1:35417" | head -1); [ -z "$P" ] && break; }
    T=$(ps -M -p $P | tail -n +2 | wc -l | tr -d ' '); F=$(lsof -p $P 2>/dev/null | wc -l | tr -d ' ')
    R=$(ps -o rss= -p $P | tr -d ' '); echo "$(date +%s) threads=$T fds=$F rss_kb=$R" >> $OUT; sleep 10
  done ) &
PROBE=Tools/harness/liveness/leakprobe.sh Tools/harness/liveness/sc.sh cycles30 470 35410 35417 tcp-only '5:flap:10:5:455'
wait
