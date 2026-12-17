#!/usr/bin/env python3
"""Small poor-network matrix (no sudo): bench client (build/bench/bin/naru-bench) -> relay2.py ->
test GFX server. Reuses scripts/bench/bench.py helpers (read-only import), writes only under
build/net-bench (NARU_BENCH_OUT). Ports 35210 (server) / 35211 (relay).
(scripts/bench/net copy of build/research-engine/impair_matrix.py; relay = ./relay2.py)"""
import json, os, sys, statistics
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
os.environ.setdefault("NARU_BENCH_OUT", os.path.join(ROOT, "build", "net-bench"))
os.environ.setdefault("NARU_BENCH_PORT", "35210")
os.environ.setdefault("NARU_BENCH_VT", "lowlatency")  # server keeps 60 fps (impair_ll setup)
sys.path.insert(0, os.path.join(ROOT, "scripts", "bench"))
import bench  # noqa: E402
bench.RELAY = os.path.join(HERE, "relay2.py")

SECS = int(os.environ.get("SECS", "12"))
RUNS = int(os.environ.get("RUNS", "1"))
AVC420 = ["/bpp:32", "/gfx:AVC444:off,AVC420:on,progressive:on,RFX:on", "/network:auto"]
T, U = "/multitransport:tcp-only", "/multitransport:udp"
def rtt(ms): return {"tcp_delay_ms": ms // 2, "udp_delay_ms": ms // 2}
CASES = [
    ("tcp-rtt50", T, bench.APP_GFX, rtt(50)),
    ("udp-rtt50", U, bench.APP_GFX, rtt(50)),
    ("tcp-rtt50-loss1", T, bench.APP_GFX, dict(rtt(50), tcp_loss=0.01)),
    ("udp-rtt50-loss1", U, bench.APP_GFX, dict(rtt(50), udp_loss=0.01)),
    ("tcp-rtt50-loss5", T, bench.APP_GFX, dict(rtt(50), tcp_loss=0.05)),
    ("udp-rtt50-loss5", U, bench.APP_GFX, dict(rtt(50), udp_loss=0.05)),
    ("tcp-rtt150-loss1", T, bench.APP_GFX, dict(rtt(150), tcp_loss=0.01)),
    ("udp-rtt150-loss1", U, bench.APP_GFX, dict(rtt(150), udp_loss=0.01)),
    ("tcp-rtt50-3mbit", T, bench.APP_GFX, dict(rtt(50), rate_kbps=3000)),
    ("udp-rtt50-3mbit", U, bench.APP_GFX, dict(rtt(50), rate_kbps=3000)),
    ("tcp-rtt50-3mbit-avc420", T, AVC420, dict(rtt(50), rate_kbps=3000)),
    ("udp-rtt50-3mbit-avc420", U, AVC420, dict(rtt(50), rate_kbps=3000)),
]
CAP_CASES = [
    ("tcp-rtt50", T, bench.APP_GFX, rtt(50)),
    ("udp-rtt50", U, bench.APP_GFX, rtt(50)),
    ("tcp-rtt50-3mbit", T, bench.APP_GFX, dict(rtt(50), rate_kbps=3000)),
    ("udp-rtt50-3mbit", U, bench.APP_GFX, dict(rtt(50), rate_kbps=3000)),
    ("tcp-rtt50-3mbit-avc420", T, AVC420, dict(rtt(50), rate_kbps=3000)),
    ("udp-rtt50-3mbit-avc420", U, AVC420, dict(rtt(50), rate_kbps=3000)),
    ("udp-rtt50-3mbit-loss1", U, bench.APP_GFX, dict(rtt(50), rate_kbps=3000, udp_loss=0.01)),
]
SET = os.environ.get("SET", "loss")
if SET == "cap":
    CASES = CAP_CASES
else:
    CASES = [c for c in CASES if "mbit" not in c[0]]
MOTION = os.environ.get("MOTION", "small")
FPS = os.environ.get("FPS", "60")
only = os.environ.get("ONLY")
if only:
    CASES = [c for c in CASES if c[0] in only.split(",")]


def gaps(path, after=3.0):
    fr = []
    try:
        for line in open(path):
            p = line.strip().split(",")
            if len(p) > 2 and p[1] == "frame":
                fr.append(float(p[0]))
    except FileNotFoundError:
        return {}
    fr = [t for t in fr if t >= after]
    g = [b - a for a, b in zip(fr, fr[1:])]
    if not g:
        return {"frames": len(fr)}
    gs = sorted(g)
    return {"frames": len(fr), "gap_p95_ms": round(gs[int(0.95 * (len(gs) - 1))] * 1000, 1),
            "gap_max_ms": round(gs[-1] * 1000, 1), "stalls_250ms": sum(1 for x in g if x > 0.25),
            "stall_s": round(sum(x for x in g if x > 0.25), 2)}


def main():
    out = {}
    d0 = os.path.join(bench.RAW, "matrix-" + SET)
    srv = bench.start_server(d0, opts=["--codec", "all", "--fps", FPS, "--udp", "--motion", MOTION,
                                       "--size", "1920x1080"])
    try:
        for name, opt, gfx, imp in CASES:
            runs = []
            for i in range(RUNS):
                d = os.path.join(d0, name, f"run{i}")
                os.makedirs(d, exist_ok=True)
                bench.log("matrix", name, i)
                cfg = dict({"udp_drop": False, "udp_loss": 0.0, "udp_delay_ms": 0, "tcp_delay_ms": 0}, **imp)
                rel = bench.start_relay(d, os.path.join(d, "ctl.json"), cfg=cfg)
                r = bench.run_client(d, bench.RPORT, SECS, gfx + [opt],
                                     ["--size", "1920x1080", "--warmup", "3", "--input-probe"])
                bench.stop(rel)
                try:
                    rs = json.load(open(os.path.join(d, "relay.json")))
                    r["relay"] = {k: rs.get(k) for k in ("tcp_s2c_bytes", "udp_s2c_bytes", "udp_dropped",
                                                         "udp_queue_dropped", "tcp_hol_events", "tcp_hol_ms")}
                except Exception:
                    pass
                r["gaps"] = gaps(os.path.join(d, "timeline.csv"))
                runs.append(r)
            out[name] = {"impairment": imp, "runs": runs}
            json.dump(out, open(os.path.join(bench.OUT, "matrix-" + SET + ".json"), "w"), indent=1)
    finally:
        for p in list(bench.procs):
            bench.stop(p)
    print("| case | fps | drop % | lat p50/p95/p99 ms | frame gap p95 / max ms | stalls >250ms (s) | ptr p50/p95 ms | connect / 1st frame ms | relay s->c MB TCP/UDP | transport |")
    print("|---|---|---|---|---|---|---|---|---|---|")
    for name, v in out.items():
        r = v["runs"][0]
        g = r.get("gaps", {})
        rl = r.get("relay", {})
        f = lambda k: r.get(k, "-")
        print(f"| {name} | {f('fps')} | {f('drop_pct')} | {f('lat_p50')}/{f('lat_p95')}/{f('lat_p99')} | "
              f"{g.get('gap_p95_ms','-')} / {g.get('gap_max_ms','-')} | {g.get('stalls_250ms','-')} ({g.get('stall_s','-')}) | "
              f"{f('in_p50')}/{f('in_p95')} | {f('connect_ms')} / {f('first_frame_ms')} | "
              f"{round((rl.get('tcp_s2c_bytes') or 0)/1e6,2)}/{round((rl.get('udp_s2c_bytes') or 0)/1e6,2)} | "
              f"{r.get('st_transport','-')} / {r.get('st_graphics','-')} | cpu {f('cpu_pct')}% |")


if __name__ == "__main__":
    main()
