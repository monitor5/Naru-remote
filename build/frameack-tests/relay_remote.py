#!/usr/bin/env python3
"""Userland TCP delay relay in front of a REMOTE host (no sudo, no system network changes).
Same delay model as build/research-engine/relay2.py (per-direction fixed delay, s->c rate limit),
TCP only (RDP-UDP is not relayed: use /multitransport:tcp-only).

  relay_remote.py LISTEN_PORT TARGET_HOST TARGET_PORT DELAY_MS_EACH_WAY [RATE_KBPS] [STATS_JSON]
Listens on 127.0.0.1 only.
"""
import asyncio, json, signal, sys, time

LISTEN, HOST, PORT = int(sys.argv[1]), sys.argv[2], int(sys.argv[3])
DELAY = float(sys.argv[4]) / 1000.0
RATE = float(sys.argv[5]) if len(sys.argv) > 5 else 0.0
STATS = sys.argv[6] if len(sys.argv) > 6 else None
MSS = 1448
st = {"s2c": 0, "c2s": 0, "conns": 0, "t": []}
link = {"free": 0.0}
t0 = time.monotonic()


async def pipe(reader, writer, s2c):
    loop = asyncio.get_running_loop()
    q = asyncio.Queue(maxsize=64)

    async def sender():
        while True:
            item = await q.get()
            if item is None:
                break
            due, data = item
            dt = due - loop.time()
            if dt > 0:
                await asyncio.sleep(dt)
            try:
                writer.write(data)
                await writer.drain()
            except (ConnectionError, OSError):
                break

    task = asyncio.ensure_future(sender())
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            now = loop.time()
            st["s2c" if s2c else "c2s"] += len(data)
            due = now
            if s2c and RATE > 0:
                start = max(now, link["free"])
                link["free"] = start + len(data) * 8.0 / (RATE * 1000.0)
                due = link["free"]
            await q.put((due + DELAY, data))
    except (ConnectionError, OSError):
        pass
    finally:
        await q.put(None)
        try:
            await task
        except Exception:
            pass
        try:
            writer.close()
        except Exception:
            pass


async def on_conn(cr, cw):
    st["conns"] += 1
    try:
        sr, sw = await asyncio.open_connection(HOST, PORT)
    except OSError:
        cw.close()
        return
    await asyncio.gather(pipe(cr, sw, False), pipe(sr, cw, True))


async def ticker():
    last = 0
    while True:
        await asyncio.sleep(0.5)
        st["t"].append([round(time.monotonic() - t0, 1), st["s2c"] - last])
        last = st["s2c"]
        if STATS:
            json.dump(st, open(STATS, "w"))


async def main():
    loop = asyncio.get_running_loop()
    srv = await asyncio.start_server(on_conn, "127.0.0.1", LISTEN)
    stop = asyncio.Event()
    for s in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(s, stop.set)
    t = asyncio.ensure_future(ticker())
    print(f"relay 127.0.0.1:{LISTEN} -> remote, {DELAY*2000:.0f} ms RTT added", flush=True)
    await stop.wait()
    t.cancel()
    srv.close()
    if STATS:
        json.dump(st, open(STATS, "w"))


asyncio.run(main())
