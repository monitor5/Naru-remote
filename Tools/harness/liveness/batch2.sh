#!/bin/bash
cd "$(dirname "$0")/../../.."
export NARU_LIVENESS=1 NARU_LIVENESS_TRACE=1
S=Tools/harness/liveness/sc.sh
$S stall-heal 45 35410 35411 tcp-only '6:{"tcp_stall": true}' '30:{"tcp_stall": false}'
# blackhole during each stage of the FIRST connect (RTT 100 ms; NLA server 35440: tcp <0.2 s, tls 0.2-0.4, nla 0.4-0.6, rdp 0.6-1.0)
export USER_NAME=bench USER_PASS=bench EXTRA_RDP="/sec:nla"
$S connect-stall-tcp 50 35440 35441 tcp-only '0:{"tcp_delay_ms": 50, "tcp_stall": true}' '35:{"tcp_stall": false}'
$S connect-stall-tls 50 35440 35441 tcp-only '0:{"tcp_delay_ms": 50}' '0.25:{"tcp_stall": true}' '35:{"tcp_stall": false}'
$S connect-stall-nla 50 35440 35441 tcp-only '0:{"tcp_delay_ms": 50}' '0.45:{"tcp_stall": true}' '35:{"tcp_stall": false}'
$S connect-stall-rdp 50 35440 35441 tcp-only '0:{"tcp_delay_ms": 50}' '0.75:{"tcp_stall": true}' '35:{"tcp_stall": false}'
# blackhole during each stage of a RECONNECT: kill at 6, stall once the stage is reached
$S reconnect-stall-tls 60 35440 35441 tcp-only '0:{"tcp_delay_ms": 50}' '6:{"tcp_kill": 1}' '6.3:{"tcp_stall": true}' '45:{"tcp_stall": false}'
$S reconnect-stall-rdp 60 35440 35441 tcp-only '0:{"tcp_delay_ms": 50}' '6:{"tcp_kill": 1}' '6.8:{"tcp_stall": true}' '45:{"tcp_stall": false}'
