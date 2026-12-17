#!/usr/bin/env python3
"""Frame-acknowledgement matrix (build/handoff/frame-ack.md). No sudo: naru-bench (built from the
facade with naru_frameack.c) -> build/research-engine/relay2.py (used in place, unmodified) ->
scripts/test-gfx-server.sh. Policies are selected with NARU_FRAMEACK=<off|ack|early|suspend|auto>.

  SET=rtt|bw|loss|slow|drift|udp|all  [SECS=20] [ONLY=substr] python3 fa_matrix.py
Ports 35540 (server) / 35541 (relay). Results: build/frameack-tests/out/<SET>.json + raw/.
"""
import json, os, statistics, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
os.environ.setdefault("NARU_BENCH_OUT", os.path.join(HERE, "out"))
os.environ.setdefault("NARU_BENCH_PORT", "35540")
os.environ.setdefault("NARU_BENCH_VT", "lowlatency")
sys.path.insert(0, os.path.join(ROOT, "scripts", "bench"))
import bench  # noqa: E402

bench.RELAY = os.path.join(ROOT, "build", "research-engine", "relay2.py")
CLIENT = os.environ.get("FA_CLIENT", os.path.join(HERE, "bin", "naru-bench"))
SECS = int(os.environ.get("SECS", "20"))
GFX = ["/bpp:32", "/gfx:AVC444:on,AVC420:on,progressive:on,RFX:on", "/network:auto"]
T, U = "/multitransport:tcp-only", "/multitransport:udp"


def link(rtt=0, loss=0.0, kbps=0, udp=False):
    c = {"udp_drop": False, "udp_loss": 0.0, "udp_delay_ms": rtt // 2, "tcp_delay_ms": rtt // 2,
         "rate_kbps": kbps}
    if loss:
        c["udp_loss" if udp else "tcp_loss"] = loss
    return c


def cells(set_):
    out = []  # (name, content, policy, linkcfg, transport, secs, env)
    P3 = ["off", "suspend", "auto"]
    if set_ == "rtt":
        for content in ["small", "full", "bar"]:
            for rtt in ([0, 50, 150, 300, 600] if content != "bar" else [150, 300]):
                for p in P3 + (["early"] if content == "small" else []) + (
                        ["ack"] if content == "small" and rtt == 150 else []):
                    out.append((f"{content}-rtt{rtt}-{p}", content, p, link(rtt), T, SECS, {}))
    elif set_ == "bw":
        for content in ["small", "full"]:
            for kbps in [10000, 2000]:
                for rtt in [50, 150, 300]:
                    for p in P3:
                        out.append((f"{content}-{kbps//1000}mbit-rtt{rtt}-{p}", content, p,
                                    link(rtt, kbps=kbps), T, max(SECS, 40), {}))
    elif set_ == "loss":
        for loss in [0.01, 0.05]:
            for rtt in [50, 150]:
                for p in P3:
                    out.append((f"small-loss{int(loss*100)}-rtt{rtt}-{p}", "small", p,
                                link(rtt, loss=loss), T, SECS, {}))
    elif set_ == "slow":
        for rtt in [50, 150]:
            for p in P3 + ["ack"]:  # "off" installs no hook, so no slowness is injected: "ack" is the baseline
                out.append((f"full-slow25-rtt{rtt}-{p}", "full", p, link(rtt), T, max(SECS, 40),
                            {"NARU_FRAMEACK_TEST_SLOW_MS": "25"}))
    elif set_ == "drift":
        for p in P3:
            out.append((f"full-2mbit-rtt150-{p}-120s", "full", p, link(150, kbps=2000), T, 120, {}))
    elif set_ == "udp":
        for p in P3:
            out.append((f"udp-small-rtt150-{p}", "small", p, link(150, udp=True), U, SECS, {}))
            out.append((f"udp-full-2mbit-rtt150-{p}", "full", p, link(150, kbps=2000, udp=True), U,
                        max(SECS, 40), {}))
    return out


def timeline_metrics(path, skip=4.0):
    fr = []
    try:
        for line in open(path):
            p = line.strip().split(",")
            if len(p) > 3 and p[1] == "frame":
                fr.append((float(p[0]), float(p[3])))
    except FileNotFoundError:
        return {}
    if len(fr) < 3:
        return {"frames": len(fr)}
    t0 = fr[0][0] + skip
    fr = [x for x in fr if x[0] >= t0]
    if len(fr) < 3:
        return {"frames": len(fr)}
    g = sorted((b[0] - a[0]) * 1000 for a, b in zip(fr, fr[1:]))
    gaps = [(b[0] - a[0]) * 1000 for a, b in zip(fr, fr[1:])]
    lat = [x[1] for x in fr]
    q = max(1, len(lat) // 4)
    pc = lambda v, k: v[min(len(v) - 1, int(k / 100 * (len(v) - 1)))]
    ls = sorted(lat)
    return {"frames": len(fr), "fps": round((len(fr) - 1) / (fr[-1][0] - fr[0][0]), 1),
            "gap_p50": round(pc(g, 50), 1), "gap_p95": round(pc(g, 95), 1), "gap_max": round(g[-1], 1),
            "gap_sd": round(statistics.pstdev(gaps), 1),
            "stalls": sum(1 for x in gaps if x > 250), "stall_s": round(sum(x for x in gaps if x > 250) / 1000, 2),
            "lat_p50": round(pc(ls, 50), 1), "lat_p95": round(pc(ls, 95), 1), "lat_p99": round(pc(ls, 99), 1),
            "lat_max": round(ls[-1], 1),
            "drift": round(statistics.median(lat[-q:]) - statistics.median(lat[:q]), 1)}


def run_client(d, secs, rdp, env, extra=()):
    os.makedirs(d, exist_ok=True)
    e = dict(os.environ)
    e["NARU_BENCH_CONFIG"] = bench.CONFIG
    e["WLOG_APPENDER"] = "FILE"
    e["WLOG_FILEAPPENDER_OUTPUT_FILE_PATH"] = d
    e["WLOG_FILEAPPENDER_OUTPUT_FILE_NAME"] = "client.log"
    e["WLOG_FILTER"] = "com.naru.frameack:INFO"
    e.update(env)
    js = os.path.join(d, "result.json")
    for old in (js, os.path.join(d, "client.log")):
        if os.path.exists(old):
            os.remove(old)
    cmd = ["/usr/bin/time", "-l", CLIENT, "--seconds", str(secs), "--log", "3", "--json", js,
           "--timeline", os.path.join(d, "timeline.csv"), "--size", "1920x1080", "--warmup", "3",
           *extra, "--", f"/v:127.0.0.1:{bench.RPORT}", *rdp]
    open(os.path.join(d, "cmd.txt"), "w").write(" ".join(cmd) + "\n")
    r = subprocess.run(cmd, stdout=open(os.path.join(d, "client.out"), "w"),
                       stderr=open(os.path.join(d, "client.err"), "w"), env=e, timeout=secs + 90)
    res = json.load(open(js)) if os.path.exists(js) else {}
    res["exit"] = r.returncode
    rss = None
    for line in open(os.path.join(d, "client.err"), errors="replace"):
        if "maximum resident set size" in line:
            rss = int(line.split()[0])
    res["rss_mb"] = round(rss / 1048576, 1) if rss else None
    sw, last = 0, ""
    try:
        for line in open(os.path.join(d, "client.log"), errors="replace"):
            if "com.naru.frameack" in line and ("suspending:" in line or "leaving suspend" in line or "(policy suspend)" in line):
                sw += 1
                last = line.split("] - ", 1)[-1].strip()[:140]
    except FileNotFoundError:
        pass
    res["fa_events"], res["fa_last"] = sw, last
    return res


def main():
    sets = os.environ.get("SET", "rtt").split(",")
    if sets == ["all"]:
        sets = ["rtt", "bw", "loss", "slow", "drift", "udp"]
    only = os.environ.get("ONLY")
    for set_ in sets:
        cs = cells(set_)
        if only:
            cs = [c for c in cs if any(o in c[0] for o in only.split(","))]
        outp = os.path.join(bench.OUT, set_ + ".json")
        out = json.load(open(outp)) if os.path.exists(outp) and os.environ.get("APPEND") else {}
        by_content = {}
        for c in cs:
            by_content.setdefault((c[1], c[4]), []).append(c)
        for (content, tr), group in by_content.items():
            d0 = os.path.join(bench.RAW, set_, content + ("-udp" if tr == U else ""))
            # small: the low-latency software encoder (keeps 60 fps); full / bar: the hardware
            # encoder, because the software one drops frames under load and AVC444 then corrupts
            # the picture - the burned-in timestamp row freezes and the latency reading is void
            bench.VT_OPTS = [] if content == "small" else ["--vt-pipelined"]
            srv = bench.start_server(d0, opts=["--codec", "all", "--fps", "60", "--motion", content,
                                               "--size", "1920x1080", "--log", "DEBUG"]
                                     + (["--udp"] if tr == U else []))
            try:
                for name, _, pol, cfg, tr_, secs, env in group:
                    d = os.path.join(d0, name)
                    os.makedirs(d, exist_ok=True)
                    bench.log(set_, name)
                    rel = bench.start_relay(d, os.path.join(d, "ctl.json"), cfg=cfg)
                    r = run_client(d, secs, GFX + [tr_], dict(env, NARU_FRAMEACK=pol))
                    bench.stop(rel)
                    try:
                        rs = json.load(open(os.path.join(d, "relay.json")))
                        r["s2c_mb"] = round((rs.get("tcp_s2c_bytes", 0) + rs.get("udp_s2c_bytes", 0)) / 1e6, 2)
                    except Exception:
                        pass
                    r["tl"] = timeline_metrics(os.path.join(d, "timeline.csv"))
                    out[name] = {"policy": pol, "link": cfg, "secs": secs, "r": r}
                    json.dump(out, open(outp, "w"), indent=1)
                    tl = r["tl"]
                    print(f"  {name}: fps {tl.get('fps')} gap p95 {tl.get('gap_p95')} sd {tl.get('gap_sd')} "
                          f"lat {tl.get('lat_p50')}/{tl.get('lat_p95')} drift {tl.get('drift')} "
                          f"stalls {tl.get('stalls')} MB {r.get('s2c_mb')} rss {r.get('rss_mb')} "
                          f"fa {r.get('fa_events')} rtt {r.get('st_rtt_ms')}", flush=True)
            finally:
                bench.stop(srv)
        print_table(set_, out)


def print_table(set_, out):
    lines = [f"### {set_}", "",
             "| cell | policy | fps | gap p50/p95/max ms | gap sd | lat p50/p95/p99 ms | drift ms | stalls >250 ms (s) | s->c MB | RSS MB | switches |",
             "|---|---|---|---|---|---|---|---|---|---|---|"]
    for name, v in out.items():
        r, tl = v["r"], v["r"].get("tl", {})
        cell = name.rsplit("-" + v["policy"], 1)[0]
        lines.append(f"| {cell} | {v['policy']} | {tl.get('fps','-')} | {tl.get('gap_p50','-')}/{tl.get('gap_p95','-')}/{tl.get('gap_max','-')} | "
                     f"{tl.get('gap_sd','-')} | {tl.get('lat_p50','-')}/{tl.get('lat_p95','-')}/{tl.get('lat_p99','-')} | "
                     f"{tl.get('drift','-')} | {tl.get('stalls','-')} ({tl.get('stall_s','-')}) | {r.get('s2c_mb','-')} | "
                     f"{r.get('rss_mb','-')} | {r.get('fa_events','-')} |")
    txt = "\n".join(lines) + "\n"
    open(os.path.join(bench.OUT, set_ + ".md"), "w").write(txt)
    print(txt)


if __name__ == "__main__":
    try:
        main()
    finally:
        for p in list(bench.procs):
            bench.stop(p)
