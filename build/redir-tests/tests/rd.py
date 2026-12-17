"""Test driver: runs drive-server + naru-probe (client) and talks to the server over stdin.

Usage from tests:  with Rig(port, drive_args) as r: r.cmd("ls", dev, "\\")
"""
import os, subprocess, threading, time, queue, signal, sys

HERE = os.path.dirname(os.path.abspath(__file__))
S = os.path.dirname(HERE)
R = os.environ.get("NARU_ROOT", "/Users/gim-uhyeon/Documents/projectfolder/2025-2026/Naru-remote")
SERVER = os.environ.get("DRIVE_SERVER", os.path.join(S, "server", "drive-server"))
PROBE = os.environ.get("NARU_PROBE", os.path.join(S, "pkg", ".build", "release", "naru-probe"))
CERT = os.path.join(R, "build", "testserver", "naru-test.crt")
KEY = os.path.join(R, "build", "testserver", "naru-test.key")


class Rig:
    def __init__(self, port, client_args, logdir, env=None, seconds=900, probe_log=2):
        self.port = port
        self.client_args = client_args
        self.logdir = logdir
        os.makedirs(logdir, exist_ok=True)
        self.env = dict(os.environ)
        if env:
            self.env.update(env)
        self.seconds = seconds
        self.probe_log = probe_log
        self.q = queue.Queue()
        self.events = []

    def __enter__(self):
        self.srv_log = open(os.path.join(self.logdir, "server.log"), "a")
        self.srv_err = open(os.path.join(self.logdir, "server-err.log"), "a")
        self.srv = subprocess.Popen([SERVER, "--port", str(self.port), "--cert", CERT, "--key", KEY],
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.srv_err,
                                    text=True, encoding="utf-8", bufsize=1)
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()
        self.wait_for("LISTENING", 10)
        self.start_client()
        return self

    def start_client(self, extra=None):
        self.cli_log = open(os.path.join(self.logdir, "client.log"), "a")
        args = [PROBE, "--seconds", str(self.seconds), "--no-stats", "--log", str(self.probe_log),
                "--trust", "--user", "tester", "--password", "x", "--"] + ["/v:127.0.0.1:%d" % self.port, "/cert:ignore", "-gfx",
                                     "/size:640x480"] + self.client_args + (extra or [])
        self.cli_log.write("ARGS %r\n" % args)
        self.cli_log.flush()
        self.cli = subprocess.Popen(args, stdout=self.cli_log, stderr=self.cli_log, env=self.env)
        self.wait_for("CONNECTED", 20)

    def stop_client(self):
        if self.cli and self.cli.poll() is None:
            self.cli.send_signal(signal.SIGTERM)
            try:
                self.cli.wait(10)
            except subprocess.TimeoutExpired:
                self.cli.kill()
                self.cli.wait()
        self.cli_log.close()

    def __exit__(self, *a):
        try:
            self.stop_client()
        finally:
            try:
                self.srv.stdin.write("quit\n")
                self.srv.stdin.flush()
                self.srv.wait(10)
            except Exception:
                self.srv.kill()
            self.srv_log.close()
            self.srv_err.close()

    def _read(self):
        for line in self.srv.stdout:
            line = line.rstrip("\n")
            self.srv_log.write(line + "\n")
            self.srv_log.flush()
            self.q.put(line)
        self.q.put(None)

    def wait_for(self, prefix, timeout):
        end = time.time() + timeout
        while time.time() < end:
            try:
                line = self.q.get(timeout=max(0.01, end - time.time()))
            except queue.Empty:
                break
            if line is None:
                raise RuntimeError("server exited")
            self.events.append(line)
            if line.startswith("EV " + prefix):
                return line
        raise TimeoutError("waiting for " + prefix)

    def drain(self, secs):
        end = time.time() + secs
        while time.time() < end:
            try:
                l = self.q.get(timeout=max(0.01, end - time.time()))
            except queue.Empty:
                break
            if l is None:
                break
            self.events.append(l)

    def cmd(self, *parts, timeout=600):
        line = "\t".join(str(p) for p in parts)
        self.srv.stdin.write(line + "\n")
        self.srv.stdin.flush()
        out = []
        end = time.time() + timeout
        while True:
            l = self.q.get(timeout=max(0.01, end - time.time()))
            if l is None:
                raise RuntimeError("server exited")
            if l == "EV DONE":
                return out
            self.events.append(l)
            out.append(l[3:] if l.startswith("EV ") else l)


def kv(line):
    """'OPEN\tstatus=0x0\tfid=1' -> dict"""
    d = {}
    for p in line.split("\t")[1:]:
        if "=" in p:
            k, v = p.split("=", 1)
            d[k] = v
    return d


def st(line):
    return int(kv(line).get("status", "0xffffffff"), 16)
