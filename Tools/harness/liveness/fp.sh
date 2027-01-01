#!/bin/bash
# False-positive soak: 10 min each, in parallel, healthy-but-slow links. Expect 0 reconnects.
cd "$(dirname "$0")/../../.."
export NARU_LIVENESS=1
S=Tools/harness/liveness/sc.sh
T=${T:-600}
$S fp-static-hb-direct $T 35420 35421 tcp-only &
$S fp-static-hb-rtt300-loss2 $T 35420 35422 tcp-only '0:{"tcp_delay_ms": 150, "tcp_jitter_ms": 60, "tcp_loss": 0.02}' &
$S fp-static-hb-rtt600-loss2 $T 35420 35423 tcp-only '0:{"tcp_delay_ms": 300, "tcp_loss": 0.02}' &
$S fp-static-nohb-rtt600-loss2 $T 35430 35431 tcp-only '0:{"tcp_delay_ms": 300, "tcp_loss": 0.02}' &
$S fp-stream-hb-rtt600-loss2-1mbit $T 35410 35415 tcp-only '0:{"tcp_delay_ms": 300, "tcp_loss": 0.02, "rate_kbps": 1000}' &
wait
