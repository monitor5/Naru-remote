#!/usr/bin/env python3
"""Userland TCP+UDP relay with a shaped 'link' for poor-network tests (no sudo).

Extends scripts/bench/relay.py (same CLI: LISTEN TARGET CTL STATS, same stats keys) with:
  tcp_stall   true: stop forwarding TCP in both directions WITHOUT closing (half-dead path as the
              client application sees it; the relay's kernel still ACKs, so TCP keepalive will
              NOT fire - this models "no RDP data arrives", not a kernel-level blackhole).
              New TCP connections are accepted but not forwarded while stalled.
  rate_kbps   server->client link capacity shared by TCP and UDP (0 = unlimited).
  queue_ms    router queue for UDP at that rate (default 150 ms); excess datagrams dropped.
  tcp_loss    probability per 1448-byte s->c segment of a 'loss'. A TCP proxy cannot drop
              bytes, so a loss is emulated as head-of-line blocking: the stream pauses for
              one RTT + 5 ms (fast retransmit), or for max(200 ms, 2 RTT) for 1 in 10 losses
              (retransmission timeout). RTT = 2 * tcp_delay_ms. This is a model, not real TCP.
  udp_loss, udp_delay_ms, tcp_delay_ms, udp_drop, tcp_kill: as relay.py.
  tcp_stall_s2c / tcp_stall_c2s   one-way stall (only that direction stops), else as tcp_stall.
  tcp_refuse  true: new TCP connections are closed at once (server port down / RST).
  tcp_jitter_ms  extra random delay 0..N ms per chunk, both directions (order is kept).
(scripts/bench/net copy of build/research-engine/relay2.py, liveness work: liveness.md)
"""
import asyncio, json, os, random, signal, sys, time

LISTEN, TARGET, CTL, STATS = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3], sys.argv[4]
HOST = "127.0.0.1"
MSS = 1448
cfg = {"udp_drop": False, "udp_loss": 0.0, "udp_delay_ms": 0, "tcp_delay_ms": 0, "tcp_kill": 0,
       "tcp_stall": False, "rate_kbps": 0, "queue_ms": 150, "tcp_loss": 0.0,
       "tcp_stall_s2c": False, "tcp_stall_c2s": False, "tcp_refuse": False, "tcp_jitter_ms": 0}
writers = set()
cfg_mtime = None
t0 = time.monotonic()
stats = {"tcp_c2s_bytes": 0, "tcp_s2c_bytes": 0, "udp_c2s_bytes": 0, "udp_s2c_bytes": 0,
         "udp_c2s_pkts": 0, "udp_s2c_pkts": 0, "udp_dropped": 0, "udp_queue_dropped": 0,
         "tcp_connections": 0, "tcp_hol_events": 0, "tcp_hol_ms": 0.0, "udp_flows": 0, "events": []}
timeline = []
link = {"free_at": 0.0}  # s->c link: time the link is free again
stall_changed = None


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
        new = json.load(open(CTL))
    except Exception:
        return
    kill = new.get("tcp_kill", 0) != cfg.get("tcp_kill", 0)
    was_stalled = cfg["tcp_stall"] or cfg["tcp_stall_s2c"] or cfg["tcp_stall_c2s"]
    cfg.update(new)
    if kill:
        for w in list(writers):
            try:
                w.transport.abort()
            except Exception:
                pass
        stats["tcp_kills"] = stats.get("tcp_kills", 0) + 1
    if was_stalled and stall_changed:
        stall_changed.set()
    stats["events"].append([round(time.monotonic() - t0, 3), dict(cfg)])


def stalled(direction):
    return cfg["tcp_stall"] or (direction is not None and cfg.get("tcp_stall_" + direction, False))


async def unstalled(direction=None):
    global stall_changed
    while stalled(direction):
        if stall_changed is None or stall_changed.is_set():
            stall_changed = asyncio.Event()
        try:
            await asyncio.wait_for(stall_changed.wait(), 0.1)
        except asyncio.TimeoutError:
            pass


def link_send_time(nbytes, now):
    """reserve the s->c link for nbytes; returns the time the last bit leaves"""
    r = cfg["rate_kbps"]
    if r <= 0:
        return now
    start = max(now, link["free_at"])
    link["free_at"] = start + nbytes * 8.0 / (r * 1000.0)
    return link["free_at"]


# ---------------------------------------------------------------- TCP
async def pipe(reader, writer, key, s2c):
    loop = asyncio.get_running_loop()
    d = "s2c" if s2c else "c2s"
    q = asyncio.Queue(maxsize=64)  # bounded: backpressure towards the sender
    hol = [0.0]

    async def sender():
        while True:
            item = await q.get()
            if item is None:
                break
            due, data = item
            dt = due - loop.time()
            if dt > 0:
                await asyncio.sleep(dt)
            await unstalled(d)
            try:
                writer.write(data)
                await writer.drain()
            except (ConnectionError, OSError):
                break

    st = asyncio.ensure_future(sender())
    try:
        while True:
            await unstalled(d)
            data = await reader.read(65536)
            if not data:
                break
            await unstalled(d)
            stats[key] += len(data)
            now = loop.time()
            delay = cfg["tcp_delay_ms"] / 1000.0
            if cfg["tcp_jitter_ms"] > 0:
                delay += random.random() * cfg["tcp_jitter_ms"] / 1000.0
            if s2c:
                due = now
                for off in range(0, len(data), MSS):
                    seg = data[off:off + MSS]
                    due = link_send_time(len(seg), now)
                    if cfg["tcp_loss"] > 0 and random.random() < cfg["tcp_loss"]:
                        rtt = 2 * delay
                        pause = (rtt + 0.005) if random.random() >= 0.1 else max(0.2, 2 * rtt)
                        hol[0] = max(hol[0], due) + pause
                        stats["tcp_hol_events"] += 1
                        stats["tcp_hol_ms"] += pause * 1000
                due = max(due, hol[0])
                await q.put((due + delay, data))
            else:
                await q.put((now + delay, data))
    except (ConnectionError, OSError):
        pass
    finally:
        await q.put(None)
        try:
            await st
        except Exception:
            pass
        try:
            writer.close()
        except Exception:
            pass
        writers.discard(writer)


async def on_tcp(creader, cwriter):
    stats["tcp_connections"] += 1
    if cfg["tcp_refuse"]:
        cwriter.transport.abort()
        return
    await unstalled()
    try:
        sreader, swriter = await asyncio.open_connection(HOST, TARGET)
    except OSError:
        cwriter.close()
        return
    writers.update((cwriter, swriter))
    await asyncio.gather(pipe(creader, swriter, "tcp_c2s_bytes", False),
                         pipe(sreader, cwriter, "tcp_s2c_bytes", True))


# ---------------------------------------------------------------- UDP
def lose():
    if cfg["udp_drop"]:
        return True
    return cfg["udp_loss"] > 0 and random.random() < cfg["udp_loss"]


class ServerSide(asyncio.DatagramProtocol):
    def __init__(self, front, client_addr):
        self.front, self.client_addr = front, client_addr

    def datagram_received(self, data, addr):
        stats["udp_s2c_pkts"] += 1
        stats["udp_s2c_bytes"] += len(data)
        if lose():
            stats["udp_dropped"] += 1
            return
        loop = asyncio.get_running_loop()
        now = loop.time()
        if cfg["rate_kbps"] > 0 and link["free_at"] - now > cfg["queue_ms"] / 1000.0:
            stats["udp_queue_dropped"] += 1
            return
        due = link_send_time(len(data), now) + cfg["udp_delay_ms"] / 1000.0
        dt = due - now
        if dt > 0:
            loop.call_later(dt, self.front.sendto, data, self.client_addr)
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
    print(f"relay2 {HOST}:{LISTEN} -> {HOST}:{TARGET} (tcp+udp)", flush=True)
    await stop.wait()
    t.cancel()
    server.close()
    dump()


asyncio.run(main())
