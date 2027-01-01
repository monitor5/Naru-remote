#!/usr/bin/env python3
"""Input -> socket write latency from naru-probe --input-lat SENDS and wlog.dylib WRITES.
  inlat.py SENDS WRITES [--size N]
Each send is one key down+up (two fast-path input events, coalesced or not). The input write
size is the size seen most often as the first socket write after a send, among sizes that are
rare otherwise (frame acknowledgements and other PDUs have their own sizes); --size forces it.
Latency = first write of that size after the send. Prints p50/p95/p99/max ms and n."""
import collections, sys

sends = [int(x) for x in open(sys.argv[1]).read().split()]
writes = [tuple(map(int, l.split())) for l in open(sys.argv[2]) if l.strip()]
writes.sort()
size = int(sys.argv[sys.argv.index("--size") + 1]) if "--size" in sys.argv else None


def first_after(t0, want=None):
    lo, hi = 0, len(writes)
    while lo < hi:
        m = (lo + hi) // 2
        if writes[m][0] < t0: lo = m + 1
        else: hi = m
    for w in writes[lo:]:
        if w[0] - t0 > 200_000_000:
            return None
        if want is None or w[2] == want:
            return w
    return None


if size is None:
    first = collections.Counter(w[2] for w in (first_after(t) for t in sends) if w)
    allsz = collections.Counter(w[2] for w in writes)
    # the size that follows sends far more often than chance
    size = max(first, key=lambda s: first[s] / max(1, allsz[s]) * first[s])
lat = sorted((w[0] - t) / 1e6 for t in sends for w in [first_after(t, size)] if w)
q = lambda p: lat[min(len(lat) - 1, int(len(lat) * p))]
print(f"input write size {size} B, n={len(lat)}/{len(sends)}: p50 {q(.5):.2f} p95 {q(.95):.2f} p99 {q(.99):.2f} max {lat[-1]:.2f} ms")
