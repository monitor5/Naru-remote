# Engine handoff: stats API, output suppression, Pause/Break, naru_session.c review

STATUS: DONE. The whole package builds (`swift build --scratch-path .build-stats`: Build complete, no
warnings from the engine files; `clang -Wall -Wextra` on naru_session.c / naru_stats.c is clean). The TSan
matrix is clean. Paths are relative to the project root unless they are absolute.

Files changed:
- `Sources/NaruEngine/naru_session.c`, `naru_stats.c`, `naru_internal.h`, `include/NaruRDP.h`
- `Sources/NaruSession/KeyboardTranslator.swift`: F15 → Pause
- `Sources/NaruSession/RDPSession.swift`: `setOutputSuppressed` no longer requires CONNECTED
- `Tools/naru-probe/main.swift`: new stats fields, `--hammer-all`, `--suppress-at`, thread count at exit

The clipboard declarations in naru_internal.h and `naru_clipboard_local_changed` are unchanged. The originals
from before my edits are in `/private/tmp/claude-501/s/040464070820/scratchpad/engine/orig/`.

## Engine facts (live `Frameworks/FreeRDP.xcframework`)
- **UDP transport is compiled in.**
  - config.h: `WITH_RDPEUDP`, `WITH_GFX_H264`, `WITH_GFX_AZURE`.
  - The archive exports `rdpudp_*` and `freerdp_multitransport_*`.
- **Naru patch 0003 (`FREERDP_HAVE_CONNECTION_INFO`) is NOT in the live engine.** So there is no TLS version,
  no gateway transport kind, no RDP-UDP version and no tunnel byte counters. The `#if` branches compile.
  - I verified this against the 0003 build in `/private/tmp/claude-501/s/773180564591/scratchpad/pkg-patched`
    (my package copy is `/private/tmp/claude-501/s/040464070820/scratchpad/engine/pkg0003`).
  - With that build the stats show `sec=TLS 1.3`, `UDP (RDP-UDP2) + TCP` and real `udp_bytes_*`.
  - 0003 exists only as `/private/tmp/claude-501/s/773180564591/scratchpad/0003.diff`. It is not under `patches/`.
- `freerdp_input_send_keyboard_pause_event` exists. It sends Ctrl(E1) + NumLock make, then Ctrl(E1) +
  NumLock break, the same as mstsc.

## Stats API reference (`naru_stats`, `naru_session_get_stats`)

### Calling it
- Any thread, any time, including connect, reconnect and teardown.
- It copies a snapshot under a mutex: no FreeRDP call and no allocation.
- It returns false (all zeros) unless the state is CONNECTED.
- The snapshot is rebuilt on the protocol thread by a FreeRDP main-loop timer (`freerdp_timer_add`,
  mainloop=TRUE) every 500 ms, and once in PostConnect. PostDisconnect stops the timer and zeroes the
  snapshot.
- Graphics callbacks only do relaxed atomic adds.
- The struct is append-only: new fields come after `server`.

### Fields
| Field | Meaning / source |
|---|---|
| `transport` / `transport_flags` | See "Transport" below. |
| `graphics` | The codec that carried most bytes in the last interval. It stays the same while idle. |
| `graphics_pipeline`, `gfx_caps_version` | `RdpgfxClientContext.ConfirmedCaps.version`, read in the GFX callbacks; 0 means no GFX. |
| `hardware_decode(_known)` | `h264_context_get_option(surface->h264, H264_CONTEXT_OPTION_HW_ACCEL)` (HEVC: `freerdp_hevc_context_get_option`), every 64th video command. It is unknown for non-video codecs and is reset on reconnect or a GFX restart. |
| `desktop_width/height` | Recorded in `naru_announce_desktop` (gdi size after PostConnect or DesktopResize). |
| `desktop_scale` | The last scale we requested (the server does not echo it). Otherwise `FreeRDP_DesktopScaleFactor`. |
| `rtt_ms`, `bandwidth_kbps` | `context->autodetect->netCharAverageRTT` / `netCharBandwidth` (server Network Characteristics Result). 0 if the server never sent one. |
| `bytes_in/out` | `freerdp_get_stats()`: RDP PDU bytes on the main connection, cumulative across auto-reconnects (measured), without TLS overhead. Tunnel data is not included. |
| `udp_bytes_*`, `udp_bytes_known` | Only with patch 0003 (`freerdp_multitransport_get_bytes`). Otherwise 0/false. |
| `frames_decoded`, `fps` | GFX EndFrame count with GFX, else paint cycles that changed pixels. `fps` is over the last interval. |
| `decode_ms` | Wall time spent inside FreeRDP's SurfaceCommand (GFX) or SurfaceBits/BitmapUpdate (legacy) callbacks per frame, over the interval. VideoToolbox H.264 decode is inside it. The gdi copy at EndFrame is not. |
| `in_kbps/out_kbps` | Main-connection bitrate (plus tunnel when 0003 is present). With UDP carrying graphics this is NOT the graphics rate. |
| `graphics_kbps`, `graphics_bytes` | Codec payload bytes seen in the callbacks, after ZGFX/MPPC decompression, on any transport. This is not wire bytes: ZGFX shrinks the progressive test pattern about 40x. |
| `reconnects` | Successful auto-reconnects (`client_auto_reconnect_ex` returned TRUE). |
| `security` | From `FreeRDP_SelectedProtocol`: "TLS", "NLA (CredSSP) + TLS", "NLA (CredSSP, EUA) + TLS", "RDSTLS + TLS", "Entra ID (RDSAAD) + TLS", or "RDP standard (<method>)" from the negotiated `FreeRDP_EncryptionMethods` (gcc overwrites it with the server's choice). TLS version only with 0003. |
| `audio` | Always empty: FreeRDP has no API for the negotiated rdpsnd format. |
| `server` | `FreeRDP_ServerHostname[:port]` (after redirection). |

### Codec names
The names come from the GFX codecId of each surface command:
- "Uncompressed", "AV1/AV2", "RemoteFX", "ClearCodec", "Progressive", "Planar", "H.264 AVC420",
  "Progressive v2", "H.264 AVC444", "H.264 AVC444v2", "HEVC 4:2:0", "HEVC 4:4:4".

Legacy (non-GFX) paths come from the SurfaceBits codecID or the BitmapUpdate:
- "RemoteFX (legacy)", "NSCodec (legacy)", "Uncompressed (legacy)", "Bitmap (legacy)".

"Alpha" is never the headline codec. HEVC names appear only if a server sends HEVC. The live engine has no
HEVC decoder (see hevc.md), and the app does not offer it.

### Transport (`transport_flags`: NARU_TRANSPORT_*)
- Gateway or proxy is decided from settings. The client declines UDP in both cases.
- Otherwise the tunnel state comes from `freerdp_multitransport_get_tunnel_state` for FECR and FECL:
  - PENDING → "TCP (UDP pending)"
  - READY → `UDP_READY`, plus `UDP_LOSSY` for FECL
- A READY tunnel does not mean graphics use it. The server may keep channels on TCP, and legacy graphics
  never use it. So "UDP + TCP" (plus `UDP_GRAPHICS`) is reported only on evidence:
  - `instance->ReceiveChannelData` is wrapped to count bytes of the `drdynvc` static channel on the main
    connection.
  - In an interval with at least 3 GFX frames:
    - drdynvc-on-TCP bytes below 1 per frame means graphics are on the tunnel.
    - 8 or more bytes per frame means graphics are on TCP.
  - Otherwise the previous verdict stands. Without GFX the verdict is always TCP.
- When the tunnel is READY but there is no evidence (or the evidence says TCP): "TCP + UDP tunnel".
- I tried comparing payload size against TCP bytes first. It is wrong: ZGFX/MPPC compress synthetic content
  far more than 2x (33951's flat RemoteFX: 9 KB of payload in 2 KB of TCP).

## Fix 1: output suppression race
- **Before:** `naru_session_set_output_suppressed` read `context->gdi` and called `gdi_send_suppress_output`
  on the caller's thread. gdi is freed in PostDisconnect and the transport is rebuilt on reconnect.
- **Now:** it only stores `want_suppress` (atomic) and signals the session's command event. It works in any
  state.
- The protocol thread applies it in `naru_cmd_drain()`:
  - right after CONNECTED
  - after every successful auto-reconnect: gdi survives the reconnect but the new server connection starts
    unsuppressed, so `gdi->suppressOutput` is reset to FALSE first and the wish is re-applied
  - whenever the event fires
- It never sends while not connected.
- `RDPSession.setOutputSuppressed` dropped its CONNECTED guard, so a minimise during connect or reconnect is
  honoured.
- Verified:
  - Suppressed before the connection completed: 0 frames until resumed.
  - Suppressed mid-session on :33957: graphics went from 10 Mbit/s to 0 and resumed after unsuppress.

## Fix 2: Pause/Break
- New `naru_send_pause(session)` (queued, like all input).
- New pseudo scancode `NARU_SCANCODE_PAUSE` (0x21D = extended1|0x1D, the Windows name for Pause).
  `naru_send_scancode` turns its down into the pause event and ignores its up and repeats.
- KeyboardTranslator: **F15 → Pause, Ctrl+F15 → Break (0x146)**. F15 sits where Pause is on a PC keyboard
  (F13 and F14 are already Print Screen and Scroll Lock). This is what keyboard.md asked for ("make
  Pause/Break possible (F15)").
- The constant is spelled out in Swift (0x21D) so the keyboard test package's stub header still builds.
- Keyboard tests:
  - Against my copy of the keyboard agent's suite (`.../engine/kbtest`): 555,355 checks, 0 failures.
  - I added a Pause/Break test there. I changed the two expectations that said F15 = 0x66.
  - The original suite, unmodified, fails exactly those two F15 checks (expected: the mapping changed on
    purpose). **The keyboard owner should update `(K.f15, 0x66)` and the every-keycode loop.**

## naru_session.c review findings (all fixed unless noted)
1. **Input and resize from the UI thread raced reconnect and teardown (use-after-free class).**
   - `naru_send_*` checked `connected` and then called FreeRDP. `rdp_reset` (auto-reconnect) and
     `freerdp_disconnect` free the transport, settings copies and channels on the protocol thread in
     between.
   - Now all input goes through a 2048-entry ring:
     - consecutive mouse moves are coalesced
     - overflow is counted and logged as a warning
     - the queue's event handle is added to the `WaitForMultipleObjects` set
     - it is drained by the protocol thread only while connected
     - queued input is cleared on RECONNECTING and after a reconnect, so stale keys never reach a new
       connection
   - `naru_session_resize` checks caps synchronously, queues only the latest layout, and the protocol thread
     sends it under `disp_lock`.
2. `naru_session_set_output_suppressed` race (Fix 1).
3. **Prompt callbacks after close.**
   - If the UI closed the session while a certificate or credential prompt was up, an answer that arrived
     anyway (trust, or credentials) was still used and the connect continued.
   - Now `user_abort` is checked after the callback returns: reject, or cancel.
   - Deadlock: C never waits on the UI. `naru_session_disconnect` does not block. Only `naru_session_free`
     joins, and RDPSession calls it on its reaper queue after cancelling the PromptBoxes. Correct as is, but
     calling `naru_session_free` on the main thread while a prompt waits for the main thread WOULD deadlock.
     That is documented as "not from inside a callback"; also never from the thread that answers prompts.
4. `naru_set_state` could set `connected = true` after the user asked to disconnect (connect or reconnect
   finishing late). Now `connected` stays false once `user_abort` is set. The loop also exits after a
   successful `freerdp_connect` or reconnect if `user_abort` is set.
5. `naru_session_connect` leaked a started client (`freerdp_client_start`) when `pthread_create` failed. It
   now calls `freerdp_client_stop`.
6. `naru_send_mouse_wheel`: `-delta` was undefined for INT32_MIN. It now uses 64-bit arithmetic.
7. `naru_session_disconnect` now also signals the command event, so the loop wakes immediately.
8. Not fixed (FreeRDP-internal): `gdi->suppressOutput` is written on the protocol thread and read by gdi/gfx.c
   on the GFX path. This is the same as every FreeRDP client, and TSan did not flag it (FreeRDP is not
   instrumented).
9. Checked and OK:
   - disp pointer lifetime (`disp_lock`, cleared on channel disconnect)
   - clipboard attach/detach under `clip_lock`
   - stats timer removed in PostDisconnect before `gdi_free`
   - stats mutex destroyed only after join
   - pointer buffer touched only on the protocol thread

## Test evidence
Logs are in `/private/tmp/claude-501/s/040464070820/scratchpad/engine/`. The probe is
`.build-stats/debug/naru-probe`; the TSan probe is `.build-stats-tsan/debug/naru-probe` (built with
`--sanitize=thread`; NaruRDP.o is instrumented, FreeRDP is not).

### Codec / stats correctness (non-TSan, 4–6 s runs)
| Port | Server | Reported |
|---|---|---|
| 33950 | sample, TLS | TCP · RemoteFX (legacy) · TLS (with `/sec:rdp`: "RDP standard (no encryption)") |
| 33951 | sample `--udp` + `+multitransport` | "TCP + UDP tunnel" · RemoteFX (legacy). nettop: UDP 2.6 KB vs TCP 5.3 KB (ECHO only) |
| 33952 | shadow, all codecs, +audio | H.264 AVC444v2 · hw. With `/gfx:RFX`: RemoteFX; with `-gfx`: Progressive |
| 33953 | NLA (bench/bench) | "NLA (CredSSP) + TLS" · AVC444v2 · hw |
| 33954 | AVC420 only | H.264 AVC420 · hw |
| 33955 | AVC444 only | H.264 **AVC444v2** (the wire codecId is 0x0F: the shadow server encodes AVC444 as v2) · hw |
| 33956 | no GFX | gfx=off · RemoteFX (legacy) |
| 33957 | progressive only | Progressive · hw "?" (not a video codec) |

### UDP verdict vs ground truth
Ground truth is per-socket `bytes_in` from nettop at ~5 s.
| Port | nettop TCP / UDP in | Engine |
|---|---|---|
| 33955 +mt | 37.6 KB / 33.1 KB | "UDP + TCP" |
| 33955 tcp-only | 68.1 KB / – | "TCP" |
| 33957 +mt | 37.6 KB / 148.7 KB | "UDP + TCP" |
| 33957 tcp-only | 185.2 KB / – | "TCP" |
| 33952 +mt | 984 KB / 34.9 KB | "UDP + TCP" (GFX moved: 35 KB on UDP; the ~950 KB on TCP is PCM audio, `SHADOW_PATTERN_AUDIO=1`) |
| 33951 +mt | 5.3 KB / 2.6 KB | "TCP + UDP tunnel" (legacy graphics on TCP) |

With the patch-0003 engine the tunnel counters agree independently: udp-in grows about 5 KB/s while TCP in
stays flat.

### TSan
`--hammer-all`: a second thread loops get_stats (about 1M calls per session), suppress toggles, mouse, keys,
Pause, wheel, focus, `can_resize`, resize and `state` for the whole life of each session, connect and
teardown included.

**0 ThreadSanitizer reports in all runs.**
| Run | Cycles that reached connected |
|---|---|
| 33950 | 6 |
| 33951 +mt | 10 (9 counted by grep; one summary line was interleaved with stderr) |
| 33952 +mt | 8 |
| 33953 NLA | 6 |
| 33954 | 6 |
| 33955 +mt | 8 + 6 |
| 33956 | 6 |
| 33957 +mt | 8 |
| abort during connect: 0.05 s sessions on 33955 | 20 cycles |
| abort during connect: 0.3 s / 0.4 s sessions on 33953 | 20 + 15 cycles |
| cancel during the 3 s UDP stall (33950 / 33953 / 33954 / 33956 without `-multitransport`) | 10 + 8 + 8 + 8 cycles, all cancelled while connecting |

Reconnect test:
- A TCP relay (`engine/relay.py` on :34201 → :33957) kills the connection every 4 s.
- One 20 s session (`tsan-reconnect2.log`): 5 auto-reconnects, `reconnects` = 5, frames kept flowing after
  each one (24–30 fps), suppression and input hammered throughout.
- Earlier `tsan-reconnect.log`: 2 sessions × 3 reconnects.

### Leaks and threads
- `leaks --atExit` on 5 hammered cycles (33955): 0 leaks.
- `naru.rdp` threads at exit: 0. The total thread count does not grow with cycles: 2 cycles 16, 16 cycles 14.

### Side effects on the shared test servers
The hammer's resize requests changed the shadow servers' desktop to 1024x768. I set all six (33952–33957)
back to 1280x720 and verified it.

## Not verified / caveats
- Nothing against a real Windows host:
  - gateway or proxy transport strings
  - lossy (FECL) tunnels: the FreeRDP client only requests FECR
  - RDSTLS/AAD strings
  - HEVC names
- The UDP verdict needs at least 3 GFX frames in an interval. Right after connect it says "TCP + UDP tunnel"
  until Soft-Sync has moved the channels (about 1 s locally). A server that keeps *some* DVCs (not GFX) on TCP
  but GFX on UDP is still classified correctly, because only the per-frame drdynvc rate matters. The threshold
  of 8 bytes per frame for "TCP" is reasoned, not measured on Windows.
- `decode_ms` for H.264 assumes VideoToolbox decodes synchronously inside SurfaceCommand. That is what
  FreeRDP's VT backend does, read from code, not timed separately.
- The input queue drops events when 2048 are pending, which only happens if the protocol thread is blocked.
  A dropped key-up would leave a key held remotely until the next focus-in or release.
- The app's `/multitransport` default still causes the 3 s connect stall on FreeRDP-based servers (see
  udp-stats.md; ConnectionArguments.swift is not mine).
- The patch-0003 engine (pkg-patched) never connected to 33953 (NLA) in one quick try. That is a different,
  unshipped engine; not investigated.

## Requests from other agents
- clipboard.md "Hooks needed": **None**. Nothing to implement.
- hevc.md: no engine-side request. HEVC offering is a ConnectionArguments policy.
- Request **to** the keyboard owner: update the two F15 = 0x66 expectations (see Fix 2).
- Request **to** the HUD/session owner: `RDPSession.engineStats()` can now show fps, `decode_ms`,
  `in_kbps`/`graphics_kbps` and reconnects. Strings.swift is not mine, so no rows were added.
