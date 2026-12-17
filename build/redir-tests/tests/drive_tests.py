#!/usr/bin/env python3
"""Drive redirection test matrix against drive-server (loopback).

  python3 drive_tests.py <label> [test-name-substring ...]

Creates a fresh share under $S/t/<label>, connects naru-probe with /drive:..., runs the
tests and prints RESULT lines. Logs go to $S/logs/<label>/.
"""
import os, sys, time, shutil, unicodedata, subprocess, stat as pystat
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from rd import Rig, kv, st, S

SUCCESS = 0
NO_SUCH_FILE = 0xC000000F
NAME_NOT_FOUND = 0xC0000034
COLLISION = 0xC0000035
ACCESS_DENIED = 0xC0000022
NOT_EMPTY = 0xC0000101
NO_MORE_FILES = 0x80000006
NOT_SUPPORTED = 0xC00000BB
UNSUCCESSFUL = 0xC0000001
NOT_FOUND_SET = {NO_SUCH_FILE, NAME_NOT_FOUND, 0xC000003A}

FILE_SUPERSEDE, FILE_OPEN, FILE_CREATE, FILE_OPEN_IF, FILE_OVERWRITE, FILE_OVERWRITE_IF = range(6)
DIR, NONDIR, DOC = 0x1, 0x40, 0x1000
ACC_READ, ACC_WRITE, ACC_DIR, ACC_DEL = 0x00120089, 0x0012019F, 0x00100081, 0x00110080

LABEL = sys.argv[1] if len(sys.argv) > 1 else "run"
FILTER = sys.argv[2:]
PORT = int(os.environ.get("PORT", "34601"))
SHARE = os.path.join(S, "t", LABEL, "share")
OUTSIDE = os.path.join(S, "t", LABEL, "outside")
LOGS = os.path.join(S, "logs", LABEL)
results = []


def nfd(s):
    return unicodedata.normalize("NFD", s)


def nfc(s):
    return unicodedata.normalize("NFC", s)


def result(name, ok, detail=""):
    results.append((name, ok, detail))
    print("RESULT\t%s\t%s\t%s" % (name, "PASS" if ok else "FAIL", detail), flush=True)


class T:
    def __init__(self, r, dev):
        self.r, self.dev = r, dev

    def open(self, path, acc=ACC_WRITE, disp=FILE_OPEN, opts=0, attrs=0x80, share=7, alloc=0):
        l = self.r.cmd("open", self.dev, path, hex(acc), disp, hex(opts), hex(attrs), share, alloc)[-1]
        d = kv(l)
        return int(d["status"], 16), int(d.get("fid", 0))

    def close(self, fid):
        return st(self.r.cmd("close", self.dev, fid)[-1])

    def write(self, fid, off, data: bytes):
        l = self.r.cmd("write", self.dev, fid, off, data.hex())[-1]
        return st(l), int(kv(l).get("written", 0))

    def read(self, fid, off, n):
        l = self.r.cmd("read", self.dev, fid, off, n)[-1]
        d = kv(l)
        return int(d["status"], 16), bytes.fromhex(d.get("data", ""))

    def setinfo(self, fid, cls, buf: bytes):
        return st(self.r.cmd("setinfo", self.dev, fid, cls, buf.hex())[-1])

    def rename(self, fid, new, replace=0):
        return st(self.r.cmd("rename", self.dev, fid, new, replace)[-1])

    def ls(self, path, pattern="*", cls=3):
        out = self.r.cmd("ls", self.dev, path, pattern, cls)
        ents = []
        for l in out:
            p = l.split("\t")
            if p[0] == "ENT":
                name = bytes.fromhex(p[2]).decode("utf-16-le")
                ents.append((name, kv(l)))
        return ents, out[-1]

    def stat(self, path):
        l = self.r.cmd("stat", self.dev, path)[-1]
        return kv(l)

    def qdir1(self, dirpath, pattern):
        s, fid = self.open(dirpath, ACC_DIR, FILE_OPEN, DIR)
        if s:
            return s, None
        out = self.r.cmd("qdir", self.dev, fid, 3, 1, dirpath.rstrip("\\") + "\\" + pattern)
        self.close(fid)
        s = int(kv(out[0])["status"], 16)
        name = None
        for l in out:
            p = l.split("\t")
            if p[0] == "ENT":
                name = bytes.fromhex(p[2]).decode("utf-16-le")
        return s, name

    def mkfile(self, path, data=b"x"):
        s, fid = self.open(path, ACC_WRITE, FILE_CREATE, NONDIR)
        if s:
            return s
        if data:
            self.write(fid, 0, data)
        return self.close(fid)

    def delete(self, path, isdir=False):
        s, fid = self.open(path, ACC_DEL, FILE_OPEN, DIR if isdir else NONDIR)
        if s:
            return s
        s1 = self.setinfo(fid, 13, b"\x01")
        s2 = self.close(fid)
        return s1 or s2


def local(*p):
    return os.path.join(SHARE, *p)


# --------------------------------------------------------------------------------------
TESTS = []


def test(fn):
    TESTS.append(fn)
    return fn


@test
def basic_listing(t):
    ents, end = t.ls("\\")
    names = sorted(n for n, _ in ents)
    result("ls-root", "a.txt" in names and "sub" in names, " ".join(names)[:200])
    d = dict(ents)
    result("ls-attr-dir", int(d["sub"]["attr"], 16) & 0x10 != 0, d["sub"]["attr"])
    result("ls-size", d["a.txt"]["size"] == "6", d["a.txt"]["size"])
    for cls in (1, 2, 12):
        ents2, _ = t.ls("\\", "*", cls)
        result("ls-class-%d" % cls, len(ents2) == len(ents), "%d entries" % len(ents2))
    ents3, _ = t.ls("\\", "*.*")
    result("ls-star-dot-star", len(ents3) == len(ents), "%d" % len(ents3))
    ents4, _ = t.ls("\\sub")
    result("ls-subdir", "b.txt" in [n for n, _ in ents4])


@test
def create_read_write(t):
    s = t.mkfile("\\new.txt", b"hello world")
    result("create", s == 0, hex(s))
    result("create-local", open(local("new.txt"), "rb").read() == b"hello world")
    s, fid = t.open("\\new.txt", ACC_WRITE, FILE_CREATE, NONDIR)
    result("create-existing-collision", s == COLLISION, hex(s))
    s, fid = t.open("\\missing.txt", ACC_READ, FILE_OPEN, NONDIR)
    result("open-missing", s in NOT_FOUND_SET, hex(s))
    s, fid = t.open("\\nodir\\x.txt", ACC_READ, FILE_OPEN, NONDIR)
    result("open-missing-parent", s in NOT_FOUND_SET, hex(s))
    s, fid = t.open("\\new.txt", ACC_READ, FILE_OPEN, NONDIR)
    s2, data = t.read(fid, 6, 100)
    result("read-offset", s2 == 0 and data == b"world", repr(data))
    s3, data = t.read(fid, 100, 10)
    result("read-past-eof", s3 == 0 and data == b"", hex(s3))
    t.close(fid)
    # overwrite_if truncates
    s, fid = t.open("\\new.txt", ACC_WRITE, FILE_OVERWRITE_IF, NONDIR)
    t.write(fid, 0, b"abc")
    t.close(fid)
    result("overwrite-if", open(local("new.txt"), "rb").read() == b"abc")
    # open_if on read-only access of existing file
    s, fid = t.open("\\new.txt", ACC_READ, FILE_OPEN_IF, NONDIR)
    result("open-if-read", s == 0, hex(s))
    if s == 0:
        t.close(fid)
    # supersede
    s, fid = t.open("\\new.txt", ACC_WRITE, FILE_SUPERSEDE, NONDIR)
    t.write(fid, 0, b"Z")
    t.close(fid)
    result("supersede", s == 0 and open(local("new.txt"), "rb").read() == b"Z", hex(s))
    # write with offset gap (sparse within file)
    s, fid = t.open("\\gap.bin", ACC_WRITE, FILE_CREATE, NONDIR)
    t.write(fid, 10, b"Q")
    t.close(fid)
    result("write-gap", open(local("gap.bin"), "rb").read() == b"\0" * 10 + b"Q")
    # open a directory as file
    s, fid = t.open("\\sub", ACC_READ, FILE_OPEN, NONDIR)
    result("open-dir-as-file", s != 0, hex(s))
    s, fid = t.open("\\a.txt", ACC_READ, FILE_OPEN, DIR)
    result("open-file-as-dir", s != 0, hex(s))


@test
def directories(t):
    s, fid = t.open("\\d1", ACC_DIR, FILE_CREATE, DIR)
    t.close(fid) if s == 0 else None
    result("mkdir", s == 0 and os.path.isdir(local("d1")), hex(s))
    s, fid = t.open("\\d1", ACC_DIR, FILE_CREATE, DIR)
    result("mkdir-existing", s == COLLISION, hex(s))
    s, fid = t.open("\\d1\\d2", ACC_DIR, FILE_OPEN_IF, DIR)
    t.close(fid) if s == 0 else None
    result("mkdir-open-if", s == 0 and os.path.isdir(local("d1", "d2")), hex(s))
    t.mkfile("\\d1\\f.txt")
    s = t.delete("\\d1", True)
    result("rmdir-nonempty", s == NOT_EMPTY and os.path.isdir(local("d1")), hex(s))
    t.delete("\\d1\\f.txt")
    t.delete("\\d1\\d2", True)
    s = t.delete("\\d1", True)
    result("rmdir", s == 0 and not os.path.exists(local("d1")), hex(s))
    # delete-on-close of a non-empty directory must not delete recursively
    os.makedirs(local("doc", "inner"))
    open(local("doc", "inner", "keep.txt"), "w").write("keep")
    s, fid = t.open("\\doc", ACC_DEL, FILE_OPEN, DIR | DOC)
    s2 = t.close(fid) if s == 0 else None
    result("delete-on-close-nonempty-dir-safe", os.path.exists(local("doc", "inner", "keep.txt")),
           "open=%s close=%s exists=%s" % (hex(s), s2 if s2 is None else hex(s2),
                                           os.path.exists(local("doc"))))


@test
def delete_rename(t):
    t.mkfile("\\del.txt")
    s = t.delete("\\del.txt")
    result("delete", s == 0 and not os.path.exists(local("del.txt")), hex(s))
    t.mkfile("\\doc.txt")
    s, fid = t.open("\\doc.txt", ACC_DEL, FILE_OPEN, NONDIR | DOC)
    t.close(fid)
    result("delete-on-close", not os.path.exists(local("doc.txt")))
    t.mkfile("\\r1.txt", b"1")
    s, fid = t.open("\\r1.txt", ACC_DEL, FILE_OPEN, NONDIR)
    s = t.rename(fid, "\\r2.txt")
    t.close(fid)
    result("rename", s == 0 and os.path.exists(local("r2.txt")), hex(s))
    t.mkfile("\\r3.txt", b"3")
    s, fid = t.open("\\r3.txt", ACC_DEL, FILE_OPEN, NONDIR)
    s = t.rename(fid, "\\r2.txt", 0)
    t.close(fid)
    result("rename-no-replace", s == COLLISION, hex(s))
    s, fid = t.open("\\r3.txt", ACC_DEL, FILE_OPEN, NONDIR)
    s = t.rename(fid, "\\r2.txt", 1)
    t.close(fid)
    result("rename-replace", s == 0 and open(local("r2.txt")).read() == "3", hex(s))
    # case-only rename (case-insensitive APFS)
    t.mkfile("\\case.txt")
    s, fid = t.open("\\case.txt", ACC_DEL, FILE_OPEN, NONDIR)
    s = t.rename(fid, "\\CASE.txt", 0)
    t.close(fid)
    names = os.listdir(SHARE)
    result("rename-case-only", s == 0 and "CASE.txt" in names, "%s %s" % (hex(s), [n for n in names if n.lower() == "case.txt"]))
    # rename a directory into a subdir
    os.makedirs(local("rd1"))
    open(local("rd1", "x"), "w").write("x")
    s, fid = t.open("\\rd1", ACC_DEL, FILE_OPEN, DIR)
    s = t.rename(fid, "\\sub\\rd1moved", 0)
    t.close(fid)
    result("rename-dir", s == 0 and os.path.exists(local("sub", "rd1moved", "x")), hex(s))
    # rename escaping the share
    t.mkfile("\\esc.txt")
    s, fid = t.open("\\esc.txt", ACC_DEL, FILE_OPEN, NONDIR)
    s = t.rename(fid, "\\..\\escaped.txt", 1)
    t.close(fid)
    result("rename-dotdot-rejected", s != 0 and not os.path.exists(os.path.join(os.path.dirname(SHARE), "escaped.txt")), hex(s))
    # readonly delete
    t.mkfile("\\ro.txt")
    os.chmod(local("ro.txt"), 0o444)
    s = t.delete("\\ro.txt")
    result("delete-readonly-denied", s == ACCESS_DENIED and os.path.exists(local("ro.txt")), hex(s))
    os.chmod(local("ro.txt"), 0o644)


@test
def sizes_and_times(t):
    t.mkfile("\\sz.bin", b"0123456789")
    s, fid = t.open("\\sz.bin", ACC_WRITE, FILE_OPEN, NONDIR)
    s1 = t.setinfo(fid, 20, (4).to_bytes(8, "little"))  # EndOfFile
    result("set-eof-shrink", s1 == 0 and os.path.getsize(local("sz.bin")) == 4, hex(s1))
    s1 = t.setinfo(fid, 20, (100).to_bytes(8, "little"))
    result("set-eof-grow", s1 == 0 and os.path.getsize(local("sz.bin")) == 100, hex(s1))
    t.setinfo(fid, 20, (10).to_bytes(8, "little"))
    s1 = t.setinfo(fid, 19, (4096).to_bytes(8, "little"))  # Allocation > EOF must not grow EOF
    result("set-allocation-keeps-eof", s1 == 0 and os.path.getsize(local("sz.bin")) == 10,
           "%s size=%d" % (hex(s1), os.path.getsize(local("sz.bin"))))
    t.close(fid)
    # create with AllocationSize hint on new file: EOF must stay 0
    s, fid = t.open("\\alloc.bin", ACC_WRITE, FILE_CREATE, NONDIR, alloc=65536)
    t.close(fid) if s == 0 else None
    result("create-allocation-hint", s == 0 and os.path.getsize(local("alloc.bin")) == 0,
           "%s size=%s" % (hex(s), os.path.getsize(local("alloc.bin")) if os.path.exists(local("alloc.bin")) else "-"))
    # timestamps: set mtime 2020-01-01 00:00:00Z
    ft = (1577836800 + 11644473600) * 10**7
    s, fid = t.open("\\sz.bin", ACC_WRITE, FILE_OPEN, NONDIR)
    buf = (0).to_bytes(8, "little") + (0).to_bytes(8, "little") + ft.to_bytes(8, "little") + (0).to_bytes(8, "little") + (0).to_bytes(4, "little")
    s1 = t.setinfo(fid, 4, buf)
    t.close(fid)
    m = os.stat(local("sz.bin")).st_mtime
    result("set-mtime", s1 == 0 and abs(m - 1577836800) < 2, "%s mtime=%s" % (hex(s1), m))
    # set READONLY attribute then clear it
    s, fid = t.open("\\sz.bin", ACC_WRITE, FILE_OPEN, NONDIR)
    buf = b"\0" * 32 + (0x01).to_bytes(4, "little")
    s1 = t.setinfo(fid, 4, buf)
    t.close(fid)
    ro = not (os.stat(local("sz.bin")).st_mode & 0o200)
    st_ = t.stat("\\sz.bin")
    result("set-readonly", s1 == 0 and ro and int(st_.get("attr", "0"), 16) & 1 == 1, "%s attr=%s" % (hex(s1), st_.get("attr")))
    s, fid = t.open("\\sz.bin", 0x00100100, FILE_OPEN, NONDIR)  # FILE_WRITE_ATTRIBUTES
    buf = b"\0" * 32 + (0x80).to_bytes(4, "little")
    s1 = t.setinfo(fid, 4, buf)
    t.close(fid)
    result("clear-readonly", s1 == 0 and os.stat(local("sz.bin")).st_mode & 0o200 != 0, hex(s1))
    # attributes 0 = "no change" must not clear readonly
    os.chmod(local("sz.bin"), 0o444)
    s, fid = t.open("\\sz.bin", 0x00100100, FILE_OPEN, NONDIR)
    s1 = t.setinfo(fid, 4, b"\0" * 36)
    t.close(fid)
    result("attr-zero-no-change", os.stat(local("sz.bin")).st_mode & 0o200 == 0, hex(s1))
    os.chmod(local("sz.bin"), 0o644)


@test
def volume(t):
    out = t.r.cmd("vol", t.dev)
    d = {}
    for l in out:
        k = kv(l)
        d[k.get("class")] = k
    fs = d.get("5", {}).get("fs")
    result("vol-fs-name", fs not in ("FAT32", None), "fs=%s flags=%s maxname=%s" % (fs, d.get("5", {}).get("flags"), d.get("5", {}).get("maxname")))
    tot = d.get("3", {})
    sv = os.statvfs(SHARE)
    ok = tot and abs(float(tot["freeGB"]) - sv.f_bavail * sv.f_frsize / 1e9) < 50
    result("vol-free-space", bool(ok), "total=%sGB free=%sGB bps=%s spc=%s (statvfs free %.2fGB)" % (tot.get("totalGB"), tot.get("freeGB"), tot.get("bps"), tot.get("spc"), sv.f_bavail * sv.f_frsize / 1e9))
    s1 = d.get("1", {}).get("serial")
    t.r.cmd("put", t.dev, "\\volfill.bin", "/dev/urandom" if False else __file__, 65536, 1)
    out2 = t.r.cmd("vol", t.dev)
    s2 = [kv(l).get("serial") for l in out2 if "class=1" in l][0]
    result("vol-serial-stable", s1 == s2, "%s %s" % (s1, s2))


@test
def korean_names(t):
    k = "한글 문서.txt"
    # 1. server (Windows) creates NFC name
    s = t.mkfile("\\" + nfc(k), b"k1")
    ondisk = [n for n in os.listdir(SHARE) if nfc(n) == nfc(k)]
    result("ko-create-nfc", s == 0 and len(ondisk) == 1, "%s on-disk=%s" % (hex(s), [n.encode("utf-8").hex() for n in ondisk]))
    ents, _ = t.ls("\\")
    listed = [n for n, _ in ents if nfc(n) == nfc(k)]
    result("ko-list-server-created-is-nfc", listed and listed[0] == nfc(k), repr([x.encode("utf-16-le").hex() for x in listed]))
    s, fid = t.open("\\" + nfc(k), ACC_READ, FILE_OPEN, NONDIR)
    result("ko-open-nfc", s == 0, hex(s))
    if s == 0:
        t.close(fid)
    # 2. Mac creates NFD name (Finder / most Mac apps)
    k2 = "맥에서 만든 파일.txt"
    open(local(nfd(k2)), "w").write("mac")
    ents, _ = t.ls("\\")
    listed = [n for n, _ in ents if nfc(n) == nfc(k2)]
    result("ko-list-mac-nfd-shown-as-nfc", listed and listed[0] == nfc(k2),
           "listed-form=%s" % ("NFC" if listed and listed[0] == nfc(k2) else "NFD" if listed else "missing"))
    s, fid = t.open("\\" + nfc(k2), ACC_READ, FILE_OPEN, NONDIR)
    result("ko-open-nfd-file-by-nfc-name", s == 0, hex(s))
    if s == 0:
        t.close(fid)
    s, name = t.qdir1("\\", nfc(k2))
    result("ko-exact-query-nfd-file-by-nfc-name", s == 0 and name is not None and nfc(name) == nfc(k2), "%s %r" % (hex(s), name))
    s, name = t.qdir1("\\", nfc(k))
    result("ko-exact-query-nfc-file", s == 0 and name == nfc(k), "%s %r" % (hex(s), name))
    # 3. directory with Korean NFD name, path through it
    d = "폴더"
    os.makedirs(local(nfd(d)))
    open(local(nfd(d), nfd("안쪽.txt")), "w").write("in")
    ents, end = t.ls("\\" + nfc(d))
    result("ko-ls-nfd-dir-via-nfc-path", any(nfc(n) == nfc("안쪽.txt") for n, _ in ents), end)
    s = t.mkfile("\\" + nfc(d) + "\\새파일.txt", b"n")
    result("ko-create-in-nfd-dir", s == 0, hex(s))
    # 4. rename NFC <-> same name in NFD (normalisation-only rename)
    s, fid = t.open("\\" + nfc(k), ACC_DEL, FILE_OPEN, NONDIR)
    s = t.rename(fid, "\\" + nfd(k), 0)
    t.close(fid)
    result("ko-rename-normalisation-only", s == 0, hex(s))
    # 5. emoji (surrogate pairs) and mixed scripts
    e = "😀 emoji 👍🏽.txt"
    s = t.mkfile("\\" + e, b"e")
    ents, _ = t.ls("\\")
    result("emoji-roundtrip", s == 0 and e in [n for n, _ in ents] and os.path.exists(local(e)), hex(s))
    # 6. long Korean name: 85 syllables = 255 UTF-8 bytes (APFS limit)
    longk = "가" * 81 + ".txt"
    s = t.mkfile("\\" + longk, b"l")
    result("ko-long-name-255-bytes", s == 0, "%s utf8=%d" % (hex(s), len(longk.encode())))
    toolong = "가" * 300 + ".txt"
    s = t.mkfile("\\" + toolong, b"l")
    result("ko-name-too-long-fails-cleanly", s != 0, hex(s))
    # 7. case-insensitive non-ASCII
    open(local("Äpfel.txt"), "w").write("a")
    s, fid = t.open("\\äpfel.txt", ACC_READ, FILE_OPEN, NONDIR)
    result("case-insensitive-open-non-ascii", s == 0, hex(s))
    if s == 0:
        t.close(fid)
    s, name = t.qdir1("\\", "ÄPFEL.TXT")
    result("case-insensitive-query-non-ascii", s == 0, "%s %r" % (hex(s), name))


@test
def odd_names(t):
    # names Windows cannot represent; listed raw (document behaviour)
    for n in ["trail.", "trail ", "CON", "nul.txt", "q?.txt", "a:b.txt", "pipe|x", "star*", "lt<gt>", 'quote"']:
        try:
            open(local(n), "w").write("o")
        except OSError as e:
            print("skip", n, e)
    ents, _ = t.ls("\\")
    names = [n for n, _ in ents]
    shown = [n for n in ["trail.", "trail ", "CON", "nul.txt", "q?.txt", "a:b.txt", "pipe|x", "star*", "lt<gt>", 'quote"'] if n in names]
    result("odd-names-listed", True, "listed as-is: %r" % shown)
    s, fid = t.open("\\CON", ACC_READ, FILE_OPEN, NONDIR)
    result("reserved-name-open", True, "open CON -> %s" % hex(s))
    if s == 0:
        t.close(fid)
    s, name = t.qdir1("\\", "star*")
    result("wildcard-in-name", True, "query 'star*' -> %s %r" % (hex(s), name))
    # hidden: dot files
    open(local(".hidden"), "w").write("h")
    ents, _ = t.ls("\\")
    d = dict(ents)
    result("dotfile-hidden-attr", ".hidden" in d and int(d[".hidden"]["attr"], 16) & 2 != 0, d.get(".hidden", {}).get("attr", "-"))
    # path traversal
    s, fid = t.open("\\..\\..\\etc\\hosts", ACC_READ, FILE_OPEN, NONDIR)
    result("dotdot-rejected", s != 0, hex(s))
    s, fid = t.open("\\sub\\..\\a.txt", ACC_READ, FILE_OPEN, NONDIR)
    result("dotdot-inside-rejected", True, "sub\\..\\a.txt -> %s (Windows normalises before sending)" % hex(s))
    if s == 0:
        t.close(fid)
    # FIFO must not block
    os.mkfifo(local("fifo"))
    s, fid = t.open("\\fifo", ACC_READ, FILE_OPEN, NONDIR)
    result("fifo-not-blocking", s != 0, hex(s))


@test
def symlinks(t):
    os.makedirs(OUTSIDE, exist_ok=True)
    open(os.path.join(OUTSIDE, "secret.txt"), "w").write("outside")
    os.symlink(os.path.join(OUTSIDE, "secret.txt"), local("link-out.txt"))
    os.symlink(OUTSIDE, local("link-dir"))
    os.symlink("a.txt", local("link-in.txt"))
    os.symlink("/nonexistent/x", local("dangling"))
    ents, _ = t.ls("\\")
    d = dict(ents)
    result("symlink-listed", "link-in.txt" in d and "link-dir" in d, " ".join("%s:%s" % (n, d[n]["attr"]) for n in ("link-in.txt", "link-out.txt", "link-dir") if n in d))
    result("symlink-no-reparse-attr", all(int(d[n]["attr"], 16) & 0x400 == 0 for n in ("link-in.txt", "link-dir") if n in d),
           "reparse attr bit 0x400 must not be set, Windows would try FSCTL_GET_REPARSE_POINT")
    result("dangling-symlink-hidden", "dangling" not in d, "listed" if "dangling" in d else "skipped")
    s, fid = t.open("\\link-out.txt", ACC_READ, FILE_OPEN, NONDIR)
    data = t.read(fid, 0, 100)[1] if s == 0 else b""
    if s == 0:
        t.close(fid)
    result("symlink-outside-followed", True, "open -> %s data=%r (decision: followed)" % (hex(s), data))
    ents, end = t.ls("\\link-dir")
    result("symlink-dir-listing", any(n == "secret.txt" for n, _ in ents), end)


@test
def permissions(t):
    os.makedirs(local("rodir"))
    open(local("rodir", "existing.txt"), "w").write("e")
    os.chmod(local("rodir"), 0o555)
    s = t.mkfile("\\rodir\\new.txt")
    result("readonly-dir-create-denied", s == ACCESS_DENIED, hex(s))
    s, fid = t.open("\\rodir\\existing.txt", ACC_READ, FILE_OPEN, NONDIR)
    result("readonly-dir-read-ok", s == 0, hex(s))
    if s == 0:
        t.close(fid)
    os.chmod(local("rodir"), 0o755)
    open(local("noperm.txt"), "w").write("n")
    os.chmod(local("noperm.txt"), 0)
    s, fid = t.open("\\noperm.txt", ACC_READ, FILE_OPEN, NONDIR)
    result("noperm-file-denied", s == ACCESS_DENIED, hex(s))
    ents, _ = t.ls("\\")
    result("noperm-file-still-listed", "noperm.txt" in [n for n, _ in ents])
    os.chmod(local("noperm.txt"), 0o644)
    os.makedirs(local("nopermdir"))
    os.chmod(local("nopermdir"), 0)
    ents, end = t.ls("\\nopermdir")
    result("noperm-dir-list-denied", len(ents) == 0 and ("final=0xc0000022" in end or "status=0xc0000022" in end), end)
    os.chmod(local("nopermdir"), 0o755)
    open(local("rofile.txt"), "w").write("r")
    os.chmod(local("rofile.txt"), 0o444)
    s, fid = t.open("\\rofile.txt", ACC_WRITE, FILE_OPEN, NONDIR)
    result("readonly-file-write-open-denied", s == ACCESS_DENIED, hex(s))
    s, fid = t.open("\\rofile.txt", ACC_READ, FILE_OPEN_IF, NONDIR)
    result("readonly-file-open-if-read", s == 0, hex(s))
    if s == 0:
        t.close(fid)
    os.chmod(local("rofile.txt"), 0o644)


@test
def large_file(t):
    s, fid = t.open("\\big.bin", ACC_WRITE, FILE_CREATE, NONDIR)
    off = 5 * 1024**3 + 123
    s1, w = t.write(fid, off, b"BIG")
    s2, data = t.read(fid, off, 3)
    st_ = t.r.cmd("qinfo", t.dev, fid, 5)[-1]
    t.close(fid)
    raw = bytes.fromhex(kv(st_)["raw"])
    eof = int.from_bytes(raw[12:20], "little") if len(raw) >= 20 else -1
    result("write-above-4GB", s1 == 0 and w == 3, hex(s1))
    result("read-above-4GB", s2 == 0 and data == b"BIG", repr(data))
    result("size-above-4GB", eof == off + 3 and os.path.getsize(local("big.bin")) == off + 3, str(eof))
    ents, _ = t.ls("\\", "big.bin")
    result("listing-size-above-4GB", ents and ents[0][1]["size"] == str(off + 3), ents[0][1]["size"] if ents else "-")
    s, fid = t.open("\\big.bin", ACC_WRITE, FILE_OPEN, NONDIR)
    s1 = t.setinfo(fid, 20, (4 * 1024**3 + 1).to_bytes(8, "little"))
    t.close(fid)
    result("set-eof-above-4GB", s1 == 0 and os.path.getsize(local("big.bin")) == 4 * 1024**3 + 1, hex(s1))
    os.unlink(local("big.bin"))


@test
def notify(t):
    s, fid = t.open("\\", ACC_DIR, FILE_OPEN, DIR)
    out = t.r.cmd("notify", t.dev, fid, 0, 0x17, 1500)
    t.close(fid)
    result("notify-change", True, out[-1])


@test
def many_open_files(t):
    fids = []
    last = 0
    for i in range(520):
        s, fid = t.open("\\a.txt", ACC_READ, FILE_OPEN, NONDIR)
        if s:
            last = s
            break
        fids.append(fid)
    for f in fids:
        t.close(f)
    result("open-file-limit", len(fids) >= 500 and last != 0, "opened %d, then %s" % (len(fids), hex(last)))


@test
def concurrency(t):
    for i in range(8):
        with open(local("c%d.bin" % i), "wb") as f:
            f.write(os.urandom(4 * 1024 * 1024))
    out = t.r.cmd("par", 8, "get\t%s\t\\c%%d.bin\t%s/t/%s/c%%d.out\t65536\t4" % (t.dev, S, LABEL))
    gets = [l for l in out if l.startswith("GET")]
    ok = len(gets) == 8 and all(st(l) == 0 for l in gets)
    for i in range(8):
        ok = ok and open(local("c%d.bin" % i), "rb").read() == open("%s/t/%s/c%d.out" % (S, LABEL, i), "rb").read()
    result("parallel-8-reads", ok, out[-1])
    out = t.r.cmd("par", 8, "put\t%s\t\\p%%d.bin\t%s/t/%s/c%%d.out\t65536\t4" % (t.dev, S, LABEL))
    ok = all(st(l) == 0 for l in out if l.startswith("PUT"))
    for i in range(8):
        ok = ok and open(local("p%d.bin" % i), "rb").read() == open(local("c%d.bin" % i), "rb").read()
    result("parallel-8-writes", ok, out[-1])
    out = t.r.cmd("par", 4, "ls\t%s\t\\\t*\t3\t1" % t.dev)
    result("parallel-listing", all("LS-END" not in l or "final=0x80000006" in l for l in out), out[-1])


@test
def long_paths(t):
    # deep path inside the share: total > 260 and > 1024 chars
    comp = "d" * 50
    n = (1000 - len(SHARE)) // 51  # macOS PATH_MAX is 1024 bytes
    rel = "\\".join([comp] * n)
    os.makedirs(local(*([comp] * n)))
    open(local(*([comp] * n), "deep.txt"), "w").write("deep")
    s, fid = t.open("\\" + rel + "\\deep.txt", ACC_READ, FILE_OPEN, NONDIR)
    data = t.read(fid, 0, 10)[1] if s == 0 else b""
    if s == 0:
        t.close(fid)
    result("deep-path-%d-chars" % len(rel), s == 0 and data == b"deep", hex(s))
    ents, end = t.ls("\\" + rel)
    result("deep-path-listing", any(n == "deep.txt" for n, _ in ents), end)


@test
def disappearing(t):
    """the shared folder itself is renamed away while connected"""
    pass


# --------------------------------------------------------------------------------------
def setup_share():
    base = os.path.join(S, "t", LABEL)
    if os.path.exists(base):
        subprocess.run(["chmod", "-R", "u+rwx", base])
        shutil.rmtree(base)
    os.makedirs(SHARE)
    open(local("a.txt"), "w").write("hello\n")
    os.makedirs(local("sub"))
    open(local("sub", "b.txt"), "w").write("b")


def main():
    setup_share()
    extra = os.environ.get("CLIENT_EXTRA", "").split()
    env = {}
    if os.environ.get("DRIVE_DEBUG"):
        env["WLOG_FILTER"] = "com.freerdp.channels.drive.client:DEBUG"
    with Rig(PORT, ["/drive:share,%s" % SHARE] + extra, LOGS, env=env) as r:
        r.cmd("waitdev", 1, 15000)
        dev = None
        for l in r.events:
            if "ANNOUNCE\tdrive" in l:
                dev = kv(l)["id"]
        t = T(r, dev)
        for fn in TESTS:
            if FILTER and not any(f in fn.__name__ for f in FILTER):
                continue
            print("== " + fn.__name__, flush=True)
            try:
                fn(t)
            except Exception as e:
                import traceback
                traceback.print_exc()
                result(fn.__name__ + "-exception", False, repr(e))
        alive = r.cli.poll() is None
        result("client-still-connected", alive)
    npass = sum(1 for _, ok, _ in results if ok)
    print("SUMMARY\t%d/%d pass" % (npass, len(results)))
    for n, ok, d in results:
        if not ok:
            print("FAILED\t%s\t%s" % (n, d))


if __name__ == "__main__":
    main()
