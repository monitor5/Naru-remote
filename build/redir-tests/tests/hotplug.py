"""Hotplug semantics: /drive:DynamicDrives ("drives plugged in later") and /drive:hotplug,* .
Only announce/remove events are looked at; no I/O on the user's real volumes."""
import os, sys, time, subprocess
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from rd import Rig, kv, S
mode = sys.argv[1]
img = os.path.join(S, "img", "ExFAT.dmg")
arg = {"later": "/drive:DynamicDrives", "all": "/drive:hotplug,*", "both": None}[mode]
with Rig(34610, [arg], os.path.join(S, "logs", "hotplug-" + mode)) as r:
    r.drain(4)
    seen = [0]
    def show(tag):
        new = r.events[seen[0]:]; seen[0] = len(r.events)
        print(tag, [ (kv(l).get("id"), bytes.fromhex(kv(l).get("data","")).decode(errors="replace")) for l in new if "ANNOUNCE\tdrive" in l], [l[3:] for l in new if l.startswith("EV REMOVE")])
    show("at-connect:")
    out = subprocess.run(["hdiutil", "attach"] + (["-nobrowse"] if os.environ.get("NOBROWSE") else []) + [img], capture_output=True, text=True).stdout
    mp = out.strip().split("\t")[-1]
    print("attached at", mp)
    r.drain(5)
    show("after-attach:")
    subprocess.run(["hdiutil", "detach", "-quiet", "-force", mp])
    r.drain(5)
    show("after-detach:")
    print("client alive:", r.cli.poll() is None)
