"""audin (microphone) and rdpecam (camera enumeration) negotiation. Microphone samples are only
counted, never stored. The camera is only enumerated (no stream is opened)."""
import os, sys, time
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests"))
import rd
rd.SERVER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "avserver")
from rd import Rig, S
label = sys.argv[1]
args = sys.argv[2:]
os.environ["AV_AUDIN"] = "1" if "/microphone:sys:mac" in args or os.environ.get("FORCE_AUDIN") else ""
os.environ["AV_CAM"] = "1" if "/dvc:rdpecam" in args or os.environ.get("FORCE_CAM") else ""
env = {"WLOG_FILTER": "com.freerdp.channels.audin.client:DEBUG,com.freerdp.channels.audin.client.mac:DEBUG,com.freerdp.channels.rdpecam.client:DEBUG,com.freerdp.channels.rdpecam.client.mac:DEBUG"}
t0 = time.time()
with Rig(int(os.environ.get("PORT", "34623")), args, os.path.join(S, "logs", label), env=env) as r:
    print("connected after %.2fs" % (time.time() - t0))
    r.drain(6)
    for l in r.events:
        if any(k in l for k in ("AUDIN", "CAM", "DRDYNVC")): print(l)
    print(r.cmd("audinstats"))
    r.drain(2)
    print(r.cmd("audinstats"))
    print("client alive:", r.cli.poll() is None)
