#!/usr/bin/env python3
"""Presentation jitter buffer (<= B ms) simulated on measured arrival times (frame-ack.md §7).
p_i = min(max(a_i, p_{i-1} + T), a_i + B), T = median arrival gap. Prints arrival vs presented
gap p95 / sd and the added delay (mean, p95)."""
import glob, os, statistics, sys
def load(path, skip=4.0):
    a = [float(l.split(",")[0]) * 1000 for l in open(path) if ",frame," in l]
    return [x for x in a if x >= a[0] + skip * 1000] if a else []
def stats(g):
    g2 = sorted(g); return g2[int(0.95 * (len(g2) - 1))], statistics.pstdev(g)
for path in sys.argv[1:]:
    a = load(path)
    if len(a) < 10: continue
    gaps = [y - x for x, y in zip(a, a[1:])]
    T = statistics.median(gaps)
    row = [os.path.basename(os.path.dirname(path)), "arrive p95 %.1f sd %.1f" % stats(gaps)]
    for B in (8.3, 16.7, 33.3):
        p = [a[0]]
        for x in a[1:]:
            p.append(min(max(x, p[-1] + T), x + B))
        pg = [y - x for x, y in zip(p, p[1:])]
        add = sorted(q - x for q, x in zip(p, a))
        row.append("B=%.0f: p95 %.1f sd %.1f +%.1f/+%.1f ms" % (B, *stats(pg), statistics.mean(add), add[int(0.95 * (len(add) - 1))]))
    print(" | ".join(row))
