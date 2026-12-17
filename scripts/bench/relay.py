#!/usr/bin/env python3
"""TCP + UDP relay with switchable impairment, for the Naru test bench.

Listens on 127.0.0.1:<listen> for both TCP and UDP (an RDP client sends its RDP-UDP datagrams to
the address and port of its TCP connection) and forwards to 127.0.0.1:<target>.

Impairment comes from a JSON control file, re-read whenever it changes:
  {"udp_drop": false,       # true: silently drop every UDP datagram (blackhole), both ways
   "udp_loss": 0.0,         # probability of dropping a datagram, each direction
   "udp_delay_ms": 0,       # added one-way delay, each direction
   "tcp_delay_ms": 0,       # added one-way delay on the TCP stream, each direction
   "tcp_kill": 0}           # whenever this number changes, every open TCP connection is cut

Counters (bytes / datagrams per direction and transport, plus the RDPEUDP2 packet-type histogram
of the datagrams) are written as JSON to <stats> every second and at exit.
"""
import asyncio, json, os, random, signal, sys, time

LISTEN, TARGET, CTL, STATS = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3], sys.argv[4]
HOST = "127.0.0.1"
cfg = {"udp_drop": False, "udp_loss": 0.0, "udp_delay_ms": 0, "tcp_delay_ms": 0, "tcp_kill": 0}
writers = set()  # open TCP writers, both sides
cfg_mtime = None
t0 = time.monotonic()
stats = {"tcp_c2s_bytes": 0, "tcp_s2c_bytes": 0, "udp_c2s_bytes": 0, "udp_s2c_bytes": 0,
         "udp_c2s_pkts": 0, "udp_s2c_pkts": 0, "udp_dropped": 0, "tcp_connections": 0,
         "udp_flows": 0, "udp_v3_types_s2c": {}, "events": []}
timeline = []  # every 0.5 s: (t, tcp s2c bytes, udp s2c bytes) in that interval


def load_cfg():
    global cfg_mtime
    try:
        m = os.stat(CTL).st_mtime_ns
    except FileNotFoundError:
        return
    if m == cfg_mtime:
        return
    cfg_mtime = m
    try:
        with open(CTL) as f:
            new = json.load(f)
    except Exception:
        return
    kill = new.get("tcp_kill", 0) != cfg.get("tcp_kill", 0)
    cfg.update(new)
    if kill:
        for w in list(writers):
            try:
                w.transport.abort()
            except Exception:
                pass
        stats["tcp_kills"] = stats.get("tcp_kills", 0) + 1
    stats["events"].append([round(time.monotonic() - t0, 3), dict(cfg)])


def lose():
    if cfg["udp_drop"]:
        return True
    return cfg["udp_loss"] > 0 and random.random() < cfg["udp_loss"]


def v3_type(d):
    # [MS-RDPEUDP2] 2.2.1: the first and eighth byte trade places; the prefix byte holds the
    # packet type in bits 1..4 (0 = data, 8 = dummy). Only meaningful after the SYN exchange.
    if len(d) < 8:
        return None
    return (d[7] >> 1) & 0x0F


# ---------------------------------------------------------------- TCP
async def pipe(reader, writer, key):
    loop = asyncio.get_running_loop()
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            stats[key] += len(data)
            d = cfg["tcp_delay_ms"]
            if d > 0:
                loop.call_later(d / 1000.0, writer.write, data)
            else:
                writer.write(data)
                await writer.drain()
    except (ConnectionError, OSError):
        pass
    finally:
        d = cfg["tcp_delay_ms"]
        await asyncio.sleep(d / 1000.0 + 0.01)
        try:
            writer.close()
        except Exception:
            pass
        writers.discard(writer)


async def on_tcp(creader, cwriter):
    stats["tcp_connections"] += 1
    try:
        sreader, swriter = await asyncio.open_connection(HOST, TARGET)
    except OSError:
        cwriter.close()
        return
    writers.update((cwriter, swriter))
    await asyncio.gather(pipe(creader, swriter, "tcp_c2s_bytes"),
                         pipe(sreader, cwriter, "tcp_s2c_bytes"))


# ---------------------------------------------------------------- UDP
class ServerSide(asyncio.DatagramProtocol):
    def __init__(self, front, client_addr):
        self.front, self.client_addr, self.n = front, client_addr, 0

    def datagram_received(self, data, addr):
        self.n += 1
        stats["udp_s2c_pkts"] += 1
        stats["udp_s2c_bytes"] += len(data)
        if self.n > 1:
            t = v3_type(data)
            if t is not None:
                h = stats["udp_v3_types_s2c"]
                h[str(t)] = h.get(str(t), 0) + 1
        if lose():
            stats["udp_dropped"] += 1
            return
        d = cfg["udp_delay_ms"]
        if d > 0:
            asyncio.get_running_loop().call_later(d / 1000.0, self.front.sendto, data, self.client_addr)
        else:
            self.front.sendto(data, self.client_addr)


class Front(asyncio.DatagramProtocol):
    def __init__(self):
        self.flows = {}

    def connection_made(self, transport):
        self.transport = transport

    def sendto(self, data, addr):
        self.transport.sendto(data, addr)

    def datagram_received(self, data, addr):
        asyncio.ensure_future(self.forward(data, addr))

    async def forward(self, data, addr):
        stats["udp_c2s_pkts"] += 1
        stats["udp_c2s_bytes"] += len(data)
        flow = self.flows.get(addr)
        if flow is None:
            loop = asyncio.get_running_loop()
            flow, _ = await loop.create_datagram_endpoint(lambda: ServerSide(self, addr),
                                                          remote_addr=(HOST, TARGET))
            self.flows[addr] = flow
            stats["udp_flows"] += 1
        if lose():
            stats["udp_dropped"] += 1
            return
        d = cfg["udp_delay_ms"]
        if d > 0:
            asyncio.get_running_loop().call_later(d / 1000.0, flow.sendto, data)
        else:
            flow.sendto(data)


def dump():
    out = dict(stats)
    out["config"] = dict(cfg)
    out["timeline"] = timeline
    tmp = STATS + ".tmp"
    with open(tmp, "w") as f:
        json.dump(out, f, indent=1)
    os.replace(tmp, STATS)


async def ticker():
    last_t, last_u, nxt = 0, 0, 0.5
    while True:
        load_cfg()
        await asyncio.sleep(0.05)
        el = time.monotonic() - t0
        if el >= nxt:
            nxt += 0.5
            timeline.append([round(el, 2), stats["tcp_s2c_bytes"] - last_t, stats["udp_s2c_bytes"] - last_u])
            last_t, last_u = stats["tcp_s2c_bytes"], stats["udp_s2c_bytes"]
            dump()


async def main():
    load_cfg()
    loop = asyncio.get_running_loop()
    server = await asyncio.start_server(on_tcp, HOST, LISTEN)
    await loop.create_datagram_endpoint(Front, local_addr=(HOST, LISTEN))
    stop = asyncio.Event()
    for s in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(s, stop.set)
    t = asyncio.ensure_future(ticker())
    print(f"relay {HOST}:{LISTEN} -> {HOST}:{TARGET} (tcp+udp)", flush=True)
    await stop.wait()
    t.cancel()
    server.close()
    dump()


asyncio.run(main())
