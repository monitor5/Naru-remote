#!/usr/bin/env python3
"""Timings of one liveness-scenario.sh run: for each fault event, when the client showed
"reconnecting", and for each heal event, when it was connected again and painted its first
frame. Times are seconds since the probe started (the event file and the probe log share
that origin within a few ms). Usage: analyze.py OUTDIR [--json]"""
import json, re, sys

d = sys.argv[1]
log = open(f"{d}/probe.out", errors="replace").read().splitlines()
ev = []
start = None
for line in open(f"{d}/events"):
    p = line.split(None, 1)
    if p[0] == "start":
        start = float(p[1])
        continue
    ev.append((float(p[0]), p[1].strip()))
# event times count from the runner's start; probe times from the probe's own start
epoch = next((float(m.group(1)) for m in (re.search(r"\] epoch ([\d.]+)", l) for l in log) if m), None)
if start and epoch:
    ev = [(round(t + start - epoch, 3), a) for t, a in ev]
ev.sort()

states, frames, live, deaths, timeouts = [], [], [], [], []
for line in log:
    m = re.match(r"\[\s*([\d.]+)\] (.*)", line)
    if not m:
        continue
    t, msg = float(m.group(1)), m.group(2)
    if msg.startswith("state: "):
        states.append((t, msg[7:].split(" ")[0]))
    elif msg.startswith("frame: first after connect"):
        frames.append(t)
    elif msg.startswith("liveness: "):
        live.append((t, msg))
    elif msg.startswith("network event injected"):
        ev.append((t, "client " + msg))
for line in log:
    if "link declared dead" in line:
        deaths.append(line.split("] ", 1)[-1][:160])
    if "attempt deadline" in line:
        timeouts.append(line.split("] ", 1)[-1][:160])
ev.sort()


def is_fault(a):
    return ('true' in a and ('stall' in a or 'drop' in a or 'refuse' in a)) or a == "SIGSTOP" \
        or "tcp_kill" in a or a.endswith("injected: 2") or a == "stall"


def is_heal(a):
    return ('false' in a and ('stall' in a or 'drop' in a or 'refuse' in a)) or a == "SIGCONT" \
        or a == "heal" or a.endswith("injected: 1")


def first_after(lst, t, pred=lambda x: True):
    for x in lst:
        tt = x[0] if isinstance(x, tuple) else x
        if tt >= t and pred(x):
            return x
    return None


rows = []
for t, a in ev:
    r = {"t": t, "event": a}
    if is_fault(a):
        x = first_after(states, t, lambda s: s[1] in ("reconnecting", "disconnected"))
        r["reconnecting_after"] = round(x[0] - t, 2) if x else None
        r["state"] = x[1] if x else None
    if is_heal(a):
        x = first_after(states, t, lambda s: s[1] == "connected")
        r["connected_after"] = round(x[0] - t, 2) if x else None
        f = first_after(frames, x[0]) if x else None
        r["first_frame_after"] = round(f - t, 2) if f else None
    rows.append(r)

reconnects = sum(1 for s in states if s[1] == "reconnecting")
out = {"dir": d, "events": rows, "states": states, "reconnecting_count": reconnects,
       "final": states[-1][1] if states else None, "deaths": deaths, "attempt_timeouts": timeouts,
       "exit": [l for l in log if l.startswith("probe exit")][-1:] }
if "--json" in sys.argv:
    print(json.dumps(out))
else:
    print(f"== {d.split('/')[-1]}: {len(states)} state changes, {reconnects} reconnecting, final {out['final']}")
    for r in rows:
        print("  ", r)
    for x in deaths:
        print("   dead:", x)
    for x in timeouts:
        print("   deadline:", x)
