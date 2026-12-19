#!/bin/bash
cd "$(dirname "$0")/../../.."
export NARU_LIVENESS=1 NARU_LIVENESS_TRACE=1
S=Tools/harness/liveness/sc.sh
$S stall-heal 45 35410 35416 tcp-only '6:{"tcp_stall": true}' '30:{"tcp_stall": false}'
export USER_NAME=bench USER_PASS=bench EXTRA_RDP="/sec:nla"
$S connect-stall-tls 45 35440 35441 tcp-only '0:{"tcp_delay_ms": 50}' '0.25:{"tcp_stall": true}' '30:{"tcp_stall": false}'
$S connect-stall-nla 45 35440 35441 tcp-only '0:{"tcp_delay_ms": 50}' '0.45:{"tcp_stall": true}' '30:{"tcp_stall": false}'
$S connect-stall-rdp 45 35440 35441 tcp-only '0:{"tcp_delay_ms": 50}' '0.75:{"tcp_stall": true}' '30:{"tcp_stall": false}'
$S reconnect-stall-rdp 60 35440 35441 tcp-only '0:{"tcp_delay_ms": 50}' '6:{"tcp_kill": 1}' '6.8:{"tcp_stall": true}' '45:{"tcp_stall": false}'
