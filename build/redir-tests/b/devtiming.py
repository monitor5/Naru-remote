"""Connect / device-announce timing with /printer and /smartcard (no reader attached)."""
import os, sys, time, re
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests"))
import rd
rd.SERVER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "avserver")
from rd import Rig, S, kv
port = 34627
for cfg in ([], ["/printer"], ["/smartcard"], ["/printer", "/smartcard"]):
    for rep in range(3):
        label = "timing-%s-%d" % ("_".join(a.strip("/") for a in cfg) or "none", rep)
        logdir = os.path.join(S, "logs", label)
        t0 = time.time()
        with Rig(port, cfg, logdir) as r:
            t_conn = time.time() - t0
            t_ann = None
            end = time.time() + 8
            while time.time() < end and cfg:
                r.drain(0.05)
                if any("ANNOUNCE" in l for l in r.events) and (len(cfg) == 1 or any("printer" in l for l in r.events if "ANNOUNCE" in l)):
                    t_ann = time.time() - t0
                    break
            r.drain(0.5)
            cl = open(os.path.join(logdir, "client.log")).read()
            m = re.search(r"\[\s*([0-9.]+)\] state: connected", cl)
            n = len([l for l in r.events if "ANNOUNCE" in l])
            print("%-22s client-connected=%ss server-postconnect=%.2fs first-announce=%s announces=%d alive=%s" % (
                label, m.group(1) if m else "?", t_conn, ("%.2fs" % t_ann) if t_ann else "-", n, r.cli.poll() is None), flush=True)
        port += 1
        if port > 34639: port = 34627
