#!/usr/bin/env python3
"""Naru test-bench driver: runs the measurement matrix against scripts/test-gfx-server.sh with
build/bench/bin/naru-bench and writes raw logs + build/bench/results.json + results.md.

Usage: bench.py [--runs N] [--only exp1,exp2] [--quick]
Experiments: codecs, ident, pacing, ceiling, udp_setup, udp_proof, udp_pacing, udp_death, resize, nla
"""
import argparse, json, os, signal, socket, statistics, subprocess, sys, time

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
SERVER = os.path.join(ROOT, "scripts", "test-gfx-server.sh")
# NARU_BENCH_CLIENT / NARU_BENCH_OUT select another client build and results dir (A/B runs)
CLIENT = os.environ.get("NARU_BENCH_CLIENT", os.path.join(ROOT, "build", "bench", "bin", "naru-bench"))
RELAY = os.path.join(ROOT, "scripts", "bench", "relay.py")
OUT = os.environ.get("NARU_BENCH_OUT", os.path.join(ROOT, "build", "bench"))
RAW = os.path.join(OUT, "raw")
CONFIG = os.path.join(OUT, "config")
# the app's own default graphics options (Sources/NaruModel/ConnectionArguments.swift, codec auto)
APP_GFX = ["/bpp:32", "/gfx:AVC444:on,AVC420:on,progressive:on,RFX:on", "/network:auto"]
# ports: NARU_BENCH_PORT (server), +1 (relay). Default 34320 keeps clear of other test servers.
SPORT = int(os.environ.get("NARU_BENCH_PORT", "34320"))
RPORT = SPORT + 1
# The server's H.264 encoder: VideoToolbox hardware in its default (pipelined) mode. The test
# server's own default, FREERDP_VT_LOW_LATENCY=1, gets a *software* encoder that drops frames when
# it falls behind; with AVC444 that corrupts the picture for the rest of the session (see
# build/handoff/bench.md). NARU_BENCH_VT=lowlatency restores it.
VT_OPTS = [] if os.environ.get("NARU_BENCH_VT") == "lowlatency" else ["--vt-pipelined"]
SIZES = os.environ.get("NARU_BENCH_SIZES", "1920x1080,2560x1440,3840x2160").split(",")
CODECS = ["avc444", "avc420", "progressive", "rfx", "legacy"]

procs = []


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


def wait_port(port, timeout=20):
    end = time.time() + timeout
    while time.time() < end:
        try:
            with socket.create_connection(("127.0.0.1", port), 0.2):
                return True
        except OSError:
            time.sleep(0.1)
    return False


def start_server(d, port=SPORT, opts=(), env=None):
    os.makedirs(d, exist_ok=True)
    e = dict(os.environ)
    if env:
        e.update(env)
    p = subprocess.Popen([SERVER, str(port), "--logfile", os.path.join(d, "server.log"), *VT_OPTS, *opts],
                         stdout=open(os.path.join(d, "server.out"), "w"), stderr=subprocess.STDOUT,
                         env=e, start_new_session=True)
    procs.append(p)
    if not wait_port(port):
        raise RuntimeError("server did not start: " + d)
    time.sleep(0.3)
    return p


def stop(p):
    if p and p.poll() is None:
        p.terminate()
        try:
            p.wait(5)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()
    if p in procs:
        procs.remove(p)


def start_relay(d, ctl, port=RPORT, target=SPORT, cfg=None):
    with open(ctl, "w") as f:
        json.dump(cfg or {"udp_drop": False, "udp_loss": 0.0, "udp_delay_ms": 0, "tcp_delay_ms": 0}, f)
    p = subprocess.Popen([sys.executable, RELAY, str(port), str(target), ctl, os.path.join(d, "relay.json")],
                         stdout=open(os.path.join(d, "relay.out"), "w"), stderr=subprocess.STDOUT,
                         start_new_session=True)
    procs.append(p)
    wait_port(port)
    return p


def set_relay(ctl, **kw):
    with open(ctl) as f:
        c = json.load(f)
    c.update(kw)
    with open(ctl + ".tmp", "w") as f:
        json.dump(c, f)
    os.replace(ctl + ".tmp", ctl)


def run_client(d, port, seconds, rdp, extra=(), env=None, debug=False, timeout_pad=40):
    os.makedirs(d, exist_ok=True)
    e = dict(os.environ)
    e["NARU_BENCH_CONFIG"] = CONFIG
    # FreeRDP's own log to a file, flushed per line
    e["WLOG_APPENDER"] = "FILE"
    e["WLOG_FILEAPPENDER_OUTPUT_FILE_PATH"] = d
    e["WLOG_FILEAPPENDER_OUTPUT_FILE_NAME"] = "client.log"
    if debug:
        e["WLOG_FILTER"] = "com.freerdp.codec:DEBUG,com.freerdp.channels.rdpgfx.client:DEBUG"
    if env:
        e.update(env)
    js = os.path.join(d, "result.json")
    if os.path.exists(js):
        os.remove(js)
    cmd = [CLIENT, "--seconds", str(seconds), "--log", "4" if debug else "3", "--json", js,
           "--png", os.path.join(d, "last.png"), "--timeline", os.path.join(d, "timeline.csv"),
           *extra, "--", f"/v:127.0.0.1:{port}", *rdp]
    with open(os.path.join(d, "cmd.txt"), "w") as f:
        f.write(" ".join(cmd) + "\n")
    t = time.time()
    r = subprocess.run(cmd, stdout=open(os.path.join(d, "client.out"), "w"),
                       stderr=open(os.path.join(d, "client.err"), "w"), env=e,
                       timeout=seconds + timeout_pad)
    res = {}
    if os.path.exists(js):
        with open(js) as f:
            res = json.load(f)
    res["exit"] = r.returncode
    res["wall_s"] = round(time.time() - t, 2)
    if r.returncode < 0 or r.returncode > 1:
        log("  client exit", r.returncode, d)
    return res


def server_stats(d):
    """the pattern renderer's 5 s lines and the GFX flow-control lines"""
    out = {"render": [], "flow": []}
    try:
        for line in open(os.path.join(d, "server.log"), errors="replace"):
            if "stats:" in line and "sample_shadow_thread" in line:
                out["render"].append(line.split("] - ", 1)[-1].strip())
            if "frames in flight" in line:
                out["flow"].append(line.split("] - ", 1)[-1].strip())
    except FileNotFoundError:
        pass
    return out


def agg(runs, key):
    v = [r[key] for r in runs if isinstance(r.get(key), (int, float)) and r.get(key, -1) >= 0]
    if not v:
        return None
    return {"median": round(statistics.median(v), 2), "min": round(min(v), 2), "max": round(max(v), 2), "n": len(v)}


KEYS = ["dirty_mpx_per_callback", "connect_ms", "first_frame_ms", "first_valid_ms", "in_n", "key_n", "in_lost", "invalid", "fps", "server_rendered_fps", "drop_pct", "drops", "dup_callbacks",
        "reorders", "ia_p50", "ia_p95", "ia_p99", "ia_max", "lat_p50", "lat_p95", "lat_p99", "lat_max",
        "cpu_pct", "cpu_ms_per_frame", "engine_cpu_ms_per_frame", "in_p50", "in_p95", "key_p50", "patch_maxdiff", "chroma_stripes_ok",
        "chroma_checker_ok", "mirror_diff", "resize_desktop_ms", "resize_first_ms", "reconnects"]


def summarize(runs):
    return {k: agg(runs, k) for k in KEYS if agg(runs, k) is not None}


results = {}


def save():
    with open(os.path.join(OUT, "results.json"), "w") as f:
        json.dump(results, f, indent=1)


# ----------------------------------------------------------------------------------------------
def exp_codecs(N):
    """codec x size: correctness + client CPU per frame, 60 fps target, TCP.
    NARU_BENCH_MOTION (default small; bar = ~half the screen re-encoded per frame, because the shadow
    server encodes the bounding box of the damage), NARU_BENCH_CODECS (comma list) and NARU_BENCH_VT
    select the variant; the block is stored as codecs[_<motion>][_ll]."""
    motion = os.environ.get("NARU_BENCH_MOTION", "small")
    codecs = os.environ.get("NARU_BENCH_CODECS", ",".join(CODECS)).split(",")
    block = "codecs" + ("" if motion == "small" else "_" + motion) + ("_ll" if not VT_OPTS else "")
    out = results.get(block, {})
    plan = [(c, sz) for sz in SIZES for c in codecs]
    for codec, size in plan:
        name = f"{codec}-{size}"
        d = os.path.join(RAW, block, name)
        log(block, name)
        srv = start_server(d, opts=["--codec", codec, "--size", size, "--fps", "60", "--motion", motion])
        rdp = APP_GFX + ["/multitransport:tcp-only"]
        if codec == "legacy":
            rdp = ["/bpp:32", "-gfx", "/network:auto", "/multitransport:tcp-only"]
        runs = [run_client(os.path.join(d, f"run{i}"), SPORT, 10, rdp, ["--size", size, "--warmup", "3"])
                for i in range(N)]
        stop(srv)
        out[name] = {"codec": codec, "size": size, "motion": motion, "summary": summarize(runs), "runs": runs,
                     "server": server_stats(d)}
        results[block] = out
        save()


def exp_ident(N):
    """one debug-logged run per codec: which codec arrived, which decoder, hardware or not"""
    out = {}
    for codec, size in [(c, "1920x1080") for c in CODECS + ["planar"]] + [("avc444", "3840x2160")]:
        name = f"{codec}-{size}"
        d = os.path.join(RAW, "ident", name)
        log("ident", name)
        srv = start_server(d, opts=["--codec", codec, "--size", size, "--fps", "60"])
        rdp = APP_GFX + ["/multitransport:tcp-only"]
        if codec == "legacy":
            rdp = ["/bpp:32", "-gfx", "/network:auto", "/multitransport:tcp-only"]
        r = run_client(os.path.join(d, "run0"), SPORT, 5, rdp, ["--size", size], debug=True)
        stop(srv)
        log_path = os.path.join(d, "run0", "client.log")
        got, dec, caps = {}, [], []
        try:
            for line in open(log_path, errors="replace"):
                if "Got GFX " in line:
                    c = line.split("Got GFX ", 1)[1].split()[0]
                    got[c] = got.get(c, 0) + 1
                if "Surface Bits" in line or "SurfaceBits" in line or "RemoteFX" in line and "codec" in line.lower():
                    got["legacy:" + line.split("] - ", 1)[-1].strip()[:60]] = got.get("legacy:" + line.split("] - ", 1)[-1].strip()[:60], 0) + 1
                if "VideoToolbox H.264 decoder" in line or "h264" in line.lower() and "backend" in line.lower():
                    dec.append(line.split("] - ", 1)[-1].strip())
                if "RecvCapsConfirmPdu" in line:
                    caps.append(line.split("] - ", 1)[-1].strip())
        except FileNotFoundError:
            pass
        srvlog = os.path.join(d, "server.log")
        legacy = []
        try:
            for line in open(srvlog, errors="replace"):
                if "codec" in line.lower() and ("RemoteFX" in line or "NSC" in line or "surface" in line.lower()):
                    legacy.append(line.split("] - ", 1)[-1].strip())
        except FileNotFoundError:
            pass
        out[name] = {"gfx_codecs": got, "decoder": dec[:3], "caps": caps[:1], "server_lines": legacy[:3],
                     "result": r}
        results["ident"] = out
        save()


def exp_pacing(N):
    """server frame rate 30/60/120: delivered fps, drops, jitter, latency"""
    out = {}
    for codec in ["avc444", "avc420", "progressive"]:
        for fps in [30, 60, 120]:
            name = f"{codec}-1080p-{fps}"
            d = os.path.join(RAW, "pacing", name)
            log("pacing", name)
            srv = start_server(d, opts=["--codec", codec, "--size", "1920x1080", "--fps", str(fps), "--log", "DEBUG"])
            runs = [run_client(os.path.join(d, f"run{i}"), SPORT, 10, APP_GFX + ["/multitransport:tcp-only"],
                               ["--size", "1920x1080", "--warmup", "3", "--input-probe"]) for i in range(N)]
            stop(srv)
            out[name] = {"summary": summarize(runs), "runs": runs, "server": server_stats(d)}
            results["pacing"] = out
            save()


def exp_ceiling(N):
    """where the 120 fps ceiling is: smaller frame, GFX in-flight limit, client frame acks"""
    out = {}
    cases = [
        ("avc420-720p-120", ["--codec", "avc420", "--size", "1280x720", "--fps", "120"], {}, []),
        ("avc420-1080p-120-inflight-unlimited", ["--codec", "avc420", "--size", "1920x1080", "--fps", "120"],
         {"FREERDP_SHADOW_GFX_FRAMES_IN_FLIGHT": "0"}, []),
        ("avc420-1080p-120-client-suspend-acks", ["--codec", "avc420", "--size", "1920x1080", "--fps", "120"], {},
         ["/gfx:AVC444:on,AVC420:on,progressive:on,RFX:on,frame-ack:off"]),
        ("planar-720p-120", ["--codec", "planar", "--size", "1280x720", "--fps", "120"], {}, []),
        ("avc444-1080p-60-fullmotion", ["--codec", "avc444", "--size", "1920x1080", "--fps", "60", "--motion", "full"], {}, []),
        ("avc444-4k-60-fullmotion", ["--codec", "avc444", "--size", "3840x2160", "--fps", "60", "--motion", "full"], {}, []),
    ]
    for name, sopts, senv, cgfx in cases:
        d = os.path.join(RAW, "ceiling", name)
        log("ceiling", name)
        size = sopts[sopts.index("--size") + 1]
        srv = start_server(d, opts=sopts + ["--log", "DEBUG"], env=senv)
        rdp = (cgfx or APP_GFX[1:2])
        rdp = ["/bpp:32"] + rdp + ["/network:auto", "/multitransport:tcp-only"]
        runs = [run_client(os.path.join(d, f"run{i}"), SPORT, 10, rdp, ["--size", size, "--warmup", "3"])
                for i in range(N)]
        stop(srv)
        out[name] = {"summary": summarize(runs), "runs": runs, "server": server_stats(d)}
        results["ceiling"] = out
        save()


def exp_udp_setup(N):
    """connection setup time per multitransport option, direct and through the relay"""
    out = {}
    d0 = os.path.join(RAW, "udp_setup")
    cases = [
        ("udp-direct", "/multitransport:udp", None),
        ("udp-relay", "/multitransport:udp", {"udp_drop": False}),
        ("udp-relay-blackholed", "/multitransport:udp", {"udp_drop": True}),
        ("udp-preferred-relay", "/multitransport:udp-preferred", {"udp_drop": False}),
        ("tcp-only-relay", "/multitransport:tcp-only", {"udp_drop": False}),
        ("no-multitransport-relay", "-multitransport", {"udp_drop": False}),
        ("absent-option-relay", None, {"udp_drop": False}),
        ("absent-option-relay-blackholed", None, {"udp_drop": True}),
    ]
    for srvudp in [True, False]:
        tag = "server-udp" if srvudp else "server-no-udp"
        sd = os.path.join(d0, tag)
        srv = start_server(sd, opts=["--codec", "avc420", "--fps", "30"] + (["--udp"] if srvudp else []))
        for name, opt, relay in cases:
            if not srvudp and name in ("udp-direct", "udp-relay-blackholed", "udp-preferred-relay",
                                       "absent-option-relay-blackholed"):
                continue
            d = os.path.join(sd, name)
            log("udp_setup", tag, name)
            os.makedirs(d, exist_ok=True)
            rel, port = None, SPORT
            if relay is not None:
                rel = start_relay(d, os.path.join(d, "ctl.json"), cfg=dict({"udp_loss": 0.0, "udp_delay_ms": 0,
                                                                              "tcp_delay_ms": 0}, **relay))
                port = RPORT
            rdp = APP_GFX + ([opt] if opt else [])
            runs = [run_client(os.path.join(d, f"run{i}"), port, 6, rdp, ["--size", "1920x1080", "--warmup", "1"])
                    for i in range(N)]
            stop(rel)
            relay_stats = None
            if rel:
                try:
                    relay_stats = json.load(open(os.path.join(d, "relay.json")))
                    relay_stats.pop("timeline", None)
                except Exception:
                    pass
            transport = [grep_transport(os.path.join(d, f"run{i}", "client.log")) for i in range(N)]
            out[f"{tag}/{name}"] = {"summary": summarize(runs), "runs": runs, "relay": relay_stats,
                                    "client_transport_lines": transport[0]}
            results["udp_setup"] = out
            save()
        stop(srv)


def grep_transport(path):
    keys = ["multitransport", "RDP-UDP", "tunnel", "Soft-Sync", "SYN", "UDP"]
    lines = []
    try:
        for line in open(path, errors="replace"):
            if any(k in line for k in keys):
                lines.append(line.split("] - ", 1)[-1].strip()[:200])
    except FileNotFoundError:
        pass
    return lines[:20]


def exp_udp_proof(N):
    """bytes per transport through the relay: udp vs udp-preferred vs tcp-only, full motion"""
    out = {}
    d0 = os.path.join(RAW, "udp_proof")
    srv = start_server(d0, opts=["--codec", "avc444", "--fps", "60", "--motion", "full", "--udp", "--audio"])
    for name, opt in [("udp", "/multitransport:udp"), ("udp-preferred", "/multitransport:udp-preferred"),
                      ("tcp-only", "/multitransport:tcp-only")]:
        d = os.path.join(d0, name)
        log("udp_proof", name)
        os.makedirs(d, exist_ok=True)
        rel = start_relay(d, os.path.join(d, "ctl.json"))
        r = run_client(os.path.join(d, "run0"), RPORT, 10, APP_GFX + [opt, "/sound:sys:fake"],
                       ["--size", "1920x1080", "--warmup", "3"])
        stop(rel)
        rs = json.load(open(os.path.join(d, "relay.json")))
        out[name] = {"result": r, "relay": rs, "client_transport_lines": grep_transport(os.path.join(d, "run0", "client.log"))}
        results["udp_proof"] = out
        save()
    stop(srv)
    out["server_lines"] = grep_transport(os.path.join(d0, "server.log"))
    save()


def exp_udp_pacing(N):
    """frame pacing over UDP vs TCP, clean and impaired (relay), full motion AVC444 1080p60"""
    out = {}
    d0 = os.path.join(RAW, "udp_pacing")
    srv = start_server(d0, opts=["--codec", "avc444", "--fps", "60", "--motion", "full", "--udp"])
    cases = [("udp-clean", "/multitransport:udp", {}),
             ("tcp-clean", "/multitransport:tcp-only", {}),
             ("udp-loss1", "/multitransport:udp", {"udp_loss": 0.01}),
             ("udp-loss5", "/multitransport:udp", {"udp_loss": 0.05}),
             ("udp-delay30", "/multitransport:udp", {"udp_delay_ms": 30}),
             ("tcp-delay30", "/multitransport:tcp-only", {"tcp_delay_ms": 30}),
             ("udp-delay30-loss1", "/multitransport:udp", {"udp_delay_ms": 30, "udp_loss": 0.01})]
    for name, opt, imp in cases:
        d = os.path.join(d0, name)
        log("udp_pacing", name)
        os.makedirs(d, exist_ok=True)
        # the impairment starts once the session is up, so setup is not part of it
        rel = start_relay(d, os.path.join(d, "ctl.json"))
        runs = []
        for i in range(N):
            set_relay(os.path.join(d, "ctl.json"), udp_loss=0.0, udp_delay_ms=0, tcp_delay_ms=0)
            rd = os.path.join(d, f"run{i}")
            p = subprocess.Popen([sys.executable, "-c", f"import time,json,os;time.sleep(1.5);"
                                  f"c=json.load(open('{d}/ctl.json'));c.update({json.dumps(imp)});"
                                  f"open('{d}/ctl.json.tmp','w').write(json.dumps(c));os.replace('{d}/ctl.json.tmp','{d}/ctl.json')"])
            runs.append(run_client(rd, RPORT, 12, APP_GFX + [opt], ["--size", "1920x1080", "--warmup", "4", "--input-probe"]))
            p.wait()
        stop(rel)
        rs = json.load(open(os.path.join(d, "relay.json")))
        rs.pop("timeline", None)
        out[name] = {"summary": summarize(runs), "runs": runs, "relay": rs}
        results["udp_pacing"] = out
        save()
    stop(srv)


def exp_udp_death(N):
    """UDP blackholed mid-session at t=6 s: detection, session survival, reconnect"""
    out = {}
    d0 = os.path.join(RAW, "udp_death")
    srv = start_server(d0, opts=["--codec", "avc444", "--fps", "60", "--udp"])
    for mode, restore in [("drop-stays", None), ("drop-5s-then-restore", 11.0)]:
        runs = []
        for i in range(N):
            d = os.path.join(d0, mode, f"run{i}")
            log("udp_death", mode, i)
            os.makedirs(d, exist_ok=True)
            ctl = os.path.join(d, "ctl.json")
            rel = start_relay(d, ctl)
            script = (f"import time,json,os\nt0=time.time()\ntime.sleep(6.0)\n"
                      f"c=json.load(open('{ctl}'));c['udp_drop']=True;open('{ctl}.tmp','w').write(json.dumps(c));os.replace('{ctl}.tmp','{ctl}')\n"
                      f"open('{d}/drop_at.txt','w').write(str(time.monotonic()))\n")
            if restore:
                script += (f"time.sleep({restore - 6.0})\n"
                           f"c=json.load(open('{ctl}'));c['udp_drop']=False;open('{ctl}.tmp','w').write(json.dumps(c));os.replace('{ctl}.tmp','{ctl}')\n")
            p = subprocess.Popen([sys.executable, "-c", script])
            r = run_client(d, RPORT, 40, APP_GFX + ["/multitransport:udp"], ["--size", "1920x1080", "--warmup", "1"],
                           timeout_pad=60)
            p.wait()
            stop(rel)
            r["timeline_summary"] = death_timeline(os.path.join(d, "timeline.csv"), 6.0)
            r["transport_lines"] = grep_transport(os.path.join(d, "client.log"))[-12:]
            runs.append(r)
        out[mode] = {"runs": runs}
        results["udp_death"] = out
        save()
    stop(srv)


def death_timeline(path, drop_at):
    """from the client timeline: last frame before the gap, state changes, first frame after"""
    frames, states = [], []
    try:
        for line in open(path):
            p = line.strip().split(",")
            if len(p) < 3 or p[0] == "t_s":
                continue
            t = float(p[0])
            if p[1] == "frame":
                frames.append(t)
            elif p[1] == "state":
                states.append((round(t, 3), p[2]))
    except FileNotFoundError:
        return None
    # the client clock starts at connect; the drop is ~6 s after the relay start, which is
    # ~0.1-0.3 s before the client starts: use the largest frame gap after 5 s instead
    gaps = [(frames[i] - frames[i - 1], frames[i - 1], frames[i]) for i in range(1, len(frames)) if frames[i - 1] > 4.5]
    big = max(gaps) if gaps else None
    return {"frames": len(frames), "largest_gap_s": round(big[0], 3) if big else None,
            "gap_from_s": round(big[1], 3) if big else None, "gap_to_s": round(big[2], 3) if big else None,
            "last_frame_s": round(frames[-1], 3) if frames else None, "states": states}


def exp_resize(N):
    """Display Control resize at t=4 s. The server is restarted for every run: the shadow server
    keeps the resized surface for the next connection, so a reused server starts at the new size."""
    out = {}
    for codec, frm, to in [("avc444", "1920x1080", "1600x900"), ("avc444", "1920x1080", "2560x1440"),
                           ("avc444", "1920x1080", "3840x2160"), ("avc444", "3840x2160", "1920x1080"),
                           ("progressive", "1920x1080", "1600x900"), ("legacy", "1920x1080", "1600x900")]:
        name = f"{codec}-{frm}-to-{to}"
        d = os.path.join(RAW, "resize", name)
        log("resize", name)
        rdp = APP_GFX + ["/multitransport:tcp-only", "+dynamic-resolution"]
        if codec == "legacy":
            rdp = ["/bpp:32", "-gfx", "/network:auto", "/multitransport:tcp-only", "+dynamic-resolution"]
        runs = []
        for i in range(N):
            srv = start_server(os.path.join(d, f"srv{i}"), opts=["--codec", codec, "--size", frm, "--fps", "60",
                                                                  "--motion", "small"])
            runs.append(run_client(os.path.join(d, f"run{i}"), SPORT, 8, rdp,
                                   ["--size", frm, "--resize", to, "--resize-at", "4", "--warmup", "1"]))
            stop(srv)
        out[name] = {"summary": summarize(runs), "runs": runs}
        results["resize"] = out
        save()


def exp_nla(N):
    """NLA (NTLM) against the SAM file, with the app's OpenSSL"""
    out = {}
    d = os.path.join(RAW, "nla")
    srv = start_server(d, opts=["--codec", "avc420", "--fps", "30", "--nla"])
    good = [run_client(os.path.join(d, f"good{i}"), SPORT, 4, APP_GFX + ["/multitransport:tcp-only", "/sec:nla"],
                       ["--user", "bench", "--password", "bench", "--warmup", "1"]) for i in range(N)]
    bad = run_client(os.path.join(d, "bad"), SPORT, 4, APP_GFX + ["/multitransport:tcp-only", "/sec:nla"],
                     ["--user", "bench", "--password", "wrong", "--warmup", "1"])
    stop(srv)
    out = {"good": summarize(good), "good_runs": good, "bad": bad}
    results["nla"] = out
    save()


def exp_motion(N):
    """full-screen motion (whole background animates every frame): encoder/decoder stress"""
    out = {}
    codecs = os.environ.get("NARU_BENCH_CODECS", "avc444,avc420,progressive").split(",")
    fps = os.environ.get("NARU_BENCH_FPS", "60")
    for size in SIZES:
        for codec in codecs:
            name = f"{codec}-{size}-full" + ("" if fps == "60" else f"-{fps}")
            d = os.path.join(RAW, "motion", name)
            log("motion", name)
            srv = start_server(d, opts=["--codec", codec, "--size", size, "--fps", fps, "--motion", "full"])
            runs = [run_client(os.path.join(d, f"run{i}"), SPORT, 10, APP_GFX + ["/multitransport:tcp-only"],
                               ["--size", size, "--warmup", "3"]) for i in range(N)]
            stop(srv)
            out[name] = {"codec": codec, "size": size, "summary": summarize(runs), "runs": runs,
                         "server": server_stats(d)}
            results["motion"] = out
            save()


def exp_impair(N):
    """TCP vs UDP transport through the relay: clean, 20 / 50 ms RTT, 1 % datagram loss.
    The relay cannot lose TCP segments (it is a byte-stream proxy), so loss is UDP only."""
    block = "impair" + ("" if VT_OPTS else "_ll")
    out = {}
    d0 = os.path.join(RAW, block)
    srv = start_server(d0, opts=["--codec", "avc444", "--fps", "60", "--udp"]
                       + ([] if VT_OPTS else ["--motion", "small"]))
    cases = [("tcp-clean", "/multitransport:tcp-only", {}),
             ("tcp-rtt20", "/multitransport:tcp-only", {"tcp_delay_ms": 10}),
             ("tcp-rtt50", "/multitransport:tcp-only", {"tcp_delay_ms": 25}),
             ("udp-clean", "/multitransport:udp", {}),
             ("udp-rtt20", "/multitransport:udp", {"udp_delay_ms": 10, "tcp_delay_ms": 10}),
             ("udp-rtt50", "/multitransport:udp", {"udp_delay_ms": 25, "tcp_delay_ms": 25}),
             ("udp-loss1", "/multitransport:udp", {"udp_loss": 0.01}),
             ("udp-rtt50-loss1", "/multitransport:udp", {"udp_delay_ms": 25, "tcp_delay_ms": 25, "udp_loss": 0.01})]
    for name, opt, imp in cases:
        d = os.path.join(d0, name)
        log(block, name)
        os.makedirs(d, exist_ok=True)
        cfg = dict({"udp_drop": False, "udp_loss": 0.0, "udp_delay_ms": 0, "tcp_delay_ms": 0}, **imp)
        runs = []
        for i in range(N):
            # impairment from the start: connect time and time to first frame include it
            os.makedirs(os.path.join(d, f"run{i}"), exist_ok=True)
            rel = start_relay(os.path.join(d, f"run{i}"), os.path.join(d, f"ctl{i}.json"), cfg=cfg)
            r = run_client(os.path.join(d, f"run{i}"), RPORT, 12, APP_GFX + [opt],
                           ["--size", "1920x1080", "--warmup", "3", "--input-probe"])
            stop(rel)
            try:
                rs = json.load(open(os.path.join(d, f"run{i}", "relay.json")))
                r["relay_tcp_s2c"] = rs["tcp_s2c_bytes"]
                r["relay_udp_s2c"] = rs["udp_s2c_bytes"]
                r["relay_udp_dropped"] = rs["udp_dropped"]
            except Exception:
                pass
            runs.append(r)
        out[name] = {"summary": summarize(runs), "runs": runs, "impairment": imp}
        results[block] = out
        save()
    stop(srv)


def exp_reconnect(N):
    """the relay cuts every TCP connection at t~6 s: does auto-reconnect bring the picture back?"""
    out = {}
    d0 = os.path.join(RAW, "reconnect")
    srv = start_server(d0, opts=["--codec", "avc444", "--fps", "60"])
    runs = []
    for i in range(N):
        d = os.path.join(d0, f"run{i}")
        os.makedirs(d, exist_ok=True)
        log("reconnect", i)
        ctl = os.path.join(d, "ctl.json")
        rel = start_relay(d, ctl)
        p = subprocess.Popen([sys.executable, "-c",
                              f"import time,json,os\ntime.sleep(6.0)\nc=json.load(open('{ctl}'));c['tcp_kill']=1;"
                              f"open('{ctl}.tmp','w').write(json.dumps(c));os.replace('{ctl}.tmp','{ctl}')\n"])
        r = run_client(d, RPORT, 25, APP_GFX + ["/multitransport:tcp-only"], ["--size", "1920x1080", "--warmup", "1"],
                       timeout_pad=40)
        p.wait()
        stop(rel)
        r["timeline_summary"] = death_timeline(os.path.join(d, "timeline.csv"), 6.0)
        runs.append(r)
    stop(srv)
    out = {"runs": runs}
    results["reconnect"] = out
    save()


EXPS = {"motion": exp_motion, "impair": exp_impair, "reconnect": exp_reconnect, "ident": exp_ident, "codecs": exp_codecs, "pacing": exp_pacing, "ceiling": exp_ceiling,
        "udp_setup": exp_udp_setup, "udp_proof": exp_udp_proof, "udp_pacing": exp_udp_pacing,
        "udp_death": exp_udp_death, "resize": exp_resize, "nla": exp_nla}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=5)
    ap.add_argument("--only", default="")
    a = ap.parse_args()
    os.makedirs(RAW, exist_ok=True)
    os.makedirs(CONFIG, exist_ok=True)
    global results
    rp = os.path.join(OUT, "results.json")
    if a.only and os.path.exists(rp):
        results = json.load(open(rp))
    names = a.only.split(",") if a.only else list(EXPS)
    try:
        for n in names:
            EXPS[n](a.runs)
    finally:
        for p in list(procs):
            stop(p)
        save()
    log("done:", rp)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *a: sys.exit(1))
    main()
