"""Smart card redirection without a reader: SCARD IOCTLs through rdpdr must answer promptly."""
import os, sys, time, struct
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests"))
import rd
rd.SERVER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "avserver")
from rd import Rig, S, kv
HDR = bytes.fromhex("01100800cccccccc")
def call(body):  # common type header + private header + body padded to 8
    pad = (-len(body)) % 8
    return HDR + struct.pack("<II", len(body) + pad, 0) + body + b"\0" * pad
with Rig(34638, ["/smartcard"], os.path.join(S, "logs", "scard"),
         env={"WLOG_FILTER": "com.freerdp.channels.smartcard.client:DEBUG,com.freerdp.scard.pack:DEBUG"}) as r:
    r.cmd("waitdev", 1, 10000)
    dev = [kv(l)["id"] for l in r.events if "ANNOUNCE\tsmartcard" in l][0]
    out = r.cmd("ioctlx", dev, 0, hex(0x00090014), call(struct.pack("<I", 2)).hex(), 2048)[-1]
    print("EstablishContext:", out[:160])
    raw = bytes.fromhex(kv(out).get("raw", ""))
    # IOCTL output: OutputBufferLength(4) then buffer
    buf = raw[4:]
    rc = struct.unpack_from("<I", buf, 16)[0] if len(buf) >= 20 else None
    print("  ReturnCode = 0x%08x" % rc if rc is not None else "  no return code")
    ctx = None
    if rc == 0:
        cb = struct.unpack_from("<I", buf, 20)[0]
        ctx = buf[32:32 + cb]
        print("  context (%d bytes) = %s" % (cb, ctx.hex()))
    if ctx is not None:
        body = struct.pack("<II", len(ctx), 0x00020000) + struct.pack("<IIII", 0, 0, 0, 0xFFFFFFFF)
        body += struct.pack("<I", len(ctx)) + ctx
        out = r.cmd("ioctlx", dev, 0, hex(0x0009002C), call(body).hex(), 4096)[-1]
        buf = bytes.fromhex(kv(out).get("raw", ""))[4:]
        print("ListReadersW:", out[:100])
        if len(buf) >= 20:
            print("  ReturnCode = 0x%08x (0x8010002E = SCARD_E_NO_READERS_AVAILABLE)" % struct.unpack_from("<I", buf, 16)[0])
        # GetStatusChangeW with timeout 0 on the PnP pseudo reader is skipped (NDR heavy)
        body = struct.pack("<II", len(ctx), 0x00020000) + struct.pack("<I", len(ctx)) + ctx
        out = r.cmd("ioctlx", dev, 0, hex(0x00090018), call(body).hex(), 2048)[-1]
        buf = bytes.fromhex(kv(out).get("raw", ""))[4:]
        print("ReleaseContext:", out[:60], " ReturnCode = 0x%08x" % struct.unpack_from("<I", buf, 16)[0] if len(buf) >= 20 else "")
    print("client alive:", r.cli.poll() is None)
