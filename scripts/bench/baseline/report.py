#!/usr/bin/env python3
"""Tables from a run.py output directory (docs/refactor/baseline.md explains every column).

  report.py OUTDIR [OUTDIR ...] [--json]     (several directories: their runs are pooled per row)

Per run (times are seconds since the probe started; events are converted with the probe's epoch):
  fps       frames per second over the steady window [first frame + 3 s, last frame]
  gap p50/p95/max   frame arrival gaps (ms) in that window; ">100" = gaps over 100 ms (freezes)
  dec       mean of the per-second engine decode time (stats lines after the first 3)
  cpu       (user + sys) / wall of the whole probe process, incl. connect
  rss, fp   peak resident set / peak memory footprint (MB, /usr/bin/time -l)
  first     ms from the heal event (last event) to the first frame after it
  normal    ms from the heal event until the frame rate is normal again: the first frame after
            which the next 1 s holds 85-115 % of the pre-fault frame rate and no gap over
            max(50, 2 x pre-fault gap p95) ms
  recon     ms from the fault event (first event) to the "reconnecting" state (- = never)
  kept      1 if the session was never "disconnected" before the run's own end
Each cell of the table is the median over repetitions, with [min-max] when they differ.
"""
import glob, json, os, re, statistics as st, sys


def pct(v, p):
    if not v:
        return float("nan")
    s = sorted(v)
    return s[min(len(s) - 1, int(len(s) * p))]


def one(stem):
    log = open(stem + ".log", errors="replace").read()
    r = {}
    try:
        tm = open(stem + ".time").read()
        r["rss"] = int(re.search(r"(\d+)\s+maximum resident set size", tm)[1]) / 1e6
        r["fp"] = int(re.search(r"(\d+)\s+peak memory footprint", tm)[1]) / 1e6
        u = re.search(r"([\d.]+) real\s+([\d.]+) user\s+([\d.]+) sys", tm)
        r["cpu"] = 100 * (float(u[2]) + float(u[3])) / float(u[1])
    except Exception:
        pass
    frames = []
    if os.path.exists(stem + ".frames"):
        frames = [float(x) for x in open(stem + ".frames").read().split()]
    epoch = re.search(r"\] epoch ([\d.]+)", log)
    epoch = float(epoch[1]) if epoch else None
    ev = []
    for line in open(stem + ".events"):
        a, b = line.split(" ", 1)
        if a == "launch":
            continue
        if epoch:
            ev.append(float(a) - epoch)
    dec = [float(x) for x in re.findall(r" dec=([\d.]+)ms", log)][3:]
    r["dec"] = sum(dec) / len(dec) if dec else float("nan")
    states = [(float(t), s) for t, s in re.findall(r"\[\s*([\d.]+)\] state: (\w+)", log)]
    tend = max([t for t, s in states] + [0])
    up = re.search(r"\[\s*([\d.]+)\] time is up", log)
    tup = float(up[1]) if up else tend
    r["kept"] = 0 if any(s == "disconnected" and t < tup - 0.01 for t, s in states) else 1
    r["reconnects"] = sum(1 for t, s in states if s == "reconnecting")
    if not frames:
        r["fps"] = 0
        return r
    w0 = frames[0] + 3
    win = [t for t in frames if t >= w0]
    if len(win) > 1:
        r["fps"] = (len(win) - 1) / (win[-1] - win[0])
        g = [1000 * (b - a) for a, b in zip(win, win[1:])]
        r["p50"], r["p95"], r["max"] = pct(g, 0.5), pct(g, 0.95), max(g)
        r["over100"] = sum(1 for x in g if x > 100)
        r["over50"] = sum(1 for x in g if x > 50)
        r["sd"] = st.pstdev(g)
    if ev:
        fault, heal = ev[0], ev[-1]
        pre = [t for t in frames if frames[0] + 2 <= t <= fault]
        pg = [1000 * (b - a) for a, b in zip(pre, pre[1:])]
        pre_fps = (len(pre) - 1) / (pre[-1] - pre[0]) if len(pre) > 2 else float("nan")
        lim = max(50.0, 2 * pct(pg, 0.95)) if pg else 50.0
        after = [t for t in frames if t > heal]
        r["first"] = 1000 * (after[0] - heal) if after else float("nan")
        r["normal"] = float("nan")
        for i, t in enumerate(after):
            if t + 1.0 > frames[-1]:
                break
            nxt = [x for x in after[i:] if x <= t + 1.0]
            n = len(nxt) - 1
            gaps = [1000 * (b - a) for a, b in zip(nxt, nxt[1:])]
            if 0.85 * pre_fps <= n <= 1.15 * pre_fps and (not gaps or max(gaps) <= lim):
                r["normal"] = 1000 * (t - heal)
                break
        # longest freeze around the event: the largest gap that ends after the fault
        around = [1000 * (b - a) for a, b in zip(frames, frames[1:]) if b >= fault]
        r["freeze"] = max(around) if around else float("nan")
        rc = [t for t, s in states if s == "reconnecting" and t >= fault]
        r["recon"] = 1000 * (rc[0] - fault) if rc else float("nan")
    return r


COLS = [("fps", "fps", "%.1f"), ("p50", "gap p50", "%.1f"), ("p95", "gap p95", "%.1f"), ("max", "gap max", "%.0f"),
        ("over100", ">100ms", "%d"), ("dec", "dec ms", "%.2f"), ("cpu", "CPU %", "%.1f"), ("rss", "RSS MB", "%.0f"),
        ("fp", "footprint MB", "%.0f")]
EVCOLS = [("freeze", "freeze ms", "%.0f"), ("first", "heal->frame ms", "%.0f"), ("normal", "heal->normal ms", "%.0f"),
          ("recon", "fault->reconnecting ms", "%.0f"), ("reconnects", "reconnects", "%d"), ("kept", "kept", "%d")]


def cell(vals, fmt):
    v = [x for x in vals if x == x]
    if not v:
        return "-"
    m = st.median(v)
    s = fmt % m
    lo, hi = fmt % min(v), fmt % max(v)
    if lo != hi:
        s += f" [{lo}–{hi}]"
    if len(v) < len(vals):
        s += f" ({len(vals) - len(v)}×-)"
    return s


def main():
    data = {}
    for f in sorted(f for out in sys.argv[1:] if not out.startswith("--") for f in glob.glob(f"{out}/*/*.log")):
        row = os.path.basename(os.path.dirname(f))
        label, rep = os.path.basename(f)[:-4].rsplit(".", 1)
        data.setdefault(row, {}).setdefault(label, []).append(one(f[:-4]))
    if "--json" in sys.argv:
        print(json.dumps(data, indent=1))
        return
    order = [r for r in __import__("run").ROWS if r in data] if os.path.exists(os.path.join(os.path.dirname(__file__), "run.py")) else sorted(data)
    print("| row | build | n | " + " | ".join(c[1] for c in COLS) + " |")
    print("|---|---|---|" + "---|" * len(COLS))
    for row in order:
        for label, runs in data[row].items():
            print(f"| {row} | {label} | {len(runs)} | " + " | ".join(cell([r.get(k, float('nan')) for r in runs], fmt) for k, _, fmt in COLS) + " |")
    evrows = [r for r in order if any("first" in x for runs in data[r].values() for x in runs)]
    if evrows:
        print()
        print("| row | build | n | " + " | ".join(c[1] for c in EVCOLS) + " |")
        print("|---|---|---|" + "---|" * len(EVCOLS))
        for row in evrows:
            for label, runs in data[row].items():
                print(f"| {row} | {label} | {len(runs)} | " + " | ".join(cell([r.get(k, float('nan')) for r in runs], fmt) for k, _, fmt in EVCOLS) + " |")


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    main()
