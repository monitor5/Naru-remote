#!/usr/bin/env python3
"""Markdown tables from build/bench/results.json (written by bench.py). Medians over runs."""
import json, os, re, sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
res = json.load(open(sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "build", "bench", "results.json")))


def m(summary, k, nd=1):
    v = (summary or {}).get(k)
    if not v:
        return "-"
    return f"{v['median']:.{nd}f}"


def rng(summary, k, nd=1):
    v = (summary or {}).get(k)
    if not v:
        return "-"
    return f"{v['median']:.{nd}f} ({v['min']:.{nd}f}-{v['max']:.{nd}f})"


def srv_fps(server):
    """server-side rendered fps and encode+send p50 from the pattern renderer's last stats line"""
    lines = (server or {}).get("render") or []
    if not lines:
        return "-", "-"
    last = lines[-1]
    f = re.search(r"= ([\d.]+) fps rendered", last)
    e = re.search(r"p50 ([\d.]+)", last)
    return (f.group(1) if f else "-"), (e.group(1) if e else "-")


def first(runs, k):
    for r in runs or []:
        if r.get(k) not in (None, ""):
            return r[k]
    return "-"


HDR = ("| config | fps | srv render fps | drop % | lat p50 / p95 / p99 ms | CPU % | CPU ms/frame | "
       "srv enc+send p50 ms | connect ms | 1st frame ms | patch maxdiff | chroma stripes / checker | codec (stats API) | HW dec |")
SEP = "|" + "---|" * 15


def row(name, e):
    s = e.get("summary", {})
    sf, se = srv_fps(e.get("server"))
    runs = e.get("runs", [])
    return (f"| {name} | {m(s,'fps')} | {sf} | {m(s,'drop_pct',2)} | {m(s,'lat_p50')} / {m(s,'lat_p95')} / {m(s,'lat_p99')} | "
            f"{m(s,'cpu_pct')} | {m(s,'cpu_ms_per_frame',2)} | {se} | {m(s,'connect_ms',0)} | {m(s,'first_valid_ms',0)} | "
            f"{m(s,'patch_maxdiff')} | {m(s,'chroma_stripes_ok',2)} / {m(s,'chroma_checker_ok',2)} | "
            f"{first(runs,'st_graphics')} | {first(runs,'st_hw_decode')} | {m(s,'dirty_mpx_per_callback',3)} |")


def table(title, block):
    if block not in res:
        return
    print(f"\n### {title}\n")
    print(HDR)
    print(SEP)
    for name, e in res[block].items():
        if isinstance(e, dict) and "summary" in e:
            print(row(name, e))


table("Codec x resolution (60 fps target, small updates ~1024x256, TCP, server HW encoder)", "codecs")
table("H.264 with the server's low-latency software encoder (60 fps target, small updates, TCP)", "codecs_ll")
table("Codec x resolution, large updates (sweeping bar: ~half the screen per frame, TCP)", "codecs_bar")
table("Full-screen motion (60 fps target, TCP)", "motion")
table("Server frame rate 30 / 60 / 120 (1080p)", "pacing")

for blk, title in (("impair_ll", "Transport and impairment: AVC444 1080p60, server low-latency encoder (keeps up: 60 fps), small updates"),
                   ("impair", "Transport and impairment: AVC444 1080p60, server HW encoder (overloaded: ~42 fps), sweeping bar")):
  if blk not in res:
    continue
  if True:
    print(f"\n### {title}\n")
    print("| case | fps | drop % | lat p50 / p95 / p99 ms | pointer in→display p50 / p95 ms | key p50 ms | lost probes | connect ms | 1st frame ms | relay TCP s→c MB | relay UDP s→c MB | transport (stats API) |")
    print("|" + "---|" * 12)
    for name, e in res[blk].items():
        s = e["summary"]
        runs = e["runs"]
        tcp = sum(r.get("relay_tcp_s2c", 0) for r in runs) / max(1, len(runs)) / 1e6
        udp = sum(r.get("relay_udp_s2c", 0) for r in runs) / max(1, len(runs)) / 1e6
        print(f"| {name} | {m(s,'fps')} | {m(s,'drop_pct',2)} | {m(s,'lat_p50')} / {m(s,'lat_p95')} / {m(s,'lat_p99')} | "
              f"{m(s,'in_p50')} / {m(s,'in_p95')} | {m(s,'key_p50')} | {m(s,'in_lost',0)} | {m(s,'connect_ms',0)} | "
              f"{m(s,'first_valid_ms',0)} | {tcp:.2f} | {udp:.2f} | {first(runs,'st_transport')} |")

if "resize" in res:
    print("\n### Dynamic resize (Display Control)\n")
    print("| case | desktop resized after ms | first new-size frame after ms | fps | invalid |")
    print("|---|---|---|---|---|")
    for name, e in res["resize"].items():
        s = e["summary"]
        print(f"| {name} | {rng(s,'resize_desktop_ms')} | {rng(s,'resize_first_ms')} | {m(s,'fps')} | {m(s,'invalid',0)} |")

for blk in ("reconnect",):
    if blk in res:
        print(f"\n### {blk}\n")
        print("| run | reconnects | largest frame gap s | gap from / to s | states | disconnect |")
        print("|---|---|---|---|---|---|")
        for i, r in enumerate(res[blk]["runs"]):
            t = r.get("timeline_summary") or {}
            st = " ".join(f"{a}:{b}" for a, b in t.get("states", []))
            print(f"| {i} | {r.get('reconnects')} | {t.get('largest_gap_s')} | {t.get('gap_from_s')} / {t.get('gap_to_s')} | {st} | {r.get('disconnect','')} |")
