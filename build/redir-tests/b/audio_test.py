"""rdpsnd: format negotiation + a short silent / very quiet playback, wave confirms."""
import os, sys, time
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests"))
os.environ.setdefault("DRIVE_SERVER", os.path.join(os.path.dirname(os.path.abspath(__file__)), "avserver"))
import rd
rd.SERVER = os.environ["DRIVE_SERVER"]
from rd import Rig, S
label = sys.argv[1] if len(sys.argv) > 1 else "audio"
extra = sys.argv[2:] or ["/sound:sys:mac", "/audio-mode:redirect"]
env = {"WLOG_FILTER": "com.freerdp.channels.rdpsnd.client:DEBUG,com.freerdp.channels.rdpsnd.client.mac:DEBUG"}
with Rig(int(os.environ.get("PORT", "34620")), extra, os.path.join(S, "logs", label), env=env) as r:
    r.drain(3)
    for l in r.events:
        if "SND" in l: print(l)
    for amp in (0, 0, int(os.environ.get("AMP", "0"))):
        print(r.cmd("play", 300, amp))
        r.drain(1.5)
    print(r.cmd("sndclose"))
    r.drain(1)
    n0 = len([l for l in r.events if "SND-CONFIRM" in l])
    print("confirms:", n0)
    for l in [l for l in r.events if "SND-CONFIRM" in l][:6]: print(l)
    print("client alive:", r.cli.poll() is None)
