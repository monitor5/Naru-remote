#!/usr/bin/env python3
"""Summarises a naru-probe log (per-second 'stats:' lines): codec, caps, fps, decode ms, Mbit/s (TCP+UDP).
usage: stats-summary.py LOG [skip_seconds=3]"""
import re, sys
skip = int(sys.argv[2]) if len(sys.argv) > 2 else 3
rows = []
for line in open(sys.argv[1], errors="ignore"):
    m = re.search(r"\[\s*([0-9.]+)\] stats: (.*)", line)
    if not m: continue
    t = float(m.group(1)); s = m.group(2)
    g = lambda k: (re.search(k + r"=([0-9.]+)", s) or [None, "0"])[1]
    rows.append((t, int(g(r"\bin")), int(g("udp-in")), int(g("frames")), float(g("fps")), float(g("dec")),
                 (re.search(r"codec=([^|]*?) dec=", s) or [None, "?"])[1].strip(), (re.search(r"caps=(\S+)", s) or [None, "?"])[1],
                 (re.search(r"\| (\d+x\d+)@", s) or [None, "?"])[1], s.split("|")[0].strip()))
if len(rows) < skip + 2: print("too few stats lines:", len(rows)); sys.exit(1)
a, b = rows[skip], rows[-1]
dt = b[0] - a[0]
mbit = ((b[1] + b[2]) - (a[1] + a[2])) * 8 / dt / 1e6
fps = (b[3] - a[3]) / dt
decs = [r[5] for r in rows[skip:] if r[5] > 0]
codecs = sorted(set(r[6] for r in rows[skip:]))
print(f"{b[9]} | caps {b[7]} | {b[8]} | codec {', '.join(codecs)} | {fps:.1f} fps over {dt:.0f} s | {mbit:.2f} Mbit/s | decode {sum(decs)/max(1,len(decs)):.2f} ms")
