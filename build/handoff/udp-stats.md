# Handoff: UDP transport verification (Job A) + engine statistics API (Job B)

Written when the agent was stopped early. Paths are relative to the project root unless absolute.
Nothing here has been tested against a real Windows host.

## Status at a glance

| Item | State |
|---|---|
| A1. UDP tunnel up on localhost (sfreerdp-server `--udp` + naru-probe) | DONE (measured) |
| A1. Root cause of "nothing listens on UDP" | DONE (measured + code) |
| A2. Proof that graphics / DVCs flow over UDP; `udp` vs `udp-preferred` | NOT DONE (tunnel is up, but the sample server has no GFX and its only DVC, ECHO, had no client listener) |
| A2. UDP dies mid-session | NOT MEASURED (behaviour read from code only) |
| A2/A3. Setup-latency table | PARTLY (two data points measured, rest not) |
| A3. Default recommendation + option strings | DONE as analysis (see below), not all variants run |
| A4. RD Gateway | DONE from code |
| GFX-capable headless test server (shadow + test-pattern subsystem) | IN PROGRESS: source written in private copy, NEVER COMPILED |
| `scripts/test-udp.sh` | NOT STARTED |
| B. `naru_stats` API, `naru_stats.c`, header section, probe output | NOT STARTED (design + FreeRDP sources identified below) |
| Patches under `patches/` | none created |

No file under `Sources/` was modified by me. `vendor/FreeRDP` was not touched.

## Job A: what is established

### Why `sfreerdp-server --udp` did not listen (measured)

The server-side UDP listener is not opened at startup. It is opened lazily, per connection, by
`multitransport_server_start_tunnel()` -> `multitransport_server_route_flow()` ->
`udplistener_add_flow_on_address()` (`libfreerdp/core/multitransport_server.c` ~L190-300), bound to the
local address/port of that TCP connection. So `lsof -iUDP` shows no socket on an idle server; that is normal.
The `SFREERDP_BIND=127.0.0.1` patch does not break it (listener binds to the TCP connection's local address).

It is only opened if Soft-Sync survived GCC negotiation:
`multitransport_server_has_tunnel()` requires `MultitransportFlags & SOFTSYNC_TCP_TO_UDP`.
- Server `--udp` sets `TRANSPORT_TYPE_UDP_FECR | SOFTSYNC_TCP_TO_UDP` (`server/Sample/sf_udp.c`).
- `gcc_read_client_multitransport_channel_data()` does `settings->MultitransportFlags &= remoteFlags`.
- The client's default when NO `/multitransport` option is given is `MultitransportFlags = TRANSPORT_TYPE_UDP_FECR`
  only, with `SupportMultitransport = TRUE` and `SupportMultitransportUdp = TRUE` (`libfreerdp/core/settings.c` ~L1151-1159).
  No Soft-Sync bit.
- Result: Soft-Sync is masked off, the server takes the legacy `MT_REQUEST_WAIT` path: it sends
  Initiate Multitransport Request WITHOUT listening and blocks in
  `CONNECTION_STATE_MULTITRANSPORT_BOOTSTRAPPING_RESPONSE` until the client answers. The client (UDP accepted by
  default) sends 3 SYNs 1 s apart, gets ECONNREFUSED (`recv failed with 10061`, logged and ignored), gives up
  after 3 s, sends E_ABORT, and only then does the server continue. That is the 3 s the coordinator saw.

The previous tests were run without any `/multitransport` option. That was the whole problem.

### Working loopback setup (measured)

```
R=<project root>
WLOG_LEVEL=DEBUG "$R/scripts/test-server.sh" 33901 --udp          # my run used pid 80506, now killed
cd "$R" && swift build --product naru-probe --scratch-path .build-udp
.build-udp/debug/naru-probe --user t --password t --trust --seconds 6 --input --log 4 -- /v:127.0.0.1:33901 +multitransport
```

Client proof lines (full log: `build/handoff/udp-client-plus-multitransport.log`):
```
[multitransport_client_request]: Initiate Multitransport Request: requestId 1, protocol 0x0001
[send_syn]: sending SYN #1 offering version 0x0101
[process_syn_ack]: RDP-UDP connected, protocol version 0x0101, MTU 1232
[emt_run_tls]: tunnel TLS session established (TLSv1.3, TLS_AES_256_GCM_SHA384)
[emt_send_create_request]: sending Tunnel Create Request for request id 1
[emt_process_pdus]: UDP multitransport tunnel ready (RDP-UDP version 0x0101)
[drdynvc_on_tunnel_state]: tunnel 0x00000001 is ready
[rdpemt_set_receiver]: tunnel data goes to its receiver on the tunnel thread
```
Server proof lines (`build/handoff/udp-sfreerdp-server.log`, second connection, ~line 370+):
```
[udplistener_open_socket]: waiting for RDP-UDP connections on an IPv4 address
[multitransport_server_start_tunnel]: proposing a reliable UDP tunnel, request 1
[rdpudp_accept]: accepted RDP-UDP client, protocol version 0x0101, MTU 1232
[emt_accept_create_request]: UDP multitransport tunnel is now ready (RDP-UDP version 0x0101)
[multitransport_server_check_ready]: client accepted the reliable UDP tunnel
```
Version 0x0101: per MS-RDPEUDP this is RDPUDP_PROTOCOL_VERSION_3 (the one that hands over to MS-RDPEUDP2).
I did NOT confirm in `rdpudp.c` that the RDPEUDP2 packet format is what is actually used; successor should grep
`rdpudp.c` before the HUD says "RDP-UDP2".

### What is NOT yet shown

- No evidence that any channel data travelled over the tunnel. sfreerdp-server has no RDPGFX (it sends RemoteFX/NSC
  surface bits on the main TCP channel). Its only UDP-relevant DVC is `ECHO` (once a second, `sf_udp_tick`), and the
  client logged `no listener for 'ECHO'` because the echo channel was not requested. Next step was to rerun with the
  client's echo channel enabled (check the option name in `client/common/cmdline.h`, probably `/echo`) and confirm
  whether the echo client is built into the xcframework.
- No Soft-Sync log line was seen on either side in this run. Server Soft-Sync logic is in
  `libfreerdp/core/server_tunnel.c` (`wts_tunnel_start_soft_sync_if_due`, INFO line "Soft-Sync Response: the client ...").
- `udp` vs `udp-preferred`: from `client/common/cmdline.c` ~L1340-1385 only: `udp` = FECR|SOFTSYNC (dynamic channels
  move), `udp-preferred` adds TRANSPORT_TYPE_UDP_PREFERRED (static channels tunnelled too, MS-RDPEDYC 3.1.5.4;
  see `drdynvc_main.c` ~L885-1075). Not run.

### Setup latency

Measured (probe timestamps, localhost, sfreerdp-server `--udp`, one run each):
- no option (client default), server not listening: `state: connected` at 3.055 s
- `+multitransport`, UDP up: `state: connected` at 0.031 s

Not measured: `/multitransport:tcp-only`, `-multitransport`, UDP silently dropped (needs a relay).

Inferred from code, not measured:
- Client has no synchronous wait of its own. In `CONNECTION_STATE_MULTITRANSPORT_BOOTSTRAPPING_REQUEST`
  (`libfreerdp/core/rdp.c` ~L2217) a non-message-channel PDU (Demand Active) moves straight to
  `CAPABILITIES_EXCHANGE_DEMAND_ACTIVE`. The UDP attempt runs on its own tunnel thread.
- A Microsoft server sends the request and proceeds to Demand Active without waiting, so blocked UDP should cost
  about 0 s of connect time there; the 3 SYNs time out in the background and the client sends E_ABORT.
  FreeRDP 3.34's own server does the same when it really offers a tunnel ("Mimicking Windows, continue the connection
  sequence immediately", `multitransport_server_request_mode`).
- The 3 s stall is specific to a FreeRDP-based server on the legacy wait path, i.e. any libfreerdp server that leaves
  the default `SupportMultitransport=TRUE, MultitransportFlags=UDP_FECR` and does not negotiate Soft-Sync. Default
  settings apply to servers too, so this plausibly affects other libfreerdp-based servers; NOT verified against any.
- Planned way to measure the "Windows-like server, firewall drops UDP" case: client `+multitransport` against
  `sfreerdp-server --udp` through a relay that forwards TCP and silently drops UDP. The relay must listen on the
  same port number for TCP and UDP because the client sends UDP to the TCP peer address/port. python3 3.11 is available.

### Option strings (from `client/common/cmdline.c` ~L1340-1385, WITH_RDPEUDP build)

| Option | SupportMultitransport | SupportMultitransportUdp | Flags |
|---|---|---|---|
| (absent) | TRUE | TRUE | UDP_FECR only (accepts a UDP offer, no Soft-Sync) |
| `+multitransport` = `/multitransport` = `/multitransport:udp` | TRUE | TRUE | UDP_FECR + SOFTSYNC_TCP_TO_UDP |
| `/multitransport:udp-preferred` | TRUE | TRUE | + UDP_PREFERRED |
| `/multitransport:tcp-only` | TRUE | FALSE | FECR+FECL+PREFERRED advertised, request declined at once (E_ABORT) |
| `-multitransport` | FALSE | FALSE | 0, client goes straight from licensing to Demand Active |

Provisional recommendation (analysis; only the first and second rows were actually run):
- "UDP on (auto, fall back to TCP)": emit `/multitransport:udp` (same as the current `+multitransport`).
- "UDP off": emit `/multitransport:tcp-only`. Do NOT emit nothing: the absent-option default still attempts UDP, and
  that is the configuration that produced the 3 s stall. `-multitransport` also avoids it but drops the capability
  entirely (a comment in settings.c says REDIRECTION_VERSION6 needs multitransport advertised).
- So `ConnectionArguments.swift` line ~50 should become an if/else that always emits one of the two, instead of
  emitting `+multitransport` or nothing. Not edited.
- Default on vs off was not decided: it depends on the unmeasured fallback and blocked-UDP numbers.

### UDP dies mid-session (code reading only, `multitransport.c` MT_EVENT_FAILED)

Client side, once the tunnel was READY: logs "the UDP tunnel broke down, ending the connection", sets
`FREERDP_ERROR_CONNECT_TRANSPORT_FAILED`, `freerdp_check_event_handles` fails, so `naru_thread_main` goes to
RECONNECTING via `client_auto_reconnect_ex`. There is no fall back to TCP inside the session (Soft-Sync is one-way).
If the tunnel fails before READY the session simply continues on TCP. Detection time and reconnect behaviour with UDP
still blackholed are unknown.

### RD Gateway and other declines (code, `multitransport_client_request`)

The client declines the server's request when: the main transport layer is TSG ("the main connection goes through a
gateway"), a proxy is configured, the main connection is not TLS (RDP security), or a tunnel already exists.

## GFX-capable test server (in progress, uncompiled)

- `vendor/FreeRDP-udp` is my private `cp -R` of `vendor/FreeRDP` (carries the existing sfreerdp bind patch).
- I rewrote `server/shadow/Sample/sample_shadow.c` and added two fields to `sample_shadow.h` so the stub "Sample"
  shadow subsystem renders an animated test pattern (env `SHADOW_SAMPLE_SIZE=WxH`, `SHADOW_SAMPLE_FPS`,
  `SHADOW_SAMPLE_FULL=1`, `SHADOW_SAMPLE_AUDIO=1` for silent 48 kHz stereo PCM rdpsnd). It has never been compiled;
  expect errors. `git -C vendor/FreeRDP-udp diff` shows it.
- Intended build: own dir `build/freerdp-udp` (does not exist yet), source `vendor/FreeRDP-udp`, options as
  `build/freerdp-server` plus `-DWITH_SHADOW=ON -DWITH_SHADOW_SUBSYSTEM=OFF` (OFF selects the Sample subsystem on
  macOS; ON pulls in the ScreenCaptureKit one). Then `freerdp-shadow-cli /port:339xx /bind-address:127.0.0.1 -auth
  /multitransport` (option names from `server/shadow/cli/shadow.c`; unverified at runtime).
- Why: shadow has RDPGFX (progressive, planar, RFX, and AVC420/444 since `h264_videotoolbox.m` contains an encoder),
  UDP hooks (`shadow_client.c`), autodetect and rdpsnd, which would cover both "graphics over UDP" and the stats fields.
- Open question: whether this should stay a throwaway or become a test-only patch under `patches/`.

## Job B: nothing implemented; findings for whoever does it

- Transport: `freerdp_multitransport_get_tunnel_state(context, TUNNELTYPE_UDPFECR)` (`include/freerdp/multitransport.h`),
  takes the multitransport lock. Gateway/proxy from settings.
- Codec: wrap `RdpgfxClientContext->SurfaceCommand` after delegating to `freerdp_client_OnChannelConnectedEventHandler`
  in `naru_on_channel_connected`; ids in `include/freerdp/channels/rdpgfx.h` ~L200-220 (incl. HEVC420/HEVC444 under
  WITH_GFX_AZURE). Legacy path: wrap `update->SurfaceBits` / count `naru_end_paint`.
- Hardware decode: `h264_context_get_option(h264, H264_CONTEXT_OPTION_HW_ACCEL)`; the VT backend sets `h264->hwAccel`
  from `kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder`. Unchecked: how to reach the per-surface
  H264 context from the GFX callback.
- Unchecked: `freerdp_get_stats` (and whether it counts tunnel bytes), `autodetect.h` fields, a public way to get the
  TLS version, any way to get the negotiated rdpsnd format, whether a main-loop timer API exists for sampling
  non-thread-safe state on the protocol thread.
- Design intent: atomics for hot-path counters, a small mutex-protected snapshot refreshed on the protocol thread,
  `naru_session_get_stats` copies under the mutex.

## Where things are

- Evidence logs: `build/handoff/udp-client-default-no-option.log`, `udp-client-plus-multitransport.log`,
  `udp-sfreerdp-server.log` (server log covers both connections).
- Probe build: `.build-udp/` (built from unmodified sources).
- Private source copy: `vendor/FreeRDP-udp` (about 91 MB).
- Scratchpad `/private/tmp/claude-501/s/773180564591/scratchpad` is shared with other agents; mine there are only
  `client1.log`, `client2.log`, `server1.log`, `server1.pid`.
- Processes: my sfreerdp-server on 33901 (pid 80506) is killed. The coordinator's server on 33890 (pid 79472) was
  left alone. No relay was ever started.

## Risks / caveats

- WITH_RDPEUDP is flagged experimental upstream (build warning at connect).
- Each latency figure is a single localhost run.
- The 3 s stall with the absent-option default is real against the current test server and matters for the app's
  default; the tcp-only fix is predicted from code, not yet run.
