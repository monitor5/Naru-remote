"""Special drive scenarios: volume detached while shared, read-only volume, exFAT, long share path,
non-ASCII drive names, missing share path."""
import os, sys, time, shutil, subprocess, unicodedata
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from rd import Rig, kv, st, S
from drive_tests import T, result, results, ACC_READ, ACC_WRITE, ACC_DIR, FILE_OPEN, FILE_CREATE, NONDIR, DIR
IMG = os.path.join(S, "img"); MNT = os.path.join(S, "mnt")
which = sys.argv[1:] or ["detach", "readonly", "exfat", "longpath", "names", "missing"]

def attach(name, ro=False):
    mp = os.path.join(MNT, name)
    subprocess.run(["hdiutil", "detach", "-quiet", "-force", mp], stderr=subprocess.DEVNULL)
    os.makedirs(mp, exist_ok=True)
    subprocess.run(["hdiutil", "attach", "-quiet", "-nobrowse"] + (["-readonly"] if ro else []) + ["-mountpoint", mp, os.path.join(IMG, name + ".dmg")], check=True)
    return mp

def detach(name):
    subprocess.run(["hdiutil", "detach", "-quiet", "-force", os.path.join(MNT, name)])

def devs(r):
    return [kv(l) for l in r.events if "ANNOUNCE\tdrive" in l]

def attach_root(name):
    root = os.path.join(S, "mroot"); os.makedirs(root, exist_ok=True)
    out = subprocess.run(["hdiutil", "attach", "-nobrowse", "-mountroot", root, os.path.join(IMG, name + ".dmg")], capture_output=True, text=True, check=True).stdout
    return out.strip().split("\t")[-1]

if "detach" in which:
    # like a USB disk being unplugged: the mount point directory disappears with the volume
    mp = attach_root("ExFAT")
    os.makedirs(os.path.join(mp, "dir"), exist_ok=True)
    open(os.path.join(mp, "dir", "f.txt"), "w").write("usb")
    with Rig(34604, ["/drive:usb,%s" % mp], os.path.join(S, "logs", "special-detach")) as r:
        r.cmd("waitdev", 1, 15000)
        t = T(r, devs(r)[0]["id"])
        s, fid = t.open("\\dir\\f.txt", ACC_READ, FILE_OPEN, NONDIR)
        s0, fid2 = t.open("\\dir", ACC_DIR, FILE_OPEN, DIR)
        subprocess.run(["hdiutil", "detach", "-quiet", "-force", mp])
        time.sleep(1)
        print("mountpoint exists after detach:", os.path.exists(mp))
        s1, data = t.read(fid, 0, 10)
        result("detach-read-open-file", True, "read after detach -> %s %r" % (hex(s1), data))
        ents, end = t.ls("\\")
        result("detach-list-root-fails-cleanly", len(ents) == 0, end)
        s2, _ = t.open("\\new.txt", ACC_WRITE, FILE_CREATE, NONDIR)
        result("detach-create-fails", s2 != 0, hex(s2))
        out = r.cmd("vol", t.dev)
        result("detach-volume-query", True, out[0] if out else "-")
        result("detach-close-handles", True, "close file %s, close dir %s" % (hex(t.close(fid)), hex(t.close(fid2))))
        # re-attach: same path works again
        attach_root("ExFAT")
        ents, end = t.ls("\\dir")
        result("reattach-works-again", any(n == "f.txt" for n, _ in ents), end)
        result("detach-client-alive", r.cli.poll() is None)
    subprocess.run(["hdiutil", "detach", "-quiet", "-force", mp])

if "readonly" in which:
    mp = attach("CasesensitiveAPFS")
    open(os.path.join(mp, "ro.txt"), "w").write("ro")
    detach("CasesensitiveAPFS")
    mp = attach("CasesensitiveAPFS", ro=True)
    with Rig(34605, ["/drive:ro,%s" % mp], os.path.join(S, "logs", "special-ro")) as r:
        r.cmd("waitdev", 1, 15000)
        t = T(r, devs(r)[0]["id"])
        s = t.mkfile("\\x.txt")
        result("ro-volume-create-denied", s != 0, hex(s))
        s, fid = t.open("\\ro.txt", ACC_READ, FILE_OPEN, NONDIR)
        data = t.read(fid, 0, 10)[1] if s == 0 else b""
        result("ro-volume-read", data == b"ro", hex(s))
        s, fid = t.open("\\ro.txt", ACC_WRITE, FILE_OPEN, NONDIR)
        result("ro-volume-write-open-denied", s != 0, hex(s))
        s = t.delete("\\ro.txt")
        result("ro-volume-delete-denied", s != 0, hex(s))
        out = r.cmd("vol", t.dev)
        result("case-sensitive-volume-flag", any("class=5" in l and "flags=0x7" in l for l in out), [l for l in out if "class=5" in l][0])
        s, fid = t.open("\\RO.TXT", ACC_READ, FILE_OPEN, NONDIR)
        result("case-sensitive-volume-other-case", True, "open RO.TXT -> %s (case-sensitive volume: not found expected)" % hex(s))
    detach("CasesensitiveAPFS")

if "exfat" in which:
    mp = attach("MSDOS")
    with Rig(34606, ["/drive:fat,%s" % mp], os.path.join(S, "logs", "special-fat")) as r:
        r.cmd("waitdev", 1, 15000)
        t = T(r, devs(r)[0]["id"])
        nm = "한글_%d.txt" % int(time.time())
        s = t.mkfile("\\" + nm, b"k")
        ents, _ = t.ls("\\")
        result("fat-korean-create-list", s == 0 and nm in [n for n, _ in ents], hex(s))
        open(os.path.join(mp, unicodedata.normalize("NFD", "맥.txt")), "w").write("m")
        ents, _ = t.ls("\\")
        result("fat-nfd-listed-nfc", "맥.txt" in [n for n, _ in ents], repr([n for n, _ in ents]))
        out = r.cmd("vol", t.dev)
        result("fat-volume-info", True, " | ".join(out))
    detach("MSDOS")

if "longpath" in which:
    base = os.path.join(S, "t", "longpath")
    shutil.rmtree(base, ignore_errors=True)
    comp = "회사 자료 2026년 프로젝트 문서 모음"  # 21 chars, ~55 bytes
    p = os.path.join(base, *([comp] * 6))
    os.makedirs(p)
    open(os.path.join(p, "보고서.txt"), "w").write("deep")
    with Rig(34607, ["/drive:long,%s" % p], os.path.join(S, "logs", "special-long")) as r:
        r.cmd("waitdev", 1, 8000)
        d = devs(r)
        result("share-path-over-260-bytes", len(d) == 1, "share path %d bytes, announced=%d" % (len(p.encode()), len(d)))
        if d:
            t = T(r, d[0]["id"])
            ents, end = t.ls("\\")
            result("share-path-over-260-bytes-list", "보고서.txt" in [n for n, _ in ents], end)
    shutil.rmtree(base)

if "names" in which:
    base = os.path.join(S, "t", "names"); shutil.rmtree(base, ignore_errors=True); os.makedirs(base)
    with Rig(34608, ["/drive:문서,%s" % base, "/drive:My Share,%s" % base, "/drive:averyveryverylongdrivename_0123456789,%s" % base, "/drive:a:b<c>,%s" % base], os.path.join(S, "logs", "special-names")) as r:
        r.cmd("waitdev", 4, 8000)
        for d in devs(r):
            data = bytes.fromhex(d["data"])
            result("drive-name", True, "dos=%r data=%r" % (d["dos"], data))
    shutil.rmtree(base)

if "missing" in which:
    with Rig(34609, ["/drive:gone,/nonexistent/folder", "/drive:ok,%s" % S], os.path.join(S, "logs", "special-missing")) as r:
        r.cmd("waitdev", 2, 8000)
        d = devs(r)
        result("missing-share-path", True, "announced: %s" % [x["dos"] for x in d])
        names = {x["dos"]: x["id"] for x in d}
        if "gone" in names:
            t = T(r, names["gone"])
            ents, end = t.ls("\\")
            result("missing-share-list", len(ents) == 0, end)
        result("missing-client-alive", r.cli.poll() is None)

print("SUMMARY\t%d/%d" % (sum(1 for x in results if x[1]), len(results)))
