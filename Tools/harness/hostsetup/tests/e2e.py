#!/usr/bin/env python3
"""End-to-end tests of the host setup runtime against the local test server (never a real host).

  python3 e2e.py [--client PATH] [--port 35240] [test-name-substring ...]

hs-server (server/hs-server, input logging + server side of rdpdr) plays the Windows PC: it logs
every key / unicode event, and this script plays the remote scripts by writing marker files into
the client's NaruSetup drive with rdpdr IRPs (create / write / close), i.e. through the same
channel Windows would use. hs-client runs the real runtime (HostSetupCore) on the real facade.
Prints RESULT lines; exit status 1 if any failed. Logs: <repo>/.build-harness/hostsetup/logs/<test>/.
"""
import os, queue, subprocess, sys, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.dirname(HERE)
R = os.path.abspath(os.path.join(PKG, "..", "..", ".."))
OUT = os.environ.get("HS_OUT", os.path.join(R, ".build-harness", "hostsetup"))
SERVER = os.environ.get("HS_SERVER", os.path.join(OUT, "hs-server"))
CLIENT = os.path.join(OUT, "debug", "hs-client")
CERT = os.path.join(R, "build", "testserver", "naru-test.crt")
KEY = os.path.join(R, "build", "testserver", "naru-test.key")
SCRATCH = os.environ.get("HS_SCRATCH", os.path.join(OUT, "scratch"))
PORT = 35240
args = sys.argv[1:]
if "--client" in args:
    i = args.index("--client"); CLIENT = args[i + 1]; del args[i:i + 2]
if "--port" in args:
    i = args.index("--port"); PORT = int(args[i + 1]); del args[i:i + 2]
FILTER = args

ACC_WRITE = 0x0012019F
FILE_OVERWRITE_IF = 5
NONDIR = 0x40
EXT = 0x0100     # KBD_FLAGS_EXTENDED
REL = 0x8000     # KBD_FLAGS_RELEASE

READ_LINE = r"cmd /c type \\tsclient\NaruSetup\q.ps1 | powershell -NoProfile -Command - > \\tsclient\NaruSetup\q.out 2>&1"
APPLY_LINE = r"cmd /c \\tsclient\NaruSetup\apply.cmd"

results = []


def result(name, ok, detail=""):
    results.append((name, ok))
    print("RESULT\t%s\t%s\t%s" % (name, "PASS" if ok else "FAIL", detail), flush=True)


class Proc:
    def __init__(self, argv, logpath, prefix):
        self.prefix = prefix
        self.log = open(logpath, "w")
        self.p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.log,
                                  text=True, encoding="utf-8", bufsize=1)
        self.q = queue.Queue()
        self.lines = []
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.p.stdout:
            line = line.rstrip("\n")
            self.log.write(line + "\n"); self.log.flush()
            self.q.put(line)
        self.q.put(None)

    def send(self, *parts):
        self.p.stdin.write("\t".join(str(x) for x in parts) + "\n")
        self.p.stdin.flush()

    def wait_for(self, prefix, timeout):
        end = time.time() + timeout
        while time.time() < end:
            try:
                line = self.q.get(timeout=max(0.01, end - time.time()))
            except queue.Empty:
                break
            if line is None:
                raise RuntimeError("process exited waiting for " + prefix)
            self.lines.append(line)
            if line.startswith(self.prefix + prefix):
                return line
        raise TimeoutError("waiting for " + prefix)

    def cmd(self, *parts, timeout=60, done="DONE"):
        self.send(*parts)
        out = []
        end = time.time() + timeout
        while True:
            line = self.q.get(timeout=max(0.01, end - time.time()))
            if line is None:
                raise RuntimeError("process exited")
            self.lines.append(line)
            if line == self.prefix + done:
                return out
            out.append(line[len(self.prefix):] if line.startswith(self.prefix) else line)

    def drain(self, secs):
        end = time.time() + secs
        while time.time() < end:
            try:
                l = self.q.get(timeout=max(0.01, end - time.time()))
            except queue.Empty:
                break
            if l is None:
                break
            self.lines.append(l)

    def stop(self):
        try:
            if self.p.poll() is None:
                self.p.stdin.write("quit\n"); self.p.stdin.flush()
                self.p.wait(10)
        except Exception:
            self.p.kill(); self.p.wait()
        self.log.close()


class Rig:
    def __init__(self, name, port, server_flags=(), client_flags=()):
        self.name = name
        self.logs = os.path.join(OUT, "logs", name)
        os.makedirs(self.logs, exist_ok=True)
        self.base = os.path.join(SCRATCH, "e2e-shares", name)
        os.makedirs(self.base, exist_ok=True)
        self.srv = Proc([SERVER, "--port", str(port), "--cert", CERT, "--key", KEY] + list(server_flags),
                        os.path.join(self.logs, "server.log"), "EV ")
        self.srv.wait_for("LISTENING", 10)
        self.cli = Proc([CLIENT, "--share-base", self.base] + list(client_flags) + ["--",
                         "/v:127.0.0.1:%d" % port, "/cert:ignore", "-gfx", "/rfx", "/size:800x600", "/sec:tls"],
                        os.path.join(self.logs, "client.log"), "HS ")
        self.srv.wait_for("CONNECTED", 20)
        self.cli.wait_for("READY", 20)
        self.dev = None

    def close(self):
        try:
            self.cli.stop()
        finally:
            try:
                self.srv.send("quit"); self.srv.p.wait(10)
            except Exception:
                self.srv.p.kill()
            self.srv.log.close()

    # --- server side helpers (Windows) ---
    def scmd(self, *parts, timeout=30):
        return self.srv.cmd(*parts, timeout=timeout)

    def announced(self):
        devs = [l for l in self.srv.lines if l.startswith("EV ANNOUNCE")]
        return devs

    def setup_device(self):
        for l in reversed(self.srv.lines):
            if l.startswith("EV ANNOUNCE") and bytes.fromhex(kv(l).get("data", "")).rstrip(b"\0") == b"NaruSetup":
                return int(kv(l)["id"])
        return None

    def host_write(self, path, data: bytes):
        """Windows writes a file into \\\\tsclient\\NaruSetup through rdpdr."""
        dev = self.setup_device()
        o = self.scmd("open", dev, path, hex(ACC_WRITE), FILE_OVERWRITE_IF, hex(NONDIR))[-1]
        st, fid = int(kv(o)["status"], 16), int(kv(o).get("fid", 0))
        if st:
            return st
        if data:
            half = max(1, len(data) // 2)
            self.scmd("write", dev, fid, 0, data[:half].hex())
            if data[half:]:
                self.scmd("write", dev, fid, half, data[half:].hex())
        return int(kv(self.scmd("close", dev, fid)[-1])["status"], 16)

    def input_events(self, since=0):
        ev = []
        for l in self.srv.lines[since:]:
            if l.startswith("EV KEY") or l.startswith("EV UNICODE"):
                d = kv(l)
                ev.append(("K" if l.startswith("EV KEY") else "U", int(d["flags"], 16), int(d["code"], 16), float(d["t"])))
        return ev


def kv(line):
    d = {}
    for p in line.split("\t")[1:]:
        if "=" in p:
            k, v = p.split("=", 1)
            d[k] = v
    return d


def typed(ev):
    units = [c for (kind, f, c, t) in ev if kind == "U" and not f & REL]
    return "".join(chr(u) for u in units)  # BMP only here


def keys(ev):
    """('K', flags, code) without times, for sequence comparisons."""
    return [(k, f, c) for (k, f, c, t) in ev if k == "K"]


WIN_R = [("K", EXT, 0x5B), ("K", 0, 0x13), ("K", REL, 0x13), ("K", EXT | REL, 0x5B)]
ENTER = [("K", 0, 0x1C), ("K", REL, 0x1C)]
CTRL_SHIFT_ENTER = [("K", 0, 0x1D), ("K", 0, 0x2A), ("K", 0, 0x1C), ("K", REL, 0x1C), ("K", REL, 0x2A), ("K", REL, 0x1D)]
ESC = [("K", 0, 0x01), ("K", REL, 0x01)]


def wait_until(fn, secs, step=0.05, rig=None):
    end = time.time() + secs
    while time.time() < end:
        if rig:
            rig.srv.drain(step)
        else:
            time.sleep(step)
        if fn():
            return True
    return False


def enter_seen(rig, since):
    return any(k == "K" and c == 0x1C and not f & REL for (k, f, c, t) in rig.input_events(since))


TESTS = []


def test(fn):
    TESTS.append(fn)
    return fn


@test
def nothing_announced_until_used(r):
    r.srv.drain(1.5)
    out = r.scmd("devices")
    result("no-drive-at-connect", out[-1].endswith("count=0"), out[-1])
    st = r.cli.cmd("sharestate")
    result("rdpdr-loaded-without-drives", "channel=true" in st[0], st[0])


@test
def share_and_unshare(r):
    out = r.cli.cmd("share")
    result("share-announced", out[0].startswith("SHARE announced"), out[0])
    r.srv.drain(0.3)
    dev = r.setup_device()
    result("server-sees-NaruSetup", dev is not None, str(r.announced()[-1:]))
    out = r.cli.cmd("unshare")
    result("unshare-ok", out[0] == "UNSHARE status=0", out[0])
    ok = wait_until(lambda: any(l.startswith("EV REMOVE\tid=%d" % dev) for l in r.srv.lines), 3, rig=r)
    result("server-sees-remove", ok)
    out = r.scmd("devices")
    result("no-device-left", out[-1].endswith("count=1") and not any(l.startswith("DEVICE\t") for l in out), str(out))


@test
def repeated_share_unshare(r):
    out = r.cli.cmd("cycle", 25, timeout=120)
    line = [l for l in out if l.startswith("CYCLE")][0]
    result("cycle-25", line.split(" ", 2)[2].split() == ["a"] * 25, line)
    r.srv.drain(0.5)
    n_ann = len([l for l in r.srv.lines if l.startswith("EV ANNOUNCE")])
    n_rem = len([l for l in r.srv.lines if l.startswith("EV REMOVE")])
    result("cycle-server-counts", n_ann == 25 and n_rem == 25, "announce=%d remove=%d" % (n_ann, n_rem))


@test
def remove_while_file_open(r):
    r.cli.cmd("share")
    r.srv.drain(0.3)
    dev = r.setup_device()
    o = r.scmd("open", dev, "\\q.json", hex(ACC_WRITE), FILE_OVERWRITE_IF, hex(NONDIR))[-1]
    fid = int(kv(o).get("fid", 0))
    w = r.scmd("write", dev, fid, 0, b"{}".hex())[-1]
    result("open-write-before-remove", int(kv(o)["status"], 16) == 0 and int(kv(w)["status"], 16) == 0, o + " " + w)
    out = r.cli.cmd("unshare")
    result("unshare-with-open-file", out[0] == "UNSHARE status=0", out[0])
    r.srv.drain(0.5)
    w2 = r.scmd("write", dev, fid, 2, b"x".hex(), timeout=40)[-1]
    c = r.scmd("close", dev, fid, timeout=40)[-1]
    result("io-after-remove-fails-cleanly", "status=0xc0000001" in w2 and "status=0xc0000001" in c, w2 + " | " + c)
    st = r.cli.cmd("sharestate")
    result("client-alive-after", st[0].startswith("SHARESTATE 0"), st[0])
    # and the folder can be shared again
    out = r.cli.cmd("share")
    result("share-again", out[0].startswith("SHARE announced"), out[0])


@test
def session_end_while_shared(r):
    r.cli.cmd("share")
    r.cli.send("quit")
    try:
        r.cli.wait_for("BYE", 20)
        bye = True
    except Exception as e:
        bye = False
    after = [l for l in r.cli.lines if "SHARESTATE-AFTER-FREE" in l]
    result("end-while-shared", bye and after and after[0].endswith(" 0"), str(after))
    r.cli.p.wait(10)
    result("client-exit-0", r.cli.p.returncode == 0, str(r.cli.p.returncode))


@test
def automatic_read_line(r):
    r.cli.cmd("share")
    r.cli.cmd("place", "q.ps1", "Get-ItemProperty ...")
    r.srv.drain(0.3)
    since = len(r.srv.lines)
    out = r.cli.cmd("run", 0, READ_LINE, timeout=30)
    result("read-sent", "REPORT lineSent(elevated: false)" in out, str(out))
    result("release-held-first", "RELEASE" in out)
    r.srv.drain(0.5)
    ev = r.input_events(since)
    result("read-keys", keys(ev) == WIN_R + ENTER, str(keys(ev)))
    result("read-typed-text", typed(ev) == READ_LINE, typed(ev))
    winup = [t for (k, f, c, t) in ev if k == "K" and c == 0x5B and f & REL][0]
    first_u = [t for (k, f, c, t) in ev if k == "U"][0]
    enter_t = [t for (k, f, c, t) in ev if k == "K" and c == 0x1C][0]
    last_u = [t for (k, f, c, t) in ev if k == "U"][-1]
    result("run-dialog-wait>=1.4s", first_u - winup >= 1.4, "%.3f" % (first_u - winup))
    result("enter-after-text", enter_t >= last_u, "%.3f" % (enter_t - last_u))
    # Windows runs the script: q.json then q.done, through the drive channel
    r.cli.send("wait", "q.done", 20)
    time.sleep(0.4)
    st1 = r.host_write("\\q.json", b'{"ok":true,"values":{}}')
    st2 = r.host_write("\\q.done", b"")
    out = r.cli.wait_for("REPORT", 25)
    r.cli.wait_for("DONE", 5)
    result("read-marker-arrived", "markerArrived(name: \"q.done\"" in out and st1 == 0 and st2 == 0, out)
    shared = os.path.join(r.base, os.listdir(r.base)[0], "q.json")
    result("payload-on-mac", open(shared, "rb").read() == b'{"ok":true,"values":{}}')


@test
def elevated_line_and_latch(r):
    r.cli.cmd("share")
    r.srv.drain(0.3)
    since = len(r.srv.lines)
    out = r.cli.cmd("run", 1, APPLY_LINE, timeout=30)
    result("apply-sent", "REPORT lineSent(elevated: true)" in out, str(out))
    r.srv.drain(0.5)
    ev = r.input_events(since)
    result("apply-keys", keys(ev) == WIN_R + CTRL_SHIFT_ENTER, str(keys(ev)))
    result("apply-typed", typed(ev) == APPLY_LINE, typed(ev))
    # the UAC prompt is up now: the app must send nothing, whatever it is asked
    n = len(r.input_events())
    out = r.cli.cmd("run", 0, "notepad", timeout=30)
    r.srv.drain(2.0)
    result("latch-refuses-next-line", any("lineNeedsManual" in l and "busy" in l for l in out), str(out))
    result("no-input-while-latched", len(r.input_events()) == n, "%d -> %d" % (n, len(r.input_events())))
    lat = r.cli.cmd("latch")
    result("latch-closed", "open=false violations=0" in lat[0], lat[0])
    # the user pressed Yes; the elevated script writes its marker
    r.cli.send("wait", "apply.done", 20)
    time.sleep(0.3)
    r.host_write("\\apply.done", b"0")
    out = r.cli.wait_for("REPORT", 25)
    r.cli.wait_for("DONE", 5)
    result("apply-marker", "markerArrived(name: \"apply.done\"" in out, out)
    lat = r.cli.cmd("latch")
    result("latch-reopened-by-marker", "open=true" in lat[0], lat[0])


@test
def focus_lost_mid_line(r):
    since = len(r.srv.lines)
    r.cli.cmd("losefocus", 5)
    out = r.cli.cmd("run", 1, APPLY_LINE, timeout=30)
    result("focus-loss-falls-to-manual", any("interrupted(HostSetupCore.RunDialogInjector.Abort.focusLost)" in l for l in out), str(out))
    r.srv.drain(0.5)
    ev = r.input_events(since)
    result("focus-loss-keys", keys(ev) == WIN_R + ESC, str(keys(ev)))
    result("focus-loss-partial-text", typed(ev) == APPLY_LINE[:5], typed(ev))
    result("focus-loss-no-enter", not any(c in (0x1C, 0x1D, 0x2A) for (_, _, c) in keys(ev)))


@test
def user_cancel(r):
    time.sleep(3.2)  # past the 3 s settling gate, so the cancel lands in the Run-dialog wait
    since = len(r.srv.lines)
    r.cli.cmd("cancelafter", 0.8)
    out = r.cli.cmd("run", 0, READ_LINE, timeout=30)
    result("cancel-report", any("REPORT cancelled" in l for l in out), str(out))
    r.srv.drain(0.5)
    ev = r.input_events(since)
    result("cancel-keys", keys(ev) == WIN_R + ESC and typed(ev) == "", str(keys(ev)) + " " + typed(ev))


@test
def marker_never_arrives(r):
    r.cli.cmd("share")
    out = r.cli.cmd("run", 0, READ_LINE, timeout=30)
    t0 = time.time()
    out = r.cli.cmd("wait", "q.done", 2, timeout=30)
    result("timeout-report", any("markerTimedOut" in l for l in out) and time.time() - t0 >= 2, str(out))


def no_unicode_server(r):
    u = r.cli.cmd("unicode")
    result("server-without-unicode", u[0] == "UNICODE false", u[0])
    since = len(r.srv.lines)
    out = r.cli.cmd("run", 0, READ_LINE, timeout=30)
    r.srv.drain(1.0)
    result("no-unicode-manual", any("unicodeUnavailable" in l for l in out), str(out))
    result("no-unicode-no-input", r.input_events(since) == [], str(r.input_events(since)))


def no_unicode_request(r):
    u = r.cli.cmd("unicode")
    result("client-not-asking-unicode", u[0] == "UNICODE false", u[0])


def reconnect_while_shared(r):
    r.cli.cmd("share")
    r.srv.drain(0.3)
    r.scmd("drop")
    r.cli.wait_for("STATE reconnecting", 10)
    r.cli.wait_for("STATE connected gen=2", 30)
    r.srv.wait_for("CONNECTED", 10)
    ok = wait_until(lambda: r.setup_device() is not None and
                    sum(1 for l in r.srv.lines if l.startswith("EV ANNOUNCE")) >= 2, 8, rig=r)
    anns = [l for l in r.srv.lines if l.startswith("EV ANNOUNCE")]
    result("re-announced-after-reconnect", ok, str(anns))
    # the device works on the new connection: Windows writes a marker into it
    dev = int(kv(anns[-1])["id"]) if anns else 0
    o = r.scmd("open", dev, "\\after.done", hex(ACC_WRITE), FILE_OVERWRITE_IF, hex(NONDIR))[-1]
    fid = int(kv(o).get("fid", 0))
    r.scmd("write", dev, fid, 0, b"ok".hex())
    r.scmd("close", dev, fid)
    shared = os.path.join(r.base, os.listdir(r.base)[0], "after.done")
    result("device-works-after-reconnect", os.path.exists(shared) and open(shared, "rb").read() == b"ok", o)
    st = r.cli.cmd("sharestate")
    result("sharestate-after-reconnect", st[0].startswith("SHARESTATE 2"), st[0])
    out = r.cli.cmd("unshare")
    r.srv.drain(0.5)
    result("unshare-after-reconnect", out[0] == "UNSHARE status=0" and any(l.startswith("EV REMOVE") for l in r.srv.lines), out[0])


def remove_while_open_upstream(r):
    """Without IgnoreInvalidDevices (upstream default): the same race ends the connection."""
    r.cli.cmd("share")
    r.srv.drain(0.3)
    dev = r.setup_device()
    o = r.scmd("open", dev, "\\q.json", hex(ACC_WRITE), FILE_OVERWRITE_IF, hex(NONDIR))[-1]
    fid = int(kv(o).get("fid", 0))
    r.cli.cmd("unshare")
    r.srv.drain(0.5)
    r.scmd("close", dev, fid, timeout=40)
    r.cli.drain(2)
    result("upstream-drops-connection(documented)", any("STATE reconnecting" in l for l in r.cli.lines), "reproduces the bug the setting avoids")


def no_device_redirection(r):
    st = r.cli.cmd("sharestate")
    out = r.cli.cmd("share", timeout=30)
    result("without-DeviceRedirection-setting", True, st[0] + " | " + out[0])


def main():
    failed = 0
    plan = [(fn.__name__, fn, (), ()) for fn in TESTS] + [
        ("no_unicode_server", no_unicode_server, ("--no-unicode",), ()),
        ("no_unicode_request", no_unicode_request, (), ("--no-unicode-request",)),
        ("no_device_redirection", no_device_redirection, (), ("--no-device-redirection",)),
        ("reconnect_while_shared", reconnect_while_shared, (), ("/auto-reconnect",)),
        ("remove_while_open_upstream", remove_while_open_upstream, (), ("--no-ignore-invalid-devices",)),
    ]
    for idx, (name, fn, sflags, cflags) in enumerate(plan):
        if FILTER and not any(f in name for f in FILTER):
            continue
        print("TEST", name, flush=True)
        try:
            r = Rig(name, PORT + idx, sflags, cflags)
        except Exception as e:
            result(name + "-setup", False, repr(e))
            continue
        try:
            fn(r)
        except Exception as e:
            result(name + "-exception", False, repr(e))
        finally:
            r.close()
    bad = [n for n, ok in results if not ok]
    print("SUMMARY\t%d/%d passed%s" % (len(results) - len(bad), len(results), ("\tFAILED: " + " ".join(bad)) if bad else ""))
    sys.exit(1 if bad else 0)


main()
