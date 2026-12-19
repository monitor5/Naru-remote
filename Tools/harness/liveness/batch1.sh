#!/bin/bash
# Fault scenarios against the heartbeat server (35410, streaming 30 fps AVC420, UDP offered).
cd "$(dirname "$0")/../../.."
export NARU_LIVENESS=1
S=Tools/harness/liveness/sc.sh
SP=$(cat build/liveness/server-35410.pid)
$S stall-heal tcp-only 45 35410 35411 tcp-only '6:{"tcp_stall": true}' '30:{"tcp_stall": false}'
$S oneway-s2c 45 35410 35411 tcp-only '6:{"tcp_stall_s2c": true}' '30:{"tcp_stall_s2c": false}'
$S oneway-c2s 30 35410 35411 tcp-only '6:{"tcp_stall_c2s": true}' '20:{"tcp_stall_c2s": false}'
$S kill-then-stall 60 35410 35411 tcp-only '6:{"tcp_kill": 1, "tcp_stall": true}' '40:{"tcp_stall": false}'
SERVER_PID=$SP $S server-freeze 50 35410 35411 tcp-only '6:SIGSTOP' '30:SIGCONT'
$S udp-path-death 60 35410 35411 udp '6:{"tcp_stall": true, "udp_drop": true}' '40:{"tcp_stall": false, "udp_drop": false}'
$S udp-only-death 45 35410 35411 udp '6:{"udp_drop": true}' '30:{"udp_drop": false}'
$S refuse-then-heal 45 35410 35411 tcp-only '6:{"tcp_kill": 1, "tcp_refuse": true}' '30:{"tcp_refuse": false}'
$S netdown-stall 50 35410 35411 tcp-only '6:{"tcp_stall": true}' '30:{"tcp_stall": false}' -- --net-at 7 down --net-at 32 up
$S flap 75 35410 35411 tcp-only '5:flap:2:3:60'
$S flap-long 90 35410 35411 tcp-only '5:flap:10:5:80'
