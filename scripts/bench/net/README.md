# Bad-network test rig (no sudo)

These scripts are the permanent home of the research rig from `build/research-engine/` (roadmap WP0). The originals there are kept. Everything runs in user space: a TCP+UDP relay sits between the client (`naru-probe`) and a local test server, and degrades the "link" on command. Results go to `build/liveness/out/` and `build/net-bench/`. Design notes and measurements are in `build/handoff/liveness.md`.

| File | What it does |
|---|---|
| `relay2.py` | Relay: `relay2.py LISTEN TARGET CTL.json STATS.json`. It re-reads `CTL.json` whenever the file changes. Keys: `tcp_stall` (stop forwarding both ways without closing), `tcp_stall_s2c`, `tcp_stall_c2s` (one-way), `tcp_kill` (counter; each change aborts all TCP connections), `tcp_refuse` (new connections closed at once), `tcp_delay_ms`, `tcp_jitter_ms`, `tcp_loss` (head-of-line model, see the file header), `udp_drop`, `udp_loss`, `udp_delay_ms`, `rate_kbps`, `queue_ms` |
| `liveness-scenario.sh` | One scenario: starts its own relay, applies timed events, runs `naru-probe --liveness`, then runs `analyze.py` |
| `analyze.py` | Measures fault → "reconnecting", heal → "connected" and the first frame |
| `stall-test.sh` | The original stall test (ports 35200/35201) |
| `impair_matrix.py` | Loss and bandwidth matrix, using the bench client (`SET=loss` or `SET=cap`) |

The test servers are `scripts/test-gfx-server.sh PORT …` (the shared test bench) and, for liveness work, `build/liveness/server.sh PORT [--hb 1] [--static] [--udp]`. The second is a private build with Heartbeat PDUs like Windows 11 (period 1 s) and an optional desktop that never changes. Its build script is `build/liveness/build-server.sh`. Use ports 35400–35499 for liveness work. Stop only the servers and relays you started.

The liveness machinery is **off by default**. Run with `NARU_LIVENESS=1` to test it.

## Scenarios

The runner is `scripts/bench/net/liveness-scenario.sh NAME SECS SERVER_PORT RELAY_PORT EVENT… -- PROBE_OPTS -- RDP_OPTS`. An event is written `T:ACTION`:

| Scenario | Events |
|---|---|
| Blackhole (half-dead TCP: nothing arrives, nothing closes) | `6:{"tcp_stall": true}` [`30:{"tcp_stall": false}`] |
| One-way blackhole | `6:{"tcp_stall_s2c": true}` or `6:{"tcp_stall_c2s": true}` |
| Blackhole during reconnect (the attempt hangs) | `6:{"tcp_kill": 1, "tcp_stall": true}` `40:{"tcp_stall": false}` |
| Server down (refused) | `6:{"tcp_kill": 1, "tcp_refuse": true}` `30:{"tcp_refuse": false}` |
| Server freeze | `SERVER_PID=… ` and `6:SIGSTOP` `30:SIGCONT` |
| UDP path death (whole path) | transport `udp`, `6:{"tcp_stall": true, "udp_drop": true}` |
| UDP only | `6:{"udp_drop": true}` |
| Latency / jitter / loss / bandwidth | `0:{"tcp_delay_ms": 150, "tcp_jitter_ms": 40, "tcp_loss": 0.02}`, `rate_kbps` |
| Flapping | `5:flap:ON:OFF:UNTIL` (stall ON s, flow OFF s, until UNTIL s) |
| Client network events (simulated `NWPathMonitor` / sleep) | probe options `--net-at T down\|up\|changed\|wake\|sleep` |

Real interface changes (Wi-Fi ↔ hotspot, sleep/wake, VPN off/on) cannot be scripted safely on a developer Mac. Run them by hand; the checklist is in `liveness.md`.

A real kernel-level path loss, where not even TCP ACKs come back, cannot be produced without `pf`/sudo. Here the relay's kernel still acknowledges data. That case is covered by the kernel tier (`TCP_CONNECTION_INFO`, `TCP_RXT_CONNDROPTIME`) and the real-world checks.
