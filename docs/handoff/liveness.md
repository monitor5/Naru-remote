# Link liveness, connect deadlines, network awareness, input safety (WP0–WP3)

Status 2026-12-17 22:0x KST, liveness agent. Code is done and `swift build` passes. **The liveness machinery is OFF by default** (orchestrator's order, 21:2x) until it has been checked on the real host. Turn it on with `NARU_LIVENESS=1` in the environment or `defaults write <bundle id> NaruLiveness -bool YES`; `NARU_LIVENESS=0` forces it off. With the switch off the engine behaves as before: FreeRDP's `client_auto_reconnect_ex`, no watchdog, no probes, no I/O wrappers, network events ignored. The input-safety part (§7) is **always on**. It does not depend on the switch.

No engine patch was needed: everything uses public FreeRDP API (`freerdp_set_io_callbacks`, `instance->heartbeat`, `freerdp_reconnect`, `freerdp_get_state`). **There is no 0017.**

## 1. Files

| File | What |
|---|---|
| `Sources/NaruEngine/naru_liveness.c/.h` (new) | Detection (protocol-thread tick), watchdog thread (attempt deadlines), our reconnect loop, network events, stats |
| `Sources/NaruEngine/naru_input.c/.h` (new) | Input ring overflow policy plus the "sent state" of held keys and buttons (pure logic, unit-tested) |
| `Sources/NaruEngine/naru_session.c` | Hooks, each marked `liveness` / `input safety`: init/destroy, watchdog start, pre_connect, prompts excluded from deadlines, the main loop (finite wait + tick, our reconnect loop when the switch is on), first-connect deadline, push/drain/discard via naru_input |
| `naru_internal.h`, `naru_stats.c` | `struct naru_liveness* live`, `input_sent`, queue counters; `naru_session_get_stats` fills the new fields |
| `include/NaruRDP.h` (append-only) | `naru_disconnect_info.network_failure`; `naru_stats` 5th revision (`last_rx_ms_ago`, `probe_rtt_ms`, `liveness_state`) and 6th (`input_queue_len/max`, `input_wait_max_ms`, `input_dropped`, `input_evicted`, `input_resyncs`); `naru_liveness_info` + `naru_session_get_liveness`; `naru_net_event` + `naru_session_network_event`; `naru_liveness_is_enabled` |
| `Sources/NaruSession/NetworkMonitor.swift` (new) | `NWPathMonitor` (default path, any interface) + NSWorkspace sleep/wake, classified into up / down / changed / sleep / wake, delivered on main |
| `Sources/NaruSession/RDPSession+Liveness.swift` (new) | Forwards events to the engine (only when the switch is on), HUD "Link" row, localized engine reconnect statuses |
| `RDPSession.swift` (3 hook lines) | `DisconnectReason.networkFailure`; start/stop the network watch; HUD row |
| `SessionWindowController.swift` | A `networkFailure` disconnect retries with a fresh engine session after 2/4/8/16/30 s, and on the next path up/changed/wake; the status text is localized; timers and observers are cleaned up in teardown/reconnect |
| `Strings.swift`, `Resources/{en,ko}.lproj/Localizable.strings` | 4 strings |
| `Tools/naru-probe/main.swift` | `--liveness` (one line per second in every state), `--net-at T up/down/changed/sleep/wake`, `--key-at T HEX down/up`, `--button-at T down/up`, `--moves-at T N`, an `epoch` line, "frame: first after connect", `inq=…` in the stats line |
| `scripts/bench/net/` (new) | WP0 rig: `relay2.py` (+ one-way stall, refuse, jitter), `liveness-scenario.sh`, `analyze.py`, `stall-test.sh`, `impair_matrix.py`, `README.md`. The originals in `build/research-engine/` are kept |
| `build/liveness/` | Test servers (`build-server.sh` + `srv-liveness.patch`: heartbeat 1 s like Windows, optional static desktop; `server.sh`), scenario batches (`final.sh`, `fp.sh`, `cycles.sh`, `input-e2e.sh`), `input-test/` (unit test), results in `out/` |

## 2. What Windows actually sends (real host, read-only, one session 21:08:03–21:09:34)

`Tools/winhost/logs/liveness-idle-1.log`: Windows 11 (26300) idle desktop, TCP, `/network:auto`, `-clipboard`, 90 s.
- **Heartbeat PDUs every 1 s, the whole time**: 84 in 88 s, period=1, count1=8, count2=12. Gaps between them were 1.01–2.12 s. FreeRDP advertises support; the callback was empty, and is now `lv_server_heartbeat`.
- RTT Measure Requests are **not continuous**: about 45 at connect, then one more 80 s later.
- The largest gap with no data from the server: 423 ms.
- **So on Windows, "nothing for several seconds" can never be a healthy idle desktop.** This is the basis of the verdict. Whether heartbeats continue while output is suppressed (window hidden) is not measured. To check (one short session): `--suppress-at`.
- The FreeRDP shadow test server sends no heartbeat. With `/network:auto` its continuous auto-detect still produces something every ≤1.8 s (measured on the static server).

## 3. Design

### 3.1 Evidence of life (protocol thread, every ≤250 ms tick while connected)
- Decrypted bytes read by the transport: a `ReadBytes` wrapper. It counts partial PDUs too, so a large frame trickling in over a slow link counts as life.
- The kernel's `tcpi_rxbytes` of the main socket (`TCP_CONNECTION_INFO`).
- The UDP tunnel's byte counter (patch 0003).
- Heartbeat PDUs. The callback records period, count1 and count2.

### 3.2 Probe
After `probe_after` of silence (3 s; 0.5 s for 15 s after a network event or wake), a **1×1 Refresh Rect** goes out. It is a two-level round trip:
1. The server's TCP must acknowledge it. We see this through `TCP_CONNECTION_INFO`: `snd_sbbytes` drains, or new bytes leave.
2. A server that answers Refresh Rect sends something back. Windows doesn't need to: its 1 s heartbeat answers implicitly.

Why not the others:
- ECHO (MS-RDPEECO) is server-initiated.
- Auto-detect RTT is server-initiated and not continuous on Windows.
- TLS KeyUpdate needs the SSL handle, which is not public, and Schannel behaviour is unknown.
- cliprdr and rdpdr round trips have side effects.
- Mouse or keyboard nudges would defeat the remote's idle lock.

### 3.3 Verdict: the link is declared dead when either holds
- (a) **Kernel**: our data has been unacknowledged by the server's TCP for `kernel_dead_after`:
  - normally max(dead_after, 3×RTO);
  - after a network event, clamp(max(4×RTT+1 s, 2×RTO), 2.5 s, 8 s).

  This is a real path loss: Wi-Fi gone, NAT mapping gone, route changed. Backstop: `TCP_RXT_CONNDROPTIME`=12 s is set on every socket (keepalive 5/2/3 is FreeRDP's own).
- (b) **Application**: the server is known to be alive-chatty (it sends heartbeats, or it answered a probe on a silent link before), two probes in a row went unanswered, and the silence is ≥ `dead_after`:
  - normally max(8 s, probe_after + 2×probe_timeout + 0.5 s), with probe_timeout = clamp(4×RTT+1 s, 2 s, 8 s), and with a heartbeat at least period+probe_timeout;
  - after a network event: 2×probe_timeout, but at least 3 heartbeat periods.

  RTT is max(kernel srtt, auto-detect RTT), so a 600 ms link gets ≈10.4–10.6 s (measured value of `dead_after`).
- **A static screen on a server that neither heartbeats nor answers probes is never declared dead by (b).** Only TCP evidence counts there. This is deliberate: we never mistake quiet for dead.
- Output suppressed (window hidden) keeps a separate "answers probes" flag.

### 3.4 On "dead"
- The sockets are shut down from our registry: `shutdown(2)`, never `close`, because FreeRDP owns the descriptors. The registry is filled by the `TCPConnect` wrapper and cleared under the same lock by the `TransportDisconnect` wrapper before FreeRDP closes them. Before a shutdown each entry is re-validated by its local and peer address, so a reused descriptor number cannot be hit.
- So no TLS close_notify, MCS disconnect PDU or blocked read can hang on a blackholed path, and the protocol loop goes straight into reconnecting.
- The UI sees `RECONNECTING` immediately: the same callback, measured < 1 ms after the verdict.

### 3.5 Attempt deadlines (watchdog thread `naru.liveness`, 200 ms)
- Per stage:
  - tcp/nego (DNS + TCP + X.224): 10 s, with FreeRDP's `TcpConnectTimeout` set to 8 s;
  - tls: 8 s;
  - nla: 10 s;
  - rdp (MCS … capabilities … finalization): 15 s.
- **Total 20 s.** Time spent in a certificate or credential prompt does not count.
- On expiry: shut the sockets down. If the attempt is still running 1.5 s later (no socket yet, e.g. DNS), `freerdp_abort_connect_context`. Our loop tells that from a user cancel by `user_abort` and resets the CANCELLED error before the next attempt.
- A deadline abort that crosses a late success is detected (`aborted`) and retried, instead of keeping a connection whose abort event is set.
- This is why one attempt hung for 144 s before: the TLS/X.224 read on a connection that the relay accepted and never answered has no deadline in FreeRDP. FreeRDP's own 9 s `ERRCONNECT_ACTIVATION_TIMEOUT` covers only part of the sequence.

### 3.6 Our reconnect loop (replaces `client_auto_reconnect_ex` when the switch is on)
- Entry conditions are the same as FreeRDP's: errinfo 0 or GRAPHICS_SUBSYSTEM_FAILED, auto-reconnect enabled, not rejected credentials, not a user cancel.
- First attempt at once. Back-off 0.5, 0.5, 2, 2, 2, 5×5, then 10 s.
- A network event (up, changed, wake) cuts the wait and tries now.
- **Network down: "waiting for network"**. No attempt is used up, and it never gives up while down.
- **Gives up only when both hold**: the profile's attempt count is reached, and 10 min of failing with the network up have passed. The disconnect is then reported as `network_failure`.
- After success the window does what it does after any auto-reconnect: it re-sends layout and scale.
- **Storm guard reconciled**: a death caused by the network (a liveness verdict, a deadline, or a network event < 20 s ago) does not count towards the 2/4/8 s "unstable" guard. Only server-closed connections do.

### 3.7 First connect
A first connect that died of the network mid-handshake ends quickly as `network_failure`. That means a deadline abort, or the server answered TCP and the handshake then died with ACTIVATION_TIMEOUT / TRANSPORT_FAILED / CONNECT_FAILED. The window then retries with a **fresh engine session** after 2/4/8/16/30 s, and on the next path change or wake.

Refused, unreachable or unknown hosts, credentials, certificates and protocol errors stay a normal error with no retry.

Measured on purpose: `freerdp_reconnect` after a failed `freerdp_connect` comes back "connected" but without PostConnect, so without gdi and graphics (0 frames). That is why the first-connect retry is a fresh session.

### 3.8 Network / sleep (Swift `NetworkMonitor`)
- One `NWPathMonitor` (default path, every interface, including utun/Tailscale). Its updates become a summary (satisfied, plus a signature of interface names and types, gateways, v4/v6/DNS and expensive/constrained flags):
  - satisfied → unsatisfied: **down**;
  - unsatisfied → satisfied: **up**;
  - satisfied with a different signature: **changed** (Wi-Fi ↔ hotspot, VPN up/down, gateway change).
- NSWorkspace sends `willSleep` (logged only; the session stays on the server and ARC brings it back) and `didWake`.
- Engine reaction:
  - down/changed/wake: accelerated thresholds for 15 s and a probe now;
  - up/changed/wake: a waiting reconnect tries now;
  - down: the reconnect loop waits.
- A Tailscale route change that does not change the default path is caught by the engine's own probe, so WP1 is the root fix and WP3 an accelerator.
- All "reconnect now" decisions inside an engine session go through one place: the protocol thread's loop, either `naru_liveness_tick` → reconnect, or the loop's wait being cut by the poke event.
- The codec agent's `noteVideoCodec()` quiet reconnect replaces the whole engine session, so it cannot race the engine's loop: it only acts while `.connected`, and liveness reconnects are `.reconnecting`.
- The window-level fresh-session retry acts only while `.disconnected` and `session == nil`.

## 4. Measurements (local, `NARU_LIVENESS=1`, `build/liveness/final.sh`; times from the fault / heal event)

Server: `build/liveness/server.sh 35410 --hb 1 --udp` (30 fps AVC420, heartbeat 1 s like Windows). The client goes through relay2. Before = research-engine-roadmap.md §1.

| Scenario | Before | Fault → "reconnecting" | Heal → connected / first frame |
|---|---|---|---|
| Blackhole, never heals (F01) | **0 fps "connected" 39 s+ (forever)** | **8.17 s** | — (attempts every ~10 s, cut by the deadline) |
| Blackhole 24 s (F02) | forever | 8.10 s | 0.08 / 0.14 s |
| One-way s→c (F03) | forever | 8.11 s | 0.09 / 0.15 s |
| One-way c→s (F04) | — | not detected (server data keeps arriving; see §6) | — |
| Kill + blackhole during reconnect, heal at 40 s (F05) | **one attempt hung 144 s** | 0.08 s (RST) | 0.09 / 0.14 s; attempts cut at 10.1 s each |
| Server frozen (SIGSTOP 24 s) (F06) | forever | 8.02 s | 0.05 / 0.11 s |
| UDP + TCP path death, heal at 40 s (F07) | 16.5 s freeze, then the attempt hung until the heal (34 s gap) | 8.09 s | 0.09 / 0.14 s |
| UDP only dead (F08) | 14.7–16.5 s | 14.7 s (FreeRDP's RDP-UDP timeout; WP4 is not mine) | (reconnects on TCP) |
| Server refuses (port closed) 24 s (F09) | 97 s, then gives up | 0.08 s | 3.13 / 3.17 s (back-off) |
| Blackhole + network down at +1 s, up at +26 s (F10) | — | **3.4 s** (accelerated) | stays "waiting for network" (0 attempts used); 0.04 s after "up" |
| Blackhole + "path changed" at +1 s (F11) | — | **3.08 s** | 0.08 / 0.12 s |
| Blackhole + "did wake" at +1 s (F12) | — | **3.09 s** | 0.10 / 0.14 s |
| Healthy link + changed, wake, down, up (F13) | — | 0 reconnects (heartbeats answer the probes) | — |
| Flapping 2 s stalled / 3 s flowing × 11 (F14) | — | **0 reconnects** (no flapping) | — |
| Flapping 10 s / 5 s × 5 (F15) | — | 8.1–8.8 s each, 5 reconnects, **not counted as a storm** | 0.15–0.69 / 0.21–0.76 s |
| RTT 600 + 2 % loss, blackhole 30 s (F16) | — | 10.25 s (dead_after adapts: 10.4 s) | 4.87 / 6.73 s (back-off + 600 ms RTT handshake) |
| Silent server (static, no heartbeat, no auto-detect), blackhole (F17) | — | not detected, by design; 0 false positives over 90 s | — |
| First connect, blackhole in tcp/nego (F18) | **hangs** | ends at 12.1 s (our 10 s stage deadline) as network_failure → window retries a fresh session | — |
| First connect, blackhole in tls / nla / rdp (F19–F21) | ended by FreeRDP's 9 s activation wait | 9.0 / 12.0 / 8.5 s, network_failure | — |
| Reconnect attempts under blackhole, NLA server, RTT 100 (F22, F23) | **one attempt hung 144 s** | each attempt cut at **10.1 s** (stage tcp/nego) | 1.11 / 1.48 s |

Notes:
- Stalls after a kill hit the new attempts in the tcp/nego stage: the relay accepts but forwards nothing. For tls/nla/rdp stalls FreeRDP's own 9 s activation wait fired first, so our tls/nla/rdp limits (8/10/15 s) were never the ones that triggered in these tests. They are a backstop.
- **Switch OFF** (`NARU_LIVENESS=0`, same blackhole as F01): "connected", 0 fps, no reconnect for 19 s until the run ended. Identical to before.

**False positives (10 min each, `fp.sh`, parallel): 0 reconnects in every run.**

| Link | Server | Largest rx gap | dead_after | Probes |
|---|---|---|---|---|
| direct | static desktop + heartbeat | 1.0 s | 8.0 s | 0 |
| RTT 300 ±60 ms jitter, 2 % loss (model) | static + heartbeat | 1.4 s | 8.5 s | 0 |
| RTT 600, 2 % loss | static + heartbeat | 1.4 s | 10.4 s | 0 |
| RTT 600, 2 % loss | static, **no heartbeat** | 1.8 s (auto-detect) | 10.6 s | 0 |
| RTT 600, 2 % loss, 1 Mbit/s | 30 fps stream + heartbeat | 1.2 s | 10.6 s | 0 (6674 frames) |

Real Windows with the final build: **not yet**. The orchestrator stopped all real-host sessions at 21:3x because the user is on the host. See §8.

## 4b. Sanitizers, leaks, threads
- **ASan** probe (`swift build --sanitize=address`; facade instrumented, FreeRDP not): flapping 10 s / 4 s, 5 liveness reconnects with socket shutdown from the watchdog and the tick, plus the 4 input-safety scenarios. **0 reports.** `naru.rdp` threads at exit: 0.
- **TSan** probe with `--hammer-all` (stats, input, resize and suppress hammered from another thread) through 4 liveness reconnects: **0 ThreadSanitizer warnings.**
- **30 blackhole/heal cycles in one session** (`cycles.sh`: 10 s stall / 5 s flow, under `leaks --atExit`): see §4c.

## 4c. 30 blackhole/heal cycles, one session (`build/liveness/cycles.sh`)
- 30 cycles of 10 s blackhole / 5 s flow against the heartbeat server.
- **30 × "reconnecting", 30 × connected again.** The storm guard never fired (network cause).
- `leaks --atExit`: **0 leaks** (9830 nodes, 4.9 MB live at exit).
- 47 samples every 10 s:
  - threads 9–14 while running, 5 at exit (`naru.rdp` 0);
  - fds 62 (connected) / 78 (attempt in flight), no growth, 22 at exit;
  - RSS steady at 86–91 MB after the first connect.

## 5. Real-world checks (for the user; cannot be scripted safely here)

Run with `NARU_LIVENESS=1 open dist/Naru.app` (or the user default). Watch the HUD "Link" row.
1. **Wi-Fi → phone hotspot** while connected and moving the mouse: expected "reconnecting" within ~3 s, picture back ≤ 2 s after the hotspot is up. Same session (open apps kept).
2. **Close the lid 10 min, then open**: expected "reconnecting" within ~3 s of wake if the link died, or no change if it survived. Picture ≤ 5 s.
3. **Tailscale off → on** during a session: off gives "reconnecting / waiting for network" (if the host is only reachable via Tailscale); on gives back within ~2 s.
4. **Wi-Fi off 2 min, then on**: "waiting for network" the whole time (no attempts used, never gives up), back ≤ 2 s after on.
5. **Static desktop 30 min, no input**: 0 reconnects (HUD Reconnects stays empty).
6. **Train or cellular** use 30 min: no "connected but frozen" period longer than ~8 s.

## 6. Limits / not done
- One-way c→s loss, where the server keeps sending: not detected by us. The server's data proves the link "alive". Windows ends such a session on its own side after its timeout, and we then reconnect. A real kernel-level c→s loss is caught by the kernel tier (our data unacked).
- A server that never heartbeats and never answers Refresh Rect, with a frozen-but-ACKing server or middlebox: not detected (static quiet must never count as dead). Windows heartbeats, so this does not apply to Windows.
- Kernel-level blackhole (no ACKs at all) cannot be produced without pf/sudo. The kernel tier was reasoned and checked against `TCP_CONNECTION_INFO` values, not reproduced; real-world checks 1–4 cover it.
- `TCP_RXT_CONNDROPTIME` applies to sockets opened through our `TCPConnect` wrapper, which includes the gateway's. Not checked with a real gateway.
- WP4 (UDP-only stall → faster TCP fallback) and WP5 are not mine. F08 shows FreeRDP's 14.7 s.
- The Swift `NetworkMonitor.classify` is pure but has no unit test target in the package. It is exercised through the engine via the probe's `--net-at`.

## 7. Input safety (always on, independent of the liveness switch)

Verified in code before fixing:
1. `naru_cmd_push` dropped the **newest** event when the 2048-entry ring was full, so a key-up or button-up arriving during a stall could be lost and the key stays down remotely.
2. `naru_cmd_clear_input` (on RECONNECTING and after a reconnect) threw away queued input without telling the server that held keys and buttons are up.
3. Pushes while not connected are dropped. This includes button-ups that `SessionWindowController.inputSession` drops while not `.connected`.

Now (`naru_input.c`, pure logic):
- **Full ring**:
  - a move is dropped (moves also coalesce);
  - any other event first evicts the oldest queued move;
  - a release then evicts the oldest press;
  - a press with no room is dropped, which holds nothing down;
  - only if the ring is entirely releases is the new release dropped, and then a resync is flagged.
  - **A release is never silently lost.**
- **Sent state** (protocol thread): which scancodes (incl. extended), Unicode keys, mouse buttons and X-buttons the server was told are down, the last pointer position and the last focus/lock state.
- **Resync**: after a discard (reconnect), after a release that was refused while not connected, or after an overflow drop, the next drain first sends an up for everything held, then a focus-in with the last lock-key state, before any new input. Resyncs are counted.
- **Stats** (`naru_stats` 6th revision): `input_queue_len`, `input_queue_max`, `input_wait_max_ms`, `input_dropped`, `input_evicted`, `input_resyncs`. Also in the probe's stats line (`inq=…`).

Tests:
- `build/liveness/input-test/run.sh`: standalone, no network, no FreeRDP library, built with ASan+UBSan. **33 checks, 0 failures.**
  - Covers classification, coalescing, every full-ring path, and 200 000 random pushes with a slow consumer: releases in 74 922 = out 74 922 (22 519 dropped, 34 447 evicted, none of them releases).
  - The sent state releases 199 held keys in 4 passes and puts the focus-in last.
- `build/liveness/input-e2e.sh`, using `hs-server` from build/hostsetup-tests (unmodified) on :35450, which logs every key and button event it receives. Every scenario ends with **every down matched by an up** on the server, also with the ASan probe:
  - IN1: key and button held, blackhole 5 s, released during the blackhole.
  - IN2: link killed while held, released while reconnecting (the ups were never queued; the resync after the reconnect sent them).
  - IN3: killed while held, still held after the reconnect.
  - IN4: 3000 moves and 3000 wheel steps flooded, then the ups (dropped 2096–2672, evicted 1088–1280, ups delivered).
- Caveat: with relay2 the protocol thread is never blocked (the relay's kernel accepts our writes), so the ring fills only from bursts. The waits measured stayed ≤ 57 ms.

## 8. What the orchestrator must check on the real host before turning liveness on (`NARU_LIVENESS=1`)

All read-only, single monitor, `-clipboard`, while the user is not on the host:
1. **Idle false positive**: one session of ~4 min (refresh the LOCK; probe.sh treats > 5 min as stale) with a static desktop: `NARU_LIVENESS=1 Tools/winhost/probe.sh lv-idle --seconds 240 --liveness -- /gfx:AVC444:on,AVC420:on /network:auto /multitransport:tcp-only -clipboard`. Expect `deaths=0`, `hb=1s/…` rising, `rx_ago` < 2.5 s throughout.
2. **Same with output suppressed** (hidden window): add `--suppress-at 5`. Does Windows keep sending heartbeats while suppressed? If not, expect probes (`probes=a/b`) and still `deaths=0`. A death here means "answers while hidden" was learned wrongly; report it.
3. **UDP transport** (`/multitransport:udp`): 2 min idle, `deaths=0` (heartbeats come over TCP).
4. **Blackhole through our own relay** in front of the host (TCP only, allowed): `scripts/bench/net/liveness-scenario.sh lv-real-stall 45 <host port via a local relay target> …`. Note that relay2 targets 127.0.0.1 only, so this needs a 1-line HOST change or a local port-forward. Expect reconnecting ≈ 8 s after the stall and back in < 1 s after the heal, the **same Windows session** (open apps kept), and the window's size and scale unchanged after the reconnect.
5. **The app** (`NARU_LIVENESS=1` or the user default): HUD "Link" row shows `ok · rx … ms ago`; the reconnecting card shows the localized attempt text; after "Reconnect" the layout and scale are re-sent as usual.
6. Then the user's real-world list (§5): Wi-Fi → hotspot, lid closed 10 min, Tailscale off/on, Wi-Fi off 2 min, 30 min static desktop.

## 9. Requests / notes for other owners
- **HUD / chrome**: the "Link" row exists (`L10n.hudLink`). The reconnecting card shows "Waiting for network…" / "Reconnecting… (attempt N)" from the engine. A dedicated visual for "waiting for network" is not done.
- **Codec agent**: no change to `noteVideoCodec()`. It cannot double-trigger with liveness, because it acts only while `.connected`.
- **WP4 owner**: `naru_liveness_tick` is the place to add "tunnel bytes stalled while TCP heartbeats continue → reconnect TCP-only". Evidence is already sampled there: `udp_in_prev` and heartbeats.
- Windows sends `count2=12` (reconnect after 12 missed heartbeats). Our 8 s is earlier. Spec-wise that is allowed (it is the client's choice), but note it.

## 10. Left / not verified
- No real-Windows run with liveness on: real-host sessions were stopped by the orchestrator. One read-only idle measurement (heartbeats) was made before that.
- Real interface change, sleep/wake and kernel-level blackhole: not reproducible here (§5, §6).
- Swift `NetworkMonitor` has no package unit-test target. Its classify function is trivial; the event → engine path was tested with `--net-at`.
- The window-level fresh-session retry (`scheduleNetworkRetry`) and the auto-reconnect on a network event were not run in the GUI (no on-screen tests this round).
