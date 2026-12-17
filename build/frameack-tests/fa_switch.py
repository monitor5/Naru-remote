#!/usr/bin/env python3
"""Link degrades mid-session (frame-ack.md §6): full-motion 1080p60, RTT 150 ms; the link is
unlimited for 15 s, 2 Mbit/s from 15 s to 45 s, unlimited again until 70 s. Per policy: latency
per 5 s bucket, worst latency, fps. Same ports / tools as fa_matrix.py (35540/35541)."""
import json, os, sys, threading, time
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import fa_matrix as fm  # noqa: E402
bench = fm.bench

PHASES = [(0, 0), (15, int(os.environ.get("KBPS", "2000"))), (45, 0)]
SECS = 70
CONTENT = os.environ.get("CONTENT", "full")


def buckets(path):
    fr = []
    for line in open(path):
        p = line.strip().split(",")
        if len(p) > 3 and p[1] == "frame":
            fr.append((float(p[0]), float(p[3])))
    if not fr:
        return []
    t0 = fr[0][0]
    out = {}
    for t, l in fr:
        b = int((t - t0) // 5) * 5
        out.setdefault(b, []).append(l)
    return [(b, len(v) / 5.0, round(sorted(v)[len(v) // 2], 0), round(max(v), 0)) for b, v in sorted(out.items())]


def main():
    res = {}
    d0 = os.path.join(bench.RAW, "switch-" + CONTENT)
    bench.VT_OPTS = [] if CONTENT == "small" else ["--vt-pipelined"]  # see fa_matrix.py
    srv = bench.start_server(d0, opts=["--codec", "all", "--fps", "60", "--motion", CONTENT,
                                       "--size", "1920x1080"])
    try:
        for pol in os.environ.get("POLICIES", "off,suspend,auto").split(","):
            d = os.path.join(d0, pol)
            os.makedirs(d, exist_ok=True)
            ctl = os.path.join(d, "ctl.json")
            rel = bench.start_relay(d, ctl, cfg=fm.link(150))
            start = time.time()

            def shaper():
                for at, kbps in PHASES[1:]:
                    time.sleep(max(0, start + 4 + at - time.time()))  # ~4 s to the first frame
                    bench.set_relay(ctl, rate_kbps=kbps)
            th = threading.Thread(target=shaper, daemon=True)
            th.start()
            bench.log("switch", CONTENT, pol)
            r = fm.run_client(d, SECS, fm.GFX + [fm.T], {"NARU_FRAMEACK": pol})
            bench.stop(rel)
            b = buckets(os.path.join(d, "timeline.csv"))
            res[pol] = {"buckets": b, "fa_events": r.get("fa_events"), "rss": r.get("rss_mb")}
            print(pol, "events", r.get("fa_events"), flush=True)
            for x in b:
                print("   t=%3ds fps %5.1f lat p50 %6.0f max %6.0f" % x, flush=True)
            json.dump(res, open(os.path.join(bench.OUT, f"switch-{CONTENT}.json"), "w"), indent=1)
    finally:
        for p in list(bench.procs):
            bench.stop(p)


if __name__ == "__main__":
    main()
