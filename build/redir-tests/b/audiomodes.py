"""What each Naru audio option tells the server (client info flags, rdpsnd channel, formats)."""
import os, sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests"))
import rd
rd.SERVER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "avserver")
from rd import Rig, S
modes = {"local": ["/sound:sys:mac", "/audio-mode:redirect"], "remote": ["/audio-mode:server"], "off": ["/audio-mode:none"]}
port = 34628
for name, a in modes.items():
    for extra in ([], ["/printer"]):
        with Rig(port, a + extra, os.path.join(S, "logs", "mode-%s%s" % (name, "-rdpdr" if extra else ""))) as r:
            r.drain(2.5)
            info = [l[3:] for l in r.events if "CLIENT-INFO" in l or "SND\t" in l or "SND-ACTIVATED" in l]
            print("%-6s %-9s %s" % (name, "+printer" if extra else "", " | ".join(info)))
        port += 1
