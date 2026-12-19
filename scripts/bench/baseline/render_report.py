#!/usr/bin/env python3
"""Tables from render.sh logs: OUTDIR/{1080,4k}.LABEL.REP.log, one RESULT {json} per interpolation
mode. Cells are the median over repetitions [min-max]. Stage columns are p50 of each run (ms):
  arrival->draw   frame published by MetalRenderer.upload -> draw() entered
  drawable        nextDrawable()                 encode    drawable -> commit
  commit->GPU end command buffer committed -> GPU finished   GPU end->glass  -> presentedTime
  e2e             upload published -> presentedTime (= sum of the above)"""
import glob, json, os, re, statistics as st, sys

out = sys.argv[1]
runs = {}
for f in sorted(glob.glob(f"{out}/*.log")):
    m = re.match(r"(1080|4k)\.(.+)\.(\d+)\.log$", os.path.basename(f))
    if not m:
        continue
    for line in open(f, errors="replace"):
        if line.startswith("RESULT "):
            r = json.loads(line[7:])
            runs.setdefault((m[1], r["mode"], m[2]), []).append(r)


def p50(s):
    try:
        return float(s.split("/")[0])
    except Exception:
        return float("nan")


def cell(v, fmt="%.1f"):
    v = [x for x in v if x == x]
    if not v:
        return "-"
    s = fmt % st.median(v)
    if fmt % min(v) != fmt % max(v):
        s += f" [{fmt % min(v)}–{fmt % max(v)}]"
    return s


cols = [("source fps", lambda r: r["source_fps"]), ("presented fps", lambda r: r["presented_fps"]),
        ("interval p95", lambda r: r["interval_p95"]), ("interval max", lambda r: r["interval_max"]),
        ("e2e p50", lambda r: r["latency_p50"]), ("e2e p95", lambda r: r["latency_p95"]),
        ("arrival->draw", lambda r: p50(r["stages"]["a_arrival_to_draw"])),
        ("drawable", lambda r: p50(r["stages"]["b_nextDrawable"])),
        ("encode", lambda r: p50(r["stages"]["c_encode_commit"])),
        ("commit->GPU end", lambda r: p50(r["stages"]["e_commit_to_gpu_end"])),
        ("GPU end->glass", lambda r: p50(r["stages"]["f_gpu_end_to_glass"])),
        ("CPU %", lambda r: r["cpu_pct"]), ("footprint MB", lambda r: r["footprint_mb"]),
        ("generated shown", lambda r: r.get("interp_shown", 0))]
print("| remote | interp | build | n | " + " | ".join(c for c, _ in cols) + " |")
print("|---|---|---|---|" + "---|" * len(cols))
for key in sorted(runs, key=lambda k: (k[0] != "1080", k[1] != "off", k[2] != "before", k[2])):
    rs = runs[key]
    vals = []
    for c, f in cols:
        try:
            vals.append(cell([f(r) for r in rs], "%.0f" if c in ("footprint MB", "generated shown") else "%.1f"))
        except Exception:
            vals.append("-")
    print(f"| {key[0]} | {key[1]} | {key[2]} | {len(rs)} | " + " | ".join(vals) + " |")
