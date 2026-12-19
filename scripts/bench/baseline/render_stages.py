#!/usr/bin/env python3
"""Stage tables from render_stages.sh: OUTDIR/<run>.<rep>.jsonl (raw PresentTrace rows) and
OUTDIR/<run>.<rep>.log (RESULT lines). Real frames only, interpolation off, first presentation of
each frame. Stages (ms), all on one clock (CACurrentMediaTime):
  A upload entry -> copy start     locks + bounded wait for a back buffer the GPU still reads
  B copy                           dirty-rect copy into the back buffer, publish (= arrival)
  C publish -> draw()              main-queue hop, plus the late-latch timer wait (JIT draws)
  D draw() -> commit               nextDrawable + encode + present/commit
  E commit -> GPU end              the draw's command buffer on the GPU
  F GPU end -> next vsync          to the first display vsync at/after the commit (the vsync
                                   timeline is a second CADisplayLink on the session view)
  G next vsync -> glass            from that vsync to presentedTime (WindowServer latch,
                                   composite, scanout start); also shown in refreshes
  total = presented - upload entry (= A+...+G). The engine's frame callback calls upload()
  synchronously (RDPSession.onFrame), so callback -> upload entry is not a separate stage.
T is the display refresh period: median interval of the recorded vsync timestamps. Shares are of the mean total."""
import glob, json, os, re, statistics as st, sys
from collections import defaultdict

out = sys.argv[1]


def pct(v, p):
    if not v:
        return float("nan")
    s = sorted(v)
    return s[min(len(s) - 1, int(round((len(s) - 1) * p)))]


rows = defaultdict(list)          # run -> list of frame stage dicts
meta = defaultdict(lambda: {"T": [], "hz": set(), "reasons": defaultdict(int), "refr": [],
                            "jit_lead": [], "jit_late": [], "pub_to_due": []})
for f in sorted(glob.glob(f"{out}/*.jsonl")):
    run = re.match(r"(.+)\.(\d+)\.jsonl$", os.path.basename(f))[1]
    allr = [json.loads(l) for l in open(f)]
    vs = sorted(r["vsync"] for r in allr if "vsync" in r and r["label"].endswith(" off"))
    tr = [t for t in allr if "vsync" not in t and t["label"].endswith(" off") and not t["gen"] and t["presented"] > 0]
    dv = [b - a for a, b in zip(vs, vs[1:])]
    hz = tr[0]["hz"] if tr else 60
    T = st.median(dv) if dv else 1 / hz
    meta[run]["T"].append(T); meta[run]["hz"].add(hz)
    meta[run].setdefault("dv", []).extend(dv)
    import bisect
    seen = set()
    for t in sorted(tr, key=lambda t: t["presented"]):
        if t["arrival"] <= 0 or t["arrival"] in seen or t["uploadStart"] <= 0 or t["committed"] <= 0:
            continue
        seen.add(t["arrival"])
        gpu_end = t["gpuEnd"] if t["gpuEnd"] > 0 else t["committed"]
        i = bisect.bisect_left(vs, t["committed"])
        if i >= len(vs) or vs[i] > t["presented"] + 1e-4:
            continue
        latch = vs[i]
        meta[run].setdefault("Gref", []).append(round((t["presented"] - latch) / T, 1))
        reason = "jit" if t["jit"] else ("arrival" if t["onArrival"] else "tick")
        meta[run]["reasons"][reason] += 1
        cg = t["presented"] - t["committed"]
        meta[run]["refr"].append(cg / T)
        if t["jit"] and t["jitDue"] > 0:
            meta[run]["pub_to_due"].append((t["jitDue"] - t["arrival"]) * 1000)
            meta[run]["jit_late"].append((t["drawStart"] - t["jitDue"]) * 1000)
            meta[run]["jit_lead"].append((latch - t["committed"]) * 1000)
        rows[run].append({
            "A upload entry→copy start": t["copyStart"] - t["uploadStart"],
            "B copy (→publish)": t["arrival"] - t["copyStart"],
            "C publish→draw()": t["drawStart"] - t["arrival"],
            "D draw()→commit": t["committed"] - t["drawStart"],
            "E commit→GPU end": gpu_end - t["committed"],
            "F GPU end→next vsync": latch - gpu_end,
            "G next vsync→glass": t["presented"] - latch,
            "total": t["presented"] - t["uploadStart"],
        })

for f in sorted(glob.glob(f"{out}/*.log")):
    if "server" in f:
        continue
    run = re.match(r"(.+)\.(\d+)\.log$", os.path.basename(f))[1]
    for line in open(f, errors="replace"):
        if line.startswith("RESULT "):
            r = json.loads(line[7:])
            meta[run].setdefault("res", []).append(r)

for run in sorted(rows):
    fr, m = rows[run], meta[run]
    T = st.median(m["T"])
    dvm = [x * 1000 for x in m.get("dv", [])]
    print(f"\n### {run}: {len(fr)} frames, display {sorted(m['hz'])} Hz max, vsync interval p5/p50/p95 "
          f"{pct(dvm,.05):.2f}/{pct(dvm,.5):.2f}/{pct(dvm,.95):.2f} ms ({len(dvm)} vsyncs), draws {dict(m['reasons'])}")
    from collections import Counter
    print("G in refreshes: " + " ".join(f"{k}:{v}" for k, v in sorted(Counter(m.get('Gref', [])).items())))
    refr = m["refr"]
    print("commit→glass in refreshes: " + " ".join(
        f"{k}:{sum(1 for x in refr if k - 0.5 < x <= k + 0.5)}" for k in range(1, 6)))
    if m["jit_lead"]:
        print(f"JIT: publish→timer due p50 {pct(m['pub_to_due'],.5):.2f}, timer late p50/p99 "
              f"{pct(m['jit_late'],.5):.2f}/{pct(m['jit_late'],.99):.2f}, commit→next vsync p50 {pct(m['jit_lead'],.5):.2f}")
    res = [r for r in m.get("res", []) if r["mode"] == "off"]
    if res:
        print(f"source fps {st.median([r['source_fps'] for r in res]):.1f}, presented fps "
              f"{st.median([r['presented_fps'] for r in res]):.1f}, harness latency p50 "
              f"{st.median([r['latency_p50'] for r in res]):.1f}, screen {res[0].get('screen')}")
    tot = st.mean([x["total"] for x in fr])
    print("| stage | p50 | p95 | p99 | mean | share |\n|---|---|---|---|---|---|")
    for k in fr[0]:
        v = [x[k] * 1000 for x in fr]
        share = st.mean([x[k] for x in fr]) / tot * 100
        print(f"| {k} | {pct(v,.5):.2f} | {pct(v,.95):.2f} | {pct(v,.99):.2f} | {st.mean(v):.2f} | "
              f"{share:.0f} % |")

print("\n### memory (end of each measured mode; median [min–max] over runs)")
print("| run | interp | n | footprint MB | Metal allocated MB | CPU % | commit→GPU end p50 ms | generated shown |")
print("|---|---|---|---|---|---|---|---|")


def cell(v, fmt="%.0f"):
    v = [x for x in v if x == x]
    if not v:
        return "-"
    s = fmt % st.median(v)
    return s + (f" [{fmt % min(v)}–{fmt % max(v)}]" if fmt % min(v) != fmt % max(v) else "")


for run in sorted(meta):
    by = defaultdict(list)
    for r in meta[run].get("res", []):
        by[r["mode"]].append(r)
    for mode, rs in sorted(by.items(), key=lambda kv: kv[0] != "off"):
        print(f"| {run} | {mode} | {len(rs)} | {cell([r['footprint_mb'] for r in rs])} | "
              f"{cell([r.get('metal_allocated_mb', float('nan')) for r in rs])} | "
              f"{cell([r['cpu_pct'] for r in rs], '%.1f')} | "
              f"{cell([float(r['stages']['e_commit_to_gpu_end'].split('/')[0]) if r['stages']['e_commit_to_gpu_end'] != '-' else float('nan') for r in rs], '%.2f')} | "
              f"{cell([r.get('interp_shown', 0) for r in rs])} |")
