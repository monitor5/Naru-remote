#!/usr/bin/env python3
"""Graphics reset while acknowledgements are suspended (frame-ack.md §3.6): small content, RTT 150,
Display Control resize 1920x1080 -> 1600x900 at 8 s. The picture must keep coming after the
resize (shadow resets its encoder and frame ids). Ports 35560/35561. Client: bin2/naru-bench."""
import os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
os.environ["NARU_BENCH_PORT"] = "35560"
os.environ.setdefault("FA_CLIENT", os.path.join(HERE, "bin2", "naru-bench"))
sys.path.insert(0, HERE)
import fa_matrix as fm  # noqa: E402
bench = fm.bench


def main():
    d0 = os.path.join(bench.RAW, "resize")
    bench.VT_OPTS = []
    bench.start_server(d0, opts=["--codec", "all", "--fps", "60", "--motion", "small", "--size", "1920x1080"])
    try:
        for pol in ["off", "suspend", "auto"]:
            d = os.path.join(d0, pol)
            os.makedirs(d, exist_ok=True)
            rel = bench.start_relay(d, os.path.join(d, "ctl.json"), cfg=fm.link(150))
            r = fm.run_client(d, 20, fm.GFX + [fm.T], {"NARU_FRAMEACK": pol},
                              ["--resize", "1600x900", "--resize-at", "8"])
            bench.stop(rel)
            fr = [l.split(",") for l in open(os.path.join(d, "timeline.csv")) if ",frame," in l]
            after = [float(x[0]) for x in fr if x[4].startswith("1600x")]
            print(pol, "frames", len(fr), "frames after resize", len(after),
                  "fps after", round((len(after) - 1) / (after[-1] - after[0]), 1) if len(after) > 2 else 0,
                  "events", r.get("fa_events"), flush=True)
    finally:
        for p in list(bench.procs):
            bench.stop(p)


if __name__ == "__main__":
    main()
