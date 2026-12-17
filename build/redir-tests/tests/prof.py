import os, sys, time, shutil, subprocess, threading
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from rd import Rig, kv, S
base = os.path.join(S, "t", "prof"); share = os.path.join(base, "share")
shutil.rmtree(base, ignore_errors=True); os.makedirs(os.path.join(share, "many"))
for i in range(10000):
    open(os.path.join(share, "many", "파일_%05d.txt" % i), "w").close()
with Rig(34603, ["/drive:share,%s" % share], os.path.join(S, "logs", "prof")) as r:
    r.cmd("waitdev", 1, 15000)
    dev = [kv(l)["id"] for l in r.events if "ANNOUNCE\tdrive" in l][0]
    p = subprocess.Popen(["sample", str(r.cli.pid), "4", "-file", os.path.join(S, "logs", "prof", "client.sample")], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for i in range(3):
        print(r.cmd("ls", dev, "\\many", "*", 3, 1)[-1])
    p.wait()
    t0=time.time()
    for i in range(300):
        r.cmd("qinfo", dev, 0, 5)
    print("300 trivial IRPs (bad fid): %.3fs" % (time.time()-t0))
shutil.rmtree(base)
