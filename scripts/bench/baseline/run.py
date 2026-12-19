#!/usr/bin/env python3
"""Network baseline runner (docs/refactor/baseline.md). No sudo, 127.0.0.1 only.

  run.py OUTDIR LABEL=PROBE [LABEL=PROBE ...] [--reps N] [--rows a,b,c] [--port 35100]

Starts one local test server (two with the "-hb" rows) (scripts/test-gfx-server.sh, 1080p60 AVC420, UDP offered) on PORT
and one relay (scripts/bench/net/relay2.py) on PORT+1, then for every row and repetition runs
each probe once, interleaved (A B A B ...), so slow drift of the machine hits both builds alike.
Each run is naru-probe with --frame-log (one arrival time per frame) under /usr/bin/time -l;
events are written to the relay's control file at fixed times after the probe starts and logged
as wall-clock times (the probe prints its own start as "epoch"). Raw files:
  OUTDIR/<row>/<label>.<rep>.{log,frames,time,events}
report.py turns them into tables. Everything started here is stopped on exit.
"""
import json, os, signal, subprocess, sys, threading, time

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "../../.."))
BASE = 15  # one-way TCP delay under the impaired rows: RTT 30 ms

# name: (seconds, transport, start ctl, [(t, ctl patch)], extra env)
ROWS = {
    "normal":      (12, "tcp", {}, [], {}),
    "rtt50":       (12, "tcp", {"tcp_delay_ms": 25}, [], {}),
    "rtt100":      (12, "tcp", {"tcp_delay_ms": 50}, [], {}),
    "rtt150":      (12, "tcp", {"tcp_delay_ms": 75}, [], {}),
    "jitter20":    (12, "tcp", {"tcp_delay_ms": BASE, "tcp_jitter_ms": 20}, [], {}),
    "jitter40":    (12, "tcp", {"tcp_delay_ms": BASE, "tcp_jitter_ms": 40}, [], {}),
    "jitter80":    (12, "tcp", {"tcp_delay_ms": BASE, "tcp_jitter_ms": 80}, [], {}),
    "stall150":    (12, "tcp", {"tcp_delay_ms": BASE}, [(5.0, {"tcp_stall": True}), (5.15, {"tcp_stall": False})], {}),
    "stall500":    (12, "tcp", {"tcp_delay_ms": BASE}, [(5.0, {"tcp_stall": True}), (5.5, {"tcp_stall": False})], {}),
    "tcploss1":    (12, "tcp", {"tcp_delay_ms": BASE, "tcp_loss": 0.01}, [], {}),
    "tcploss2":    (12, "tcp", {"tcp_delay_ms": BASE, "tcp_loss": 0.02}, [], {}),
    "tcploss5":    (12, "tcp", {"tcp_delay_ms": BASE, "tcp_loss": 0.05}, [], {}),
    "udp":         (12, "udp", {"tcp_delay_ms": BASE, "udp_delay_ms": BASE}, [], {}),
    "udploss1":    (12, "udp", {"tcp_delay_ms": BASE, "udp_delay_ms": BASE, "udp_loss": 0.01}, [], {}),
    "udploss2":    (12, "udp", {"tcp_delay_ms": BASE, "udp_delay_ms": BASE, "udp_loss": 0.02}, [], {}),
    "udploss5":    (12, "udp", {"tcp_delay_ms": BASE, "udp_delay_ms": BASE, "udp_loss": 0.05}, [], {}),
    "cap8mbit":    (12, "tcp", {"tcp_delay_ms": BASE, "rate_kbps": 8000}, [], {}),
    "cap2mbit":    (12, "tcp", {"tcp_delay_ms": BASE, "rate_kbps": 2000}, [], {}),
    "outage3":     (18, "tcp", {"tcp_delay_ms": BASE}, [(5.0, {"tcp_stall": True}), (8.0, {"tcp_stall": False})], {"NARU_LIVENESS": "0"}),
    "outage10":    (25, "tcp", {"tcp_delay_ms": BASE}, [(5.0, {"tcp_stall": True}), (15.0, {"tcp_stall": False})], {"NARU_LIVENESS": "0"}),
    "outage3-lv":  (18, "tcp", {"tcp_delay_ms": BASE}, [(5.0, {"tcp_stall": True}), (8.0, {"tcp_stall": False})], {"NARU_LIVENESS": "1"}),
    "outage10-lv": (25, "tcp", {"tcp_delay_ms": BASE}, [(5.0, {"tcp_stall": True}), (15.0, {"tcp_stall": False})], {"NARU_LIVENESS": "1"}),
    # The pattern server sends no heartbeat and its probes go unanswered while the screen moves, so
    # by design (docs/handoff/liveness.md 3.3) liveness never declares it dead: no reconnect even
    # after 25 s. The "-hb" rows use the liveness test server instead (Tools/harness/liveness:
    # 1280x720 30 fps AVC420, heartbeat every 1 s like Windows), through a second relay.
    "outage25-lv": (40, "tcp", {"tcp_delay_ms": BASE}, [(5.0, {"tcp_stall": True}), (30.0, {"tcp_stall": False})], {"NARU_LIVENESS": "1"}),
    "outage3-hb":     (18, "tcp", {"tcp_delay_ms": BASE}, [(5.0, {"tcp_stall": True}), (8.0, {"tcp_stall": False})], {"NARU_LIVENESS": "0"}, "hb"),
    "outage10-hb":    (25, "tcp", {"tcp_delay_ms": BASE}, [(5.0, {"tcp_stall": True}), (15.0, {"tcp_stall": False})], {"NARU_LIVENESS": "0"}, "hb"),
    "outage3-hb-lv":  (18, "tcp", {"tcp_delay_ms": BASE}, [(5.0, {"tcp_stall": True}), (8.0, {"tcp_stall": False})], {"NARU_LIVENESS": "1"}, "hb"),
    "outage10-hb-lv": (25, "tcp", {"tcp_delay_ms": BASE}, [(5.0, {"tcp_stall": True}), (15.0, {"tcp_stall": False})], {"NARU_LIVENESS": "1"}, "hb"),
}
DEFAULT = list(ROWS)


def write_ctl(path, cfg):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(cfg, f)
    os.replace(tmp, path)


def main():
    args = sys.argv[1:]
    out = args.pop(0)
    reps, rows, port = 3, DEFAULT, 35100
    probes = []
    while args:
        a = args.pop(0)
        if a == "--reps": reps = int(args.pop(0))
        elif a == "--rows": rows = args.pop(0).split(",")
        elif a == "--port": port = int(args.pop(0))
        else:
            k, v = a.split("=", 1)
            probes.append((k, v))
    assert 35100 <= port <= 35198, "baseline ports are 35100-35199"
    os.makedirs(out, exist_ok=True)
    ctl = os.path.join(out, "ctl.json")
    write_ctl(ctl, {})
    procs = []

    def stop(*_):
        for p in procs:
            try:
                os.killpg(p.pid, signal.SIGTERM)
            except Exception:
                pass
        for p in procs:
            try:
                p.wait(5)
            except Exception:
                pass
    signal.signal(signal.SIGTERM, lambda *a: (stop(), sys.exit(1)))
    try:
        srv = subprocess.Popen([f"{ROOT}/scripts/test-gfx-server.sh", str(port), "--codec", "avc420", "--udp"],
                               stdout=open(f"{out}/server.log", "w"), stderr=subprocess.STDOUT, start_new_session=True)
        procs.append(srv)
        relay = subprocess.Popen(["python3", f"{ROOT}/scripts/bench/net/relay2.py", str(port + 1), str(port), ctl,
                                  f"{out}/relay-stats.json"], stdout=open(f"{out}/relay.log", "w"),
                                 stderr=subprocess.STDOUT, start_new_session=True)
        procs.append(relay)
        ctl_hb = os.path.join(out, "ctl-hb.json")
        if any(len(ROWS[r]) > 5 for r in rows):
            hb_bin = f"{ROOT}/build/liveness/srv-build/server/shadow/cli/freerdp-shadow-cli"  # Tools/harness/liveness/build-server.sh
            home = os.path.join(out, "hb-home")
            os.makedirs(home + "/.config", exist_ok=True)
            env = dict(os.environ, HOME=home, XDG_CONFIG_HOME=home + "/.config", FREERDP_VT_LOW_LATENCY="1",
                       SHADOW_PATTERN_SIZE="1280x720", SHADOW_PATTERN_FPS="30", SHADOW_PATTERN_MOTION="small",
                       SHADOW_PATTERN_STATIC="0", SHADOW_HEARTBEAT_PERIOD="1", SHADOW_PATTERN_STATS="0")
            procs.append(subprocess.Popen([hb_bin, f"/port:{port + 2}", "/bind-address:127.0.0.1", "/log-level:WARN",
                                           "+may-interact", "-gfx-avc444", "-gfx-progressive", "-gfx-rfx", "-gfx-planar",
                                           "/codec:h264:rate-control:vbr,h264:bitrate:4000", "-auth", "/sec:tls"],
                                          env=env, cwd=home, stdout=open(f"{out}/server-hb.log", "w"),
                                          stderr=subprocess.STDOUT, start_new_session=True))
            write_ctl(ctl_hb, {})
            procs.append(subprocess.Popen(["python3", f"{ROOT}/scripts/bench/net/relay2.py", str(port + 3), str(port + 2),
                                           ctl_hb, f"{out}/relay-hb-stats.json"], stdout=open(f"{out}/relay-hb.log", "w"),
                                          stderr=subprocess.STDOUT, start_new_session=True))
        for _ in range(100):
            if subprocess.run(["lsof", f"-iTCP:{port}", "-sTCP:LISTEN", "-t"], capture_output=True).stdout:
                break
            time.sleep(0.2)
        time.sleep(1)
        t_suite = time.time()
        for row in rows:
            secs, transport, start, events, env = ROWS[row][:5]
            hb = len(ROWS[row]) > 5
            rctl, rport = (ctl_hb, port + 3) if hb else (ctl, port + 1)
            d = os.path.join(out, row)
            os.makedirs(d, exist_ok=True)
            for rep in range(reps):
                for label, probe in probes:
                    stem = os.path.join(d, f"{label}.{rep}")
                    write_ctl(rctl, dict(start, tcp_stall=False, tcp_jitter_ms=start.get("tcp_jitter_ms", 0),
                                        tcp_loss=start.get("tcp_loss", 0.0), udp_loss=start.get("udp_loss", 0.0),
                                        rate_kbps=start.get("rate_kbps", 0), tcp_delay_ms=start.get("tcp_delay_ms", 0),
                                        udp_delay_ms=start.get("udp_delay_ms", 0)))
                    time.sleep(0.3)
                    mt = "udp" if transport == "udp" else "tcp-only"
                    cmd = ["/usr/bin/time", "-l", "-o", stem + ".time", probe, "--user", "test", "--password", "test",
                           "--seconds", str(secs), "--trust", "--liveness", "--frame-log", stem + ".frames", "--",
                           f"/v:127.0.0.1:{rport}", "/sec:tls", "/gfx:AVC444:on,AVC420:on", "/network:auto",
                           f"/multitransport:{mt}"]
                    e = dict(os.environ, **env)
                    evlog = open(stem + ".events", "w")
                    t0 = time.time()
                    evlog.write(f"launch {t0:.4f}\n")
                    p = subprocess.Popen(cmd, stdout=open(stem + ".log", "w"), stderr=subprocess.STDOUT, env=e)
                    cur = dict(start)

                    def fire():
                        for t, patch in events:
                            dt = t0 + t - time.time()
                            if dt > 0:
                                time.sleep(dt)
                            if p.poll() is not None:
                                return
                            cur.update(patch)
                            write_ctl(rctl, cur)
                            evlog.write(f"{time.time():.4f} {json.dumps(patch)}\n")
                            evlog.flush()
                    th = threading.Thread(target=fire, daemon=True)
                    th.start()
                    try:
                        p.wait(secs + 60)
                    except subprocess.TimeoutExpired:
                        p.kill()
                        p.wait()
                    th.join(1)
                    evlog.close()
                    print(f"{time.time() - t_suite:7.1f}s {row} {label} #{rep} exit={p.returncode}", flush=True)
        print(f"suite done in {time.time() - t_suite:.0f} s", flush=True)
    finally:
        stop()


if __name__ == "__main__":
    main()
