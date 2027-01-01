#!/bin/bash
# Final scenario matrix (liveness.md). Ports: servers 35410 (HB 1 s, 30 fps, UDP), 35430 (static, no HB),
# 35440 (NLA, shared test bench binary); relays 3546x.
cd "$(dirname "$0")/../../.."
export NARU_LIVENESS=1 NARU_LIVENESS_TRACE=${TRACE:-0}
S=Tools/harness/liveness/sc.sh
SP=$(cat build/liveness/server-35410.pid)
$S F01-stall-forever 30 35410 35461 tcp-only '6:{"tcp_stall": true}'
$S F02-stall-heal 45 35410 35461 tcp-only '6:{"tcp_stall": true}' '30:{"tcp_stall": false}'
$S F03-oneway-s2c 45 35410 35461 tcp-only '6:{"tcp_stall_s2c": true}' '30:{"tcp_stall_s2c": false}'
$S F04-oneway-c2s 30 35410 35461 tcp-only '6:{"tcp_stall_c2s": true}' '20:{"tcp_stall_c2s": false}'
$S F05-kill-then-stall 60 35410 35461 tcp-only '6:{"tcp_kill": 1, "tcp_stall": true}' '40:{"tcp_stall": false}'
SERVER_PID=$SP $S F06-server-freeze 50 35410 35461 tcp-only '6:SIGSTOP' '30:SIGCONT'
$S F07-udp-path-death 60 35410 35461 udp '6:{"tcp_stall": true, "udp_drop": true}' '40:{"tcp_stall": false, "udp_drop": false}'
$S F08-udp-only-death 45 35410 35461 udp '6:{"udp_drop": true}' '30:{"udp_drop": false}'
$S F09-refuse-heal 45 35410 35461 tcp-only '6:{"tcp_kill": 1, "tcp_refuse": true}' '30:{"tcp_refuse": false}'
$S F10-netdown 50 35410 35461 tcp-only '6:{"tcp_stall": true}' '30:{"tcp_stall": false}' -- --net-at 7 down --net-at 32 up
$S F11-netchanged 40 35410 35461 tcp-only '6:{"tcp_stall": true}' '25:{"tcp_stall": false}' -- --net-at 7 changed
$S F12-wake 40 35410 35461 tcp-only '6:{"tcp_stall": true}' '25:{"tcp_stall": false}' -- --net-at 7 wake
$S F13-netchanged-healthy 30 35410 35461 tcp-only -- --net-at 5 changed --net-at 12 wake --net-at 18 down --net-at 19 up
$S F14-flap-2-3 75 35410 35461 tcp-only '5:flap:2:3:60'
$S F15-flap-10-5 90 35410 35461 tcp-only '5:flap:10:5:80'
$S F16-rtt600-stall-heal 60 35410 35461 tcp-only '0:{"tcp_delay_ms": 300, "tcp_loss": 0.02}' '10:{"tcp_stall": true}' '40:{"tcp_stall": false}'
EXTRA_RDP="/network:lan" $S F17-silent-server 90 35430 35461 tcp-only '45:{"tcp_stall": true}'
export USER_NAME=bench USER_PASS=bench EXTRA_RDP="/sec:nla"
$S F18-connect-stall-tcp 30 35440 35462 tcp-only '0:{"tcp_delay_ms": 50, "tcp_stall": true}'
$S F19-connect-stall-tls 30 35440 35462 tcp-only '0:{"tcp_delay_ms": 50}' '0.25:{"tcp_stall": true}'
$S F20-connect-stall-nla 30 35440 35462 tcp-only '0:{"tcp_delay_ms": 50}' '0.45:{"tcp_stall": true}'
$S F21-connect-stall-rdp 30 35440 35462 tcp-only '0:{"tcp_delay_ms": 50}' '0.75:{"tcp_stall": true}'
$S F22-reconnect-stall-tls 60 35440 35462 tcp-only '0:{"tcp_delay_ms": 50}' '6:{"tcp_kill": 1}' '6.3:{"tcp_stall": true}' '45:{"tcp_stall": false}'
$S F23-reconnect-stall-rdp 60 35440 35462 tcp-only '0:{"tcp_delay_ms": 50}' '6:{"tcp_kill": 1}' '6.8:{"tcp_stall": true}' '45:{"tcp_stall": false}'
