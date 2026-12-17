import os, sys, time, shutil
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from rd import Rig, kv, S
label = sys.argv[1]
base = os.path.join(S, "t", label); share = os.path.join(base, "share")
shutil.rmtree(base, ignore_errors=True); os.makedirs(share)
src = os.path.join(base, "src1g.bin")
with open(src, "wb") as f:
    chunk = os.urandom(1 << 20)
    for i in range(1024): f.write(chunk)
os.makedirs(os.path.join(share, "many"))
t0 = time.time()
for i in range(10000):
    open(os.path.join(share, "many", "파일_%05d.txt" % i), "w").close()
print("created 10k files in %.1fs" % (time.time() - t0))
with Rig(int(os.environ.get("PORT", "34602")), ["/drive:share,%s" % share], os.path.join(S, "logs", label)) as r:
    r.cmd("waitdev", 1, 15000)
    dev = [kv(l)["id"] for l in r.events if "ANNOUNCE\tdrive" in l][0]
    for depth in (1, 4, 16):
        for chunk in (65536,):
            out = r.cmd("put", dev, "\\up.bin", src, chunk, depth)
            print("PUT depth=%d chunk=%d: %s" % (depth, chunk, out[-1]))
            out = r.cmd("get", dev, "\\up.bin", os.path.join(base, "down.bin"), chunk, depth)
            print("GET depth=%d chunk=%d: %s" % (depth, chunk, out[-1]))
            same = os.path.getsize(os.path.join(base, "down.bin")) == os.path.getsize(src) and open(src,"rb").read(1<<20) == open(os.path.join(base,"down.bin"),"rb").read(1<<20)
            print("  verify-size+head:", same)
            os.unlink(os.path.join(base, "down.bin"))
    # full compare once
    r.cmd("get", dev, "\\up.bin", os.path.join(base, "down.bin"), 65536, 4)
    import hashlib
    h = lambda p: hashlib.sha256(open(p, "rb").read()).hexdigest()
    print("sha256 equal (src/share/download):", h(src) == h(os.path.join(share, "up.bin")) == h(os.path.join(base, "down.bin")))
    for cls in (3, 1, 12):
        out = r.cmd("ls", dev, "\\many", "*", cls, 1)
        print("LIST 10k class=%d: %s" % (cls, out[-1]))
shutil.rmtree(base)
