#!/bin/bash
# Input safety end to end: hs-server (Tools/harness/hostsetup/server, used as is) logs every key and
# mouse-button event it receives. Hold a key + the left button, break the link, release while it is
# broken, heal; the server must see every down matched by an up. Ports 35450 (server) / 35451 (relay).
cd "$(dirname "$0")/../../.."
HS=build/liveness/hs-35450.log
S=scripts/bench/net/liveness-scenario.sh
RDP=(/sec:tls -gfx /rfx /size:800x600 /network:auto /multitransport:tcp-only)
check() { # name, from-line
  python3 - "$HS" "$2" "$1" <<'PY'
import sys
lines = open(sys.argv[1]).read().splitlines()[int(sys.argv[2]):]
held = {}; seq = []
for l in lines:
    p = l.split("\t")
    if len(p) < 3 or p[0] not in ("EV KEY", "EV MOUSE", "KEY", "MOUSE") and not p[0].endswith(("KEY", "MOUSE")):
        continue
    kind = p[0].split()[-1]; f = int(p[2].split("=")[1], 16)
    if kind == "KEY":
        code = int(p[3].split("=")[1], 16) | (f & 0x100)
        k = ("key", code); down = not (f & 0x8000)
    else:
        k = ("btn", f & 0x7000); down = bool(f & 0x8000)
    held[k] = down; seq.append(("down" if down else "up") + " " + str(k))
stuck = [k for k, d in held.items() if d]
print(f"   {sys.argv[3]}: server saw {len(seq)} events: {', '.join(seq)}")
print(f"   {sys.argv[3]}: {'OK, nothing held' if not stuck else 'STUCK: ' + str(stuck)}")
PY
}
run() { local name=$1; shift; local from=$(wc -l < "$HS"); "$S" "$name" "$@" > /dev/null 2>&1; sleep 0.5; check "$name" "$from"
  grep -E "input resync|state: (re)?connect" "build/liveness/out/$name/probe.out" | cut -c1-120 | sed 's/^/      /'; }
export NARU_LIVENESS=1
# 1. blackhole 5 s while held; release during the blackhole (no reconnect: the ring must keep the ups)
run IN1-stall-release 14 35450 35451 '4:{"tcp_stall": true}' '9:{"tcp_stall": false}' -- --key-at 3 1E down --button-at 3 down --key-at 5 1E up --button-at 5 up -- "${RDP[@]}"
# 2. link killed while held, released while reconnecting (the ups never queue): resync after reconnect
run IN2-kill-release 14 35450 35451 '4:{"tcp_kill": 1, "tcp_refuse": true}' '7:{"tcp_refuse": false}' -- --key-at 3 1E down --button-at 3 down --key-at 5 1E up --button-at 5 up -- "${RDP[@]}"
# 3. link killed while held, still held after the reconnect (user keeps holding): released on resync, the user's later up harmless
run IN3-kill-held 16 35450 35451 '4:{"tcp_kill": 1}' -- --key-at 3 1D down --button-at 3 down --key-at 12 1D up --button-at 12 up -- "${RDP[@]}"
# 4. overflow during a blackhole: 3000 moves + 3000 wheel steps queued while stalled, then the ups
run IN4-overflow 16 35450 35451 '4:{"tcp_stall": true}' '10:{"tcp_stall": false}' -- --key-at 3 2A down --button-at 3 down --moves-at 5 3000 --key-at 6 2A up --button-at 6 up -- "${RDP[@]}"
grep "stats:" build/liveness/out/IN4-overflow/probe.out | tail -1 | grep -o "inq=.*"
