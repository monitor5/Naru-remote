"""rdpsnd across two consecutive client sessions on the same server (fresh connect)."""
import os, sys, time
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests"))
import rd
rd.SERVER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "avserver")
from rd import Rig, S
with Rig(34622, ["/sound:sys:mac", "/audio-mode:redirect"], os.path.join(S, "logs", "audio-reconnect")) as r:
    for n in range(3):
        r.drain(3)
        print("session", n, r.cmd("play", 200, 0))
        r.drain(1.5)
        print("  confirms so far:", len([l for l in r.events if "SND-CONFIRM" in l]),
              "activations:", len([l for l in r.events if "SND-ACTIVATED" in l]))
        if n < 2:
            r.stop_client(); r.drain(1); r.start_client()
    print("client alive:", r.cli.poll() is None)
