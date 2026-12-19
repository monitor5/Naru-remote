# Naru local test bench: measurements

Date: 2026-12-17. Machine: Apple M1 Max (10 cores), macOS 27. Everything here is **loopback**:
Naru's engine (bench client) and a FreeRDP 3.34.2 shadow server on the same Mac, 127.0.0.1.
Nothing was tested against a Windows host.

## TL;DR

- **Codec negotiation works.** With the app's default `/gfx:AVC444:on,AVC420:on,progressive:on,RFX:on`
  the client gets exactly what the server offers: AVC444v2 (caps 10.7), AVC420, Progressive, RemoteFX
  (CAVIDEO), Planar, legacy bitmaps; H.264 is decoded by VideoToolbox **hardware** in every H.264 run.
  Naru's stats API reports the codec/transport correctly in every run.
- **Colour is right.** AVC444 gives full chroma (1-px red/blue stripes and red/green checkerboard
  100 % correct); AVC420 loses it (0 % correct), as it must. Flat patches are within 3-5 levels
  (H.264) / 0-1 levels (others) of the source, including 128-grey, 200/100/50 and pure primaries:
  no BT.601/709 or full/limited-range mismatch.
- **For desktop-like updates the client is cheap**: 0.6-1.5 ms CPU per frame for H.264 at any size up
  to 4K, 2-4 ms of client-side latency. Every fps/latency limit in the small-update table is the
  test **server** (its encoder), not Naru.
- **Full-screen motion is where the client breaks down** (product problem #1): AVC444 1080p
  full-motion costs ~46 ms client CPU per frame (13-23 fps delivered, 14-74 % frames dropped,
  p95 latency 0.3-1 s); AVC420 ~18 ms/frame. Profile: the decode thread spends about half its time
  blocked on a lock in WinPR's thread pool while handing out 64x64 YUV->RGB tiles
  (`libfreerdp/codec/yuv.c` `pool_decode` -> `winpr_SubmitThreadpoolWork`
  (`winpr/libwinpr/pool/work.c:168`) -> `CountdownEvent_AddCount`
  (`winpr/libwinpr/utils/collections/CountdownEvent.c:103`)), plus CPU YUV->RGB
  (`neon_YUV444ToX`, `neon_YUV420ToX`) and AVC444 recombination (`neon_LumaToYUV444`,
  `neon_ChromaV2ToYUV444`) after the hardware decode.
- **UDP is real.** The client build has RDP-UDP compiled in (`WITH_RDPEUDP=ON`), the tunnel comes up
  (RDP-UDP 0x0101 + TLS 1.3 + Soft-Sync), and ~72 % of server->client bytes flow over UDP (relay
  byte counters: 4.95 MB UDP vs 1.97 MB TCP in 10 s of full-motion AVC444). The HUD's transport string
  is right ("UDP + TCP"); its UDP byte counters are always 0 (`udp_bytes_known=0`, patch 0003 absent).
- **UDP path loss freezes the picture for ~14.7 s** (product problem #2): blackholing UDP
  mid-session gives a 14.7 s frame gap (3/3 runs), then auto-reconnect over TCP restores it. If UDP
  returns within 5 s the session survives with a ~5.5 s freeze. Matches `RDPUDP2_PEER_TIMEOUT_MS 16500`
  / `RDPUDP_STALL_TIMEOUT_MS` in `vendor/FreeRDP/libfreerdp/core/rdpudp.c:274,305`.
- **TCP loss of connection** (relay cuts the TCP stream): auto-reconnect works, picture back after
  125-150 ms (3/3).


## Prioritized product problems (evidence in the tables below)

1. **Full-screen motion overloads the client's CPU path after the hardware H.264 decode.**
   Full-motion 1080p: AVC444 44.9 ms client CPU/frame -> 23 fps delivered, 13.5 % dropped, p95
   latency 335 ms; 1440p AVC444: 105 ms/frame, 12.7 fps, 65 % dropped, p50 628 ms; AVC420 is ~2.4x
   cheaper (18.9 ms/frame at 1080p). In the 1440p AVC444 case the server sat idle waiting for frame
   acks (its encode time collapses to 0.09 ms), i.e. the **client** is the bottleneck. A profile of the
   1080p AVC444 case (`sample`, 4 s) shows the rdpgfx thread ~50 % blocked in
   `winpr_SubmitThreadpoolWork` -> `CountdownEvent_AddCount` -> `EnterCriticalSection`
   (`vendor/FreeRDP/winpr/libwinpr/pool/work.c:168`,
   `vendor/FreeRDP/winpr/libwinpr/utils/collections/CountdownEvent.c:103`), fed by
   `pool_decode` in `vendor/FreeRDP/libfreerdp/codec/yuv.c` (one work item per 64x64 tile, ~510 per
   1080p pass, three passes for AVC444), plus `neon_YUV444ToX` / `neon_LumaToYUV444` /
   `neon_ChromaV2ToYUV444`. Candidate fixes (not tried): larger YUV work items or no thread pool for
   this path, and having VideoToolbox output BGRA (or keeping NV12 on the GPU) instead of CPU
   YUV->RGB. Video playback, scrolling large pages, and window drags on a 4K display are this case.
2. **Losing the UDP path freezes the picture for ~14.7 s** before FreeRDP gives up on the tunnel and
   auto-reconnects over TCP (3/3 runs; relay blackholes UDP at t=6 s, frames resume at t=20.7 s,
   one reconnect). If UDP returns within 5 s the session survives with a ~5.5 s freeze and stays
   on UDP. The timeout matches `RDPUDP2_PEER_TIMEOUT_MS 16500` (`vendor/FreeRDP/libfreerdp/core/rdpudp.c:274`,
   used as `RDPUDP_STALL_TIMEOUT_MS` at :305). For Wi-Fi roaming / NAT rebinding this is a long
   frozen screen. Either a much shorter stall timeout with fallback to TCP, or keep
   `udpTransport` off by default until this is fixed.
3. **1 % UDP loss costs ~8 % of frames** (60 -> 55 fps, p99 latency 24 -> 50 ms; at 50 ms RTT
   p99 125 ms, pointer p95 177 ms). TCP at the same RTT has no drops and a lower tail. Because
   loopback TCP cannot be made lossy by the relay, TCP+loss could not be compared; on a clean path UDP
   gives **no** latency or fps advantage over TCP here (12.5 vs 12.4 ms p50). The data does not support
   UDP as a default today.
4. **Input -> display latency is ~2.8x the frame latency with H.264 (server-side):** 34.6 ms
   pointer p50 vs 12.4 ms frame p50 on clean TCP (legacy codec: 13 ms vs 3.5 ms). When the test
   server's encoder is overloaded it goes to 100-230 ms. The client part of the input path is small
   (legacy codec run); the excess is the shadow server reading input between synchronous encodes, so
   this is a test-server property, not proven for Windows.
5. **Shipping engine build flags / OpenSSL packaging (side observation):** the client logs
   `WITH_VERBOSE_WINPR_ASSERT=ON` ("runtime-check build options might slow down the application")
   and `WITH_GFX_AZURE=ON` (experimental). The statically linked OpenSSL in
   `Frameworks/FreeRDP.xcframework` has `OPENSSLDIR=/opt/homebrew/etc/openssl@3` and
   `MODULESDIR=/opt/homebrew/Cellar/openssl@3/3.6.5/lib/ossl-modules`: at runtime the process
   loads Homebrew's `legacy.dylib` and with it a second `libcrypto.3.dylib` (seen in the `sample`
   image list). On a Mac without Homebrew the legacy provider is silently missing; with another
   Homebrew OpenSSL version two OpenSSLs are mixed in one process.
6. Minor: H.264 time-to-first-frame is ~270-400 ms vs 55-100 ms for legacy bitmaps; at 50 ms RTT
   connect is 450 ms (~9 RTT) and first frame 870 ms (~17 RTT). Mostly protocol round trips + the
   server creating its encoder; not attributable to Naru from loopback.

Not product problems (test-server artifacts, explained under "Correctness" and "Methodology"):
AVC444 corruption under the low-latency *software* encoder; progressive/RemoteFX full-surface
updates; every fps cap at 1440p/4K in the small-update table.

## How to rerun

```bash
R="<project root>"   # path contains a space: always quote it
cd "$R"
# server binary (first time only; builds vendor/FreeRDP-udp + patches/testbench into build/freerdp-testbench)
scripts/test-gfx-server.sh --build-only
# bench client from the frozen snapshot build/bench/naru-src (drop NARU_BENCH_SNAPSHOT to re-snapshot Sources/NaruEngine)
NARU_BENCH_SNAPSHOT=keep scripts/bench/build-client.sh
# full matrix as run for this report (~70 min); ports 34320 (server) and 34321 (relay)
python3 scripts/bench/bench.py --runs 3 --only ident
python3 scripts/bench/bench.py --runs 3 --only codecs                                    # small updates
NARU_BENCH_MOTION=bar python3 scripts/bench/bench.py --runs 3 --only codecs              # large updates -> codecs_bar
NARU_BENCH_VT=lowlatency NARU_BENCH_CODECS=avc444,avc420 python3 scripts/bench/bench.py --runs 3 --only codecs  # -> codecs_ll
python3 scripts/bench/bench.py --runs 3 --only motion,pacing,resize,reconnect,udp_proof,udp_setup,udp_death,nla,impair
NARU_BENCH_VT=lowlatency python3 scripts/bench/bench.py --runs 3 --only impair           # -> impair_ll
python3 scripts/bench/tables.py > build/bench/results.md                                 # the tables below
```
`--only` merges into the existing `build/bench/results.json`; without `--only` it starts fresh.
Raw logs (client/server WLog, per-frame timeline CSV, last frame PNG, relay counters):
`build/bench/raw/<block>/<config>/run<N>/`. `NARU_BENCH_PORT` moves the ports. The previous agent's
partial run is kept in `build/bench/prev-run/`.

Which Naru sources: the bench client is built from the **snapshot** `build/bench/naru-src` (taken
2026-12-17 04:29, already containing the `naru_stats` API), not from the live `Sources/NaruEngine`
which other agents are editing (it differs in `naru_internal.h` and `naru_stats.c`). Linked
against the app's `Frameworks/FreeRDP.xcframework` (static FreeRDP 3.34.2).

## Methodology

- **Server**: FreeRDP 3.34.2 shadow server (`vendor/FreeRDP-udp` + `patches/testbench/0001`),
  headless; its "Sample" subsystem renders a machine-readable pattern: frame number, render
  timestamp (`CLOCK_UPTIME_RAW` µs, low 32 bits, written last, just before the frame is handed to
  the encoder), input echo rows, 8 colour patches, 1-px chroma stripes/checkerboard.
  Motion modes: `small` (16x64 bar inside 1024x256: desktop-like), `bar` (16-px bar sweeping the
  full width; the shadow server encodes the *bounding box* of the damage, so ~half the screen per
  frame), `full` (whole background animates: video-like). H.264 at VBR 10 Mbit/s.
- **Client** (`scripts/bench/naru-bench.c`): Naru's C bridge + FreeRDP, exactly the app's engine;
  reads the pattern from the framebuffer inside Naru's `frame_updated` callback.
  - *latency* = callback time - server render time, same clock on the same machine (valid only on
    loopback). It covers server encode + send + receive + decode + Naru's EndPaint; it does
    **not** include the app's drawing / CALayer / display scan-out (add ~1-2 refreshes on screen).
  - *fps* = distinct frame numbers per second in the measuring window (after warm-up); *drop %* =
    frame numbers the server rendered but the client never showed; *srv render fps* = rate of frame
    numbers (tells server limit from client limit). Server-side encode+send time comes from the
    renderer's own stats line.
  - *CPU* = whole client process (`getrusage`), per second and per delivered frame; the bench's own
    callback work is measured separately and is negligible.
  - *input latency* = pointer move / key sent -> first frame whose echo rows show it (includes up to
    one server frame interval of waiting for the next render).
  - *correctness*: colour patch means vs source, chroma stripe/checker scores (fraction of pixels
    within 48 levels), and `mirror_diff` = pixels where a copy made only from the reported dirty
    rects differs from the framebuffer (0 in every run: Naru's dirty rects are complete).
  - *client dirty MP/frame* = area Naru reports as changed per callback.
  - Naru's own stats API (`naru_session_get_stats`) is sampled at the end of every run: codec,
    transport, hardware decode, caps version.
- **Relay** (`scripts/bench/relay.py`): TCP+UDP proxy on 127.0.0.1 with per-direction delay, UDP
  loss/blackhole, and (new) `tcp_kill`; counts bytes per transport, which is the UDP proof.
- 3 runs per configuration, medians shown; 10-12 s per run (3 s warm-up).

### Harness fixes made in this session
- Ports moved to 34320/34321 (`NARU_BENCH_PORT`), clear of other agents' servers.
- The bench now forces the server's **hardware** VideoToolbox encoder (`--vt-pipelined`). The test
  server's default "low-latency" mode is a *software* encoder (`hardware no` in its log) that drops
  frames when behind, which **corrupts AVC444 for the rest of the session** (see Correctness).
  `NARU_BENCH_VT=lowlatency` keeps the old behaviour (used for the `_ll` blocks, where it is the
  only way to get a 60 fps server at 1080p/1440p).
- The previous `ident` ran the server at 30 fps; the earlier "30 fps" was that cap. Now 60.
- `resize` reused one server for all runs; the shadow server keeps the resized surface, so runs 2-3
  started at the target size and measured nothing. Now one server per run.
- New: `small` motion mode in the server patch (+ regenerated `patches/testbench/0001`), the
  `codecs` matrix over 5 codecs x 3 sizes including RemoteFX and 2560x1440, `motion`, `impair`
  (RTT 20/50 ms, 1 % UDP loss, TCP vs UDP), `reconnect` (relay cuts TCP), stats-API fields,
  per-patch colour values, dirty-area metric, time to first frame; `scripts/bench/tables.py`
  (was referenced by `run-bench.sh` but missing).
- zsh does not word-split `$VAR`: shell snippets that pass FreeRDP options in one variable must run
  under bash (bench.py itself uses argument lists and is unaffected).

### What loopback against a FreeRDP shadow server does and does not tell us
- It **does** measure Naru's own engine work: negotiation, decode path (VideoToolbox, CPU colour
  conversion, AVC444 recombination), dirty-rect reporting, colour correctness, reconnect and
  Display Control handling, UDP tunnel bring-up and its failure modes, client CPU per frame.
- It does **not** say what a Windows host will do: Windows' encoder (much faster than this shadow
  server's ~21 ms/frame hardware or ~11 ms software encode at 1080p; it encodes only damaged
  regions and never re-sends whole progressive surfaces), its frame pacing, its codec choice, its
  RDP-UDP implementation (FEC, loss recovery), and real network behaviour (loopback TCP never
  loses packets; relay delay is a fixed delay with no jitter or bandwidth limit). Every fps cap in the
  small-update table at 1440p/4K is this server. Absolute latency numbers are server-dominated;
  the client's share is (latency - server encode+send) ≈ 1-4 ms for H.264 and legacy updates.
- Both processes share one Mac (10 cores), so server load can steal CPU from the client at 4K.
- No FreeRDP reference client is installed (`sdl-freerdp`, `xfreerdp`, `sdl-freerdp3`, `xfreerdp3`
  not on PATH), so there is no side-by-side with upstream's client; nothing was installed.

## Correctness findings
- **AVC444 vs AVC420 chroma**: AVC444v2 stripes/checker 1.00/1.00 at 1080p, 1440p, 4K (small
  updates); AVC420 0.00/0.00 everywhere (mean error 144 / 187 levels = colour bleeding, expected for
  4:2:0). Progressive / RemoteFX / planar / legacy: 1.00/1.00. Full-motion 4K AVC444 drops to
  1.00/0.47: 10 Mbit/s VBR is too little for 4K motion (encoder quality, not decode).
- **Colour matrix / range**: AVC444 1080p patches: red 251.8/0/0.2, green 0/254/0, blue 0/0/251.5,
  white 254, black 0, grey 127, yellow 252.5/254.2/0, (200,100,50) -> 198/99/48.5. AVC420 within 5,
  progressive within 1, legacy exact. A limited-vs-full range error would put white near 235 / black
  near 16; a BT.601-vs-709 error would shift saturated primaries by 10-30 levels. Neither is present.
- **Dirty rects**: `mirror_diff` = 0 in every run of every codec.
- **AVC444 corruption under an overloaded low-latency software encoder (test-server artifact)**:
  with `FREERDP_VT_LOW_LATENCY=1` (software VT encoder, low-latency rate control) and a server that
  cannot reach its target rate (4K >= 40 fps, 1440p @ 120, 1080p @ 240), every frame is garbage
  (no valid frame code in 10 s, patch errors up to 187, 3/3 runs); same sizes at rates the server
  can hold, and all sizes with the hardware encoder, are correct; AVC420 is never affected.
  `libfreerdp/codec/h264.c` `avc444_compress` sends luma and chroma through one encoder and itself
  warns that dropping only one of the pair desynchronises the two reference chains; the VT
  output callback silently drops `kVTEncodeInfo_FrameDropped` frames
  (`vendor/FreeRDP-udp/libfreerdp/codec/h264_videotoolbox.m` `videotoolbox_encoder_output`).
  That explains it on the encoder side. The client never recovers from such a stream (it stayed
  corrupt across the encoder's 30-frame keyframe interval), but a Windows server is not expected to
  produce it, so this is not filed as a Naru bug.
- **Progressive / RemoteFX** at 4K deliver 7-10 fps with 63-155 ms client CPU per frame because the
  shadow server re-sends every tile of the surface each frame (client dirty area = whole surface,
  8.29 MP at 4K, even in `small` mode; server encode 100-140 ms; the client's
  `progressive_decompress` only invalidates tiles it received). Treat these numbers as "cost of a
  full-surface refresh with this codec", not as typical frame cost.

<!-- TABLES (generated by scripts/bench/tables.py) -->

## Results tables (medians of 3 runs; generated by scripts/bench/tables.py)

Columns: fps delivered; server-rendered fps (frame-number rate); drop %; render->callback latency; whole-process client CPU; CPU ms per delivered frame; server encode+send p50 (from its stats line; '-' or ~0 = server idle waiting on the client); connect = TCP+TLS+RDP handshake to Connected; 1st frame = connect call to first valid frame; colour/chroma; Naru stats API codec; hardware decode (1 yes, -1 n/a); client dirty megapixels per callback.

### Codec x resolution (60 fps target, small updates ~1024x256, TCP, server HW encoder)

| config | fps | srv render fps | drop % | lat p50 / p95 / p99 ms | CPU % | CPU ms/frame | srv enc+send p50 ms | connect ms | 1st frame ms | patch maxdiff | chroma stripes / checker | codec (stats API) | HW dec |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| avc444-1920x1080 | 44.8 | 45.7 | 0.00 | 24.1 / 28.9 / 32.0 | 5.6 | 1.24 | 21.76 | 22 | 293 | 3.5 | 1.00 / 1.00 | H.264 AVC444v2 | 1 | 0.020 |
| avc420-1920x1080 | 47.7 | 48.1 | 0.00 | 22.7 / 23.6 / 26.7 | 4.1 | 0.86 | 20.67 | 22 | 307 | 5.0 | 0.00 / 0.00 | H.264 AVC420 | 1 | 0.020 |
| progressive-1920x1080 | 37.1 | 38.2 | 0.00 | 41.9 / 48.3 / 51.0 | 60.1 | 15.63 | 26.09 | 23 | 170 | 1.0 | 1.00 / 1.00 | Progressive | -1 | 2.070 |
| rfx-1920x1080 | 36.2 | 36.5 | 0.00 | 53.6 / 56.0 / 59.2 | 117.3 | 32.44 | 27.32 | 22 | 173 | 1.0 | 1.00 / 1.00 | RemoteFX | -1 | 2.070 |
| legacy-1920x1080 | 60.0 | 60.0 | 0.00 | 2.1 / 3.8 / 5.3 | 3.5 | 0.59 | 1.65 | 24 | 55 | 0.0 | 1.00 / 1.00 | Bitmap (legacy) | -1 | 0.160 |
| avc444-2560x1440 | 27.3 | 27.0 | 0.00 | 38.3 / 45.2 / 45.9 | 3.9 | 1.40 | 35.55 | 23 | 302 | 3.5 | 1.00 / 1.00 | H.264 AVC444v2 | 1 | 0.020 |
| avc420-2560x1440 | 28.5 | 28.2 | 0.00 | 36.9 / 45.6 / 47.5 | 3.4 | 1.21 | 34.48 | 24 | 296 | 5.0 | 0.00 / 0.00 | H.264 AVC420 | 1 | 0.020 |
| progressive-2560x1440 | 21.6 | 21.9 | 0.00 | 73.8 / 81.5 / 85.2 | 61.9 | 28.39 | 44.78 | 22 | 216 | 1.0 | 1.00 / 1.00 | Progressive | -1 | 3.690 |
| rfx-2560x1440 | 18.9 | 19.0 | 0.00 | 101.0 / 112.9 / 115.0 | 115.7 | 61.30 | 52.24 | 23 | 217 | 1.0 | 1.00 / 1.00 | RemoteFX | -1 | 3.690 |
| legacy-2560x1440 | 60.0 | 59.6 | 0.00 | 2.4 / 5.8 / 6.7 | 4.4 | 0.74 | 1.87 | 22 | 62 | 0.0 | 1.00 / 1.00 | Bitmap (legacy) | -1 | 0.160 |
| avc444-3840x2160 | 24.6 | 21.3 | 0.00 | 50.5 / 53.1 / 53.4 | 3.5 | 1.40 | 46.53 | 25 | 361 | 3.2 | 1.00 / 1.00 | H.264 AVC444v2 | 1 | 0.020 |
| avc420-3840x2160 | 25.1 | 22.5 | 0.00 | 46.4 / 52.6 / 54.6 | 3.2 | 1.08 | 43.62 | 26 | 405 | 4.0 | 0.00 / 0.00 | H.264 AVC420 | 1 | 0.020 |
| progressive-3840x2160 | 9.6 | 9.6 | 0.00 | 165.9 / 179.7 / 181.8 | 58.7 | 62.66 | 102.84 | 25 | 320 | 1.0 | 1.00 / 1.00 | Progressive | -1 | 8.290 |
| rfx-3840x2160 | 8.4 | 8.4 | 0.00 | 229.1 / 241.7 / 244.9 | 113.8 | 135.40 | 118.38 | 25 | 342 | 1.0 | 1.00 / 1.00 | RemoteFX | -1 | 8.290 |
| legacy-3840x2160 | 60.0 | 60.0 | 0.00 | 4.1 / 6.0 / 6.8 | 5.3 | 0.89 | 3.82 | 25 | 100 | 0.0 | 1.00 / 1.00 | Bitmap (legacy) | -1 | 0.160 |

### H.264 with the server's low-latency software encoder (60 fps target, small updates, TCP)

| config | fps | srv render fps | drop % | lat p50 / p95 / p99 ms | CPU % | CPU ms/frame | srv enc+send p50 ms | connect ms | 1st frame ms | patch maxdiff | chroma stripes / checker | codec (stats API) | HW dec |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| avc444-1920x1080 | 60.0 | 60.0 | 0.00 | 13.2 / 14.0 / 14.6 | 9.0 | 1.51 | 10.79 | 22 | 266 | 3.5 | 1.00 / 1.00 | H.264 AVC444v2 | 1 | 0.020 |
| avc420-1920x1080 | 60.0 | 60.0 | 0.00 | 10.8 / 12.8 / 13.3 | 5.8 | 0.98 | 8.92 | 22 | 269 | 5.0 | 0.00 / 0.00 | H.264 AVC420 | 1 | 0.020 |
| avc444-2560x1440 | 60.0 | 60.0 | 0.00 | 17.6 / 18.4 / 18.9 | 7.7 | 1.29 | 15.06 | 23 | 299 | 4.5 | 1.00 / 1.00 | H.264 AVC444v2 | 1 | 0.020 |
| avc420-2560x1440 | 60.0 | 60.0 | 0.00 | 15.7 / 16.7 / 17.4 | 5.6 | 0.93 | 13.42 | 23 | 266 | 5.0 | 0.00 / 0.00 | H.264 AVC420 | 1 | 0.020 |
| avc444-3840x2160 | 0.0 | 34.4 | 0.00 | 0.0 / 0.0 / 0.0 | 0.0 | 0.00 | 28.96 | 25 | - | 187.5 | 0.20 / 0.23 | H.264 AVC444v2 | 1 | 0.050 |
| avc420-3840x2160 | 38.0 | 38.3 | 0.00 | 30.3 / 31.2 / 33.1 | 4.0 | 1.04 | 25.99 | 25 | 305 | 8.0 | 0.00 / 0.00 | H.264 AVC420 | 1 | 0.020 |

### Codec x resolution, large updates (sweeping bar: ~half the screen per frame, TCP)

| config | fps | srv render fps | drop % | lat p50 / p95 / p99 ms | CPU % | CPU ms/frame | srv enc+send p50 ms | connect ms | 1st frame ms | patch maxdiff | chroma stripes / checker | codec (stats API) | HW dec |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| avc444-1920x1080 | 44.9 | 53.9 | 0.00 | 25.0 / 28.4 / 29.7 | 8.8 | 1.93 | 21.18 | 23 | 289 | 3.5 | 1.00 / 1.00 | H.264 AVC444v2 | 1 | - |
| avc420-1920x1080 | 51.7 | 47.4 | 0.00 | 23.0 / 23.9 / 25.1 | 6.1 | 1.16 | 21.03 | 24 | 280 | 5.0 | 0.00 / 0.00 | H.264 AVC420 | 1 | - |
| progressive-1920x1080 | 35.3 | 37.2 | 0.00 | 44.4 / 48.2 / 49.5 | 56.0 | 15.84 | 26.71 | 23 | 196 | 1.0 | 1.00 / 1.00 | Progressive | -1 | - |
| rfx-1920x1080 | 31.6 | 30.9 | 0.00 | 59.2 / 71.0 / 90.0 | 113.4 | 35.82 | 31.29 | 22 | 195 | 1.0 | 1.00 / 1.00 | RemoteFX | -1 | - |
| legacy-1920x1080 | 60.0 | 60.0 | 0.00 | 9.5 / 18.8 / 20.5 | 15.4 | 2.57 | 7.62 | 25 | 56 | 0.0 | 1.00 / 1.00 | Bitmap (legacy) | -1 | - |
| avc444-2560x1440 | 27.6 | 27.6 | 0.00 | 39.7 / 43.2 / 46.1 | 6.6 | 2.38 | 35.90 | 23 | 283 | 4.0 | 1.00 / 1.00 | H.264 AVC444v2 | 1 | - |
| avc420-2560x1440 | 27.9 | 28.7 | 0.00 | 37.6 / 48.0 / 49.1 | 5.6 | 2.01 | 34.13 | 22 | 289 | 5.0 | 0.00 / 0.00 | H.264 AVC420 | 1 | - |
| progressive-2560x1440 | 21.4 | 21.5 | 0.00 | 74.6 / 81.2 / 89.5 | 60.9 | 28.27 | 46.41 | 22 | 218 | 1.0 | 1.00 / 1.00 | Progressive | -1 | - |
| rfx-2560x1440 | 17.2 | 18.6 | 0.00 | 108.4 / 138.6 / 144.5 | 114.9 | 68.28 | 53.44 | 24 | 247 | 1.0 | 1.00 / 1.00 | RemoteFX | -1 | - |
| legacy-2560x1440 | 53.1 | 51.3 | 0.00 | 20.4 / 33.6 / 35.5 | 23.2 | 4.66 | 11.65 | 27 | 64 | 0.0 | 1.00 / 1.00 | Bitmap (legacy) | -1 | - |
| avc444-3840x2160 | 24.0 | 21.6 | 0.00 | 39.2 / 60.1 / 62.1 | 7.0 | 2.94 | 51.07 | 27 | 387 | 3.0 | 1.00 / 1.00 | H.264 AVC444v2 | 1 | - |
| avc420-3840x2160 | 35.1 | 35.3 | 0.00 | 33.0 / 34.5 / 35.9 | 6.7 | 1.92 | 28.22 | 26 | 296 | 4.0 | 0.00 / 0.00 | H.264 AVC420 | 1 | - |
| progressive-3840x2160 | 7.7 | 7.6 | 0.00 | 204.7 / 224.9 / 227.3 | 50.9 | 65.04 | 134.47 | 26 | 346 | 1.0 | 1.00 / 1.00 | Progressive | -1 | - |
| rfx-3840x2160 | 6.3 | 6.9 | 0.00 | 287.4 / 506.8 / 700.4 | 96.5 | 153.34 | 143.07 | 30 | 498 | 1.0 | 1.00 / 1.00 | RemoteFX | -1 | - |
| legacy-3840x2160 | 23.1 | 21.3 | 0.00 | 53.9 / 64.8 / 66.0 | 29.6 | 10.64 | 46.83 | 29 | 108 | 0.0 | 1.00 / 1.00 | Bitmap (legacy) | -1 | - |

### Full-screen motion (60 fps target, TCP)

| config | fps | srv render fps | drop % | lat p50 / p95 / p99 ms | CPU % | CPU ms/frame | srv enc+send p50 ms | connect ms | 1st frame ms | patch maxdiff | chroma stripes / checker | codec (stats API) | HW dec |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| avc444-1920x1080-full | 23.0 | 21.9 | 13.48 | 134.5 / 334.7 / 345.2 | 103.5 | 44.88 | 40.14 | 23 | 285 | 3.5 | 1.00 / 1.00 | H.264 AVC444v2 | 1 | 1.720 |
| avc420-1920x1080-full | 38.4 | 38.5 | 0.00 | 34.3 / 36.6 / 37.9 | 73.0 | 18.94 | 20.93 | 22 | 268 | 5.0 | 0.00 / 0.00 | H.264 AVC420 | 1 | 1.720 |
| progressive-1920x1080-full | 30.2 | 28.1 | 0.00 | 47.8 / 51.0 / 59.3 | 68.0 | 22.45 | 30.03 | 21 | 181 | 1.0 | 1.00 / 1.00 | Progressive | -1 | 2.070 |
| avc444-2560x1440-full | 12.7 | 28.5 | 64.85 | 628.3 / 656.1 / 664.1 | 133.4 | 104.88 | 0.09 | 22 | 302 | 3.5 | 1.00 / 0.97 | H.264 AVC444v2 | 1 | 3.220 |
| avc420-2560x1440-full | 27.4 | 23.1 | 2.14 | 60.1 / 197.2 / 202.7 | 126.3 | 45.75 | 34.12 | 22 | 270 | 5.0 | 0.00 / 0.00 | H.264 AVC420 | 1 | 3.210 |
| progressive-2560x1440-full | 16.7 | 16.8 | 0.00 | 87.1 / 90.1 / 91.2 | 68.1 | 40.57 | 50.85 | 23 | 213 | 1.0 | 1.00 / 1.00 | Progressive | -1 | 3.690 |
| avc444-3840x2160-full | 11.7 | 9.7 | 0.00 | 105.2 / 109.6 / 110.4 | 36.3 | 30.96 | 83.10 | 24 | 370 | 9.0 | 1.00 / 0.47 | H.264 AVC444v2 | 1 | 8.290 |
| avc420-3840x2160-full | 21.4 | 20.0 | 0.00 | 27.1 / 51.4 / 51.9 | 24.8 | 11.62 | 19.20 | 24 | 323 | 9.0 | 0.00 / 0.00 | H.264 AVC420 | 1 | 8.290 |
| progressive-3840x2160-full | 7.5 | 7.5 | 0.00 | 187.8 / 195.2 / 204.9 | 65.8 | 86.62 | 111.06 | 25 | 315 | 1.0 | 1.00 / 1.00 | Progressive | -1 | 8.290 |

### Server frame rate 30 / 60 / 120 (1080p)

| config | fps | srv render fps | drop % | lat p50 / p95 / p99 ms | CPU % | CPU ms/frame | srv enc+send p50 ms | connect ms | 1st frame ms | patch maxdiff | chroma stripes / checker | codec (stats API) | HW dec |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| avc444-1080p-30 | 30.0 | 30.0 | 0.00 | 29.4 / 55.9 / 60.4 | 11.9 | 3.96 | 24.17 | 22 | 287 | 3.0 | 1.00 / 1.00 | H.264 AVC444v2 | 1 | 0.090 |
| avc444-1080p-60 | 36.7 | 35.8 | 0.00 | 30.1 / 54.9 / 58.6 | 13.9 | 3.78 | 25.22 | 23 | 273 | 3.5 | 1.00 / 1.00 | H.264 AVC444v2 | 1 | 0.090 |
| avc444-1080p-120 | 41.5 | 36.2 | 0.00 | 30.3 / 55.0 / 58.7 | 14.3 | 3.44 | 25.17 | 22 | 263 | 3.0 | 1.00 / 1.00 | H.264 AVC444v2 | 1 | 0.090 |
| avc420-1080p-30 | 30.0 | 30.0 | 0.00 | 29.3 / 32.3 / 35.9 | 9.0 | 2.99 | 23.52 | 22 | 280 | 3.0 | 0.00 / 0.00 | H.264 AVC420 | 1 | 0.090 |
| avc420-1080p-60 | 38.8 | 39.5 | 0.00 | 30.9 / 34.0 / 36.6 | 10.8 | 2.80 | 25.03 | 21 | 246 | 5.0 | 0.00 / 0.00 | H.264 AVC420 | 1 | 0.090 |
| avc420-1080p-120 | 43.7 | 38.5 | 0.00 | 30.4 / 33.4 / 37.0 | 10.9 | 2.49 | 25.22 | 21 | 243 | 4.0 | 0.00 / 0.00 | H.264 AVC420 | 1 | 0.090 |
| progressive-1080p-30 | 30.0 | 29.9 | 0.00 | 33.3 / 37.3 / 39.7 | 35.9 | 11.94 | 21.77 | 22 | 180 | 1.0 | 1.00 / 1.00 | Progressive | -1 | 2.070 |
| progressive-1080p-60 | 41.0 | 41.3 | 0.35 | 39.1 / 41.2 / 41.9 | 63.1 | 15.46 | 24.12 | 22 | 171 | 1.0 | 1.00 / 1.00 | Progressive | -1 | 2.070 |
| progressive-1080p-120 | 41.5 | 41.6 | 0.00 | 38.7 / 41.0 / 42.1 | 64.1 | 15.39 | 23.93 | 21 | 158 | 1.0 | 1.00 / 1.00 | Progressive | -1 | 2.070 |

### Transport and impairment: AVC444 1080p60, server low-latency encoder (keeps up: 60 fps), small updates

| case | fps | drop % | lat p50 / p95 / p99 ms | pointer in→display p50 / p95 ms | key p50 ms | lost probes | connect ms | 1st frame ms | relay TCP s→c MB | relay UDP s→c MB | transport (stats API) |
|---|---|---|---|---|---|---|---|---|---|---|---|
| tcp-clean | 60.0 | 0.00 | 12.4 / 21.6 / 24.3 | 34.6 / 40.6 | 35.3 | 0 | 26 | 290 | 0.20 | 0.00 | TCP |
| tcp-rtt20 | 60.0 | 0.00 | 22.6 / 30.9 / 32.1 | 48.7 / 59.9 | 51.2 | 0 | 194 | 519 | 0.20 | 0.00 | TCP |
| tcp-rtt50 | 60.0 | 0.00 | 37.8 / 46.8 / 48.1 | 82.2 / 89.4 | 80.4 | 0 | 452 | 869 | 0.20 | 0.00 | TCP |
| udp-clean | 60.0 | 0.00 | 12.5 / 21.4 / 23.9 | 32.2 / 39.9 | 35.1 | 0 | 24 | 263 | 0.04 | 0.17 | UDP + TCP |
| udp-rtt20 | 60.0 | 0.00 | 22.3 / 30.6 / 32.5 | 50.6 / 59.7 | 48.5 | 0 | 173 | 501 | 0.04 | 0.17 | UDP + TCP |
| udp-rtt50 | 60.0 | 0.00 | 37.6 / 45.9 / 48.6 | 79.8 / 87.4 | 80.6 | 0 | 393 | 807 | 0.04 | 0.16 | UDP + TCP |
| udp-loss1 | 55.1 | 7.85 | 12.7 / 23.6 / 50.2 | 34.1 / 59.0 | 35.6 | 0 | 24 | 275 | 0.04 | 0.16 | UDP + TCP |
| udp-rtt50-loss1 | 54.4 | 8.79 | 37.7 / 51.6 / 125.0 | 79.5 / 176.8 | 84.6 | 0 | 393 | 826 | 0.04 | 0.16 | UDP + TCP |

### Transport and impairment: AVC444 1080p60, server HW encoder (overloaded: ~42 fps), sweeping bar

| case | fps | drop % | lat p50 / p95 / p99 ms | pointer in→display p50 / p95 ms | key p50 ms | lost probes | connect ms | 1st frame ms | relay TCP s→c MB | relay UDP s→c MB | transport (stats API) |
|---|---|---|---|---|---|---|---|---|---|---|---|
| tcp-clean | 41.6 | 0.00 | 25.1 / 46.4 / 49.4 | 100.8 / 146.6 | 102.7 | 0 | 24 | 307 | 0.23 | 0.00 | TCP |
| tcp-rtt20 | 41.7 | 0.00 | 35.9 / 57.5 / 60.0 | 124.6 / 220.8 | 117.0 | 0 | 194 | 523 | 0.23 | 0.00 | TCP |
| tcp-rtt50 | 42.2 | 0.00 | 50.4 / 71.3 / 72.6 | 162.9 / 226.8 | 152.9 | 0 | 440 | 876 | 0.23 | 0.00 | TCP |
| udp-clean | 41.5 | 0.00 | 25.1 / 46.1 / 50.4 | 82.5 / 98.8 | 77.8 | 0 | 24 | 269 | 0.04 | 0.20 | UDP + TCP |
| udp-rtt20 | 42.1 | 0.00 | 35.6 / 56.2 / 58.8 | 99.6 / 109.2 | 103.2 | 0 | 170 | 490 | 0.04 | 0.20 | UDP + TCP |
| udp-rtt50 | 42.1 | 0.00 | 50.4 / 70.9 / 73.3 | 131.3 / 143.7 | 121.0 | 0 | 388 | 793 | 0.04 | 0.19 | UDP + TCP |
| udp-loss1 | 40.0 | 5.12 | 25.5 / 53.6 / 106.4 | 83.5 / 125.7 | 69.1 | 0 | 23 | 272 | 0.04 | 0.20 | UDP + TCP |
| udp-rtt50-loss1 | 40.0 | 7.39 | 50.1 / 125.2 / 165.0 | 135.4 / 183.7 | 131.3 | 0 | 387 | 801 | 0.04 | 0.18 | UDP + TCP |

### Dynamic resize (Display Control)

| case | desktop resized after ms | first new-size frame after ms | fps | invalid |
|---|---|---|---|---|
| avc444-1920x1080-to-1600x900 | 122.3 (118.7-139.0) | 137.3 (135.5-155.1) | 56.3 | 0 |
| avc444-1920x1080-to-2560x1440 | 162.8 (161.8-171.8) | 186.8 (186.8-198.8) | 52.7 | 0 |
| avc444-1920x1080-to-3840x2160 | 219.8 (216.8-227.6) | 269.3 (262.0-275.3) | 47.3 | 0 |
| avc444-3840x2160-to-1920x1080 | 157.4 (133.4-165.9) | 183.7 (169.7-196.7) | 50.5 | 0 |
| progressive-1920x1080-to-1600x900 | 103.6 (90.7-113.8) | 116.1 (103.2-126.6) | 46.8 | 0 |
| legacy-1920x1080-to-1600x900 | 22.3 (17.4-22.7) | 52.6 (42.2-58.5) | 59.9 | 0 |

### reconnect

| run | reconnects | largest frame gap s | gap from / to s | states | disconnect |
|---|---|---|---|---|---|
| 0 | 1 | 0.135 | 6.033 / 6.167 | 0.0:connecting 0.025:connected 6.042:reconnecting 6.078:connected 25.02:disconnected | error=0x0   | info=0x0  | byUser=1 |
| 1 | 1 | 0.125 | 6.019 / 6.144 | 0.0:connecting 0.023:connected 6.017:reconnecting 6.063:connected 25.022:disconnected | error=0x0   | info=0x0  | byUser=1 |
| 2 | 1 | 0.15 | 6.001 / 6.151 | 0.0:connecting 0.023:connected 6.017:reconnecting 6.065:connected 25.023:disconnected | error=0x0   | info=0x0  | byUser=1 |

### UDP verdict details

Client build: `WITH_RDPEUDP=ON` (logged as experimental at every start). Payload proof (udp_proof, AVC444 1080p60 full motion + rdpsnd tone, through relay.py, 10 s):

| client option | relay TCP s->c MB | relay UDP s->c MB | UDP datagrams s->c | stats API transport |
|---|---|---|---|---|
| udp | 1.97 | 4.95 | 4233 | UDP + TCP |
| udp-preferred | 1.96 | 4.95 | 4242 | UDP + TCP |
| tcp-only | 6.97 | 0.00 | 0 | TCP |

Server log: `Soft-Sync Request: 2 dynamic channel(s) are moving to the UDP tunnel`; client: `Soft-Sync: 1 tunnel(s) will carry dynamic channel data`. `udp` and `udp-preferred` behave identically here.

Connection setup by multitransport option (AVC420 30 fps; medians of 3):

| server / client option | connect ms | first frame ms | transport (stats API) | relay UDP s->c bytes |
|---|---|---|---|---|
| server-udp/udp-direct | 22.7 | 293.6 | UDP + TCP | direct |
| server-udp/udp-relay | 25.1 | 280.9 | UDP + TCP | 123114 |
| server-udp/udp-relay-blackholed | 24.7 | 292.8 | TCP | 0 |
| server-udp/udp-preferred-relay | 23.4 | 277.9 | UDP + TCP | 125048 |
| server-udp/tcp-only-relay | 23.8 | 258.8 | TCP | 0 |
| server-udp/no-multitransport-relay | 22.6 | 264.4 | TCP | 0 |
| server-udp/absent-option-relay | 3032.2 | 3325.1 | TCP | 0 |
| server-udp/absent-option-relay-blackholed | 3031.2 | 3343.8 | TCP | 0 |
| server-no-udp/udp-relay | 3035.5 | 3327.4 | TCP | 0 |
| server-no-udp/tcp-only-relay | 24.9 | 296.2 | TCP | 0 |
| server-no-udp/no-multitransport-relay | 22.2 | 269.0 | TCP | 0 |
| server-no-udp/absent-option-relay | 3030.6 | 3325.7 | TCP | 0 |

Reading: Naru's two settings (`/multitransport:udp` when UDP is on, `/multitransport:tcp-only` when off)
connect in ~25 ms, and a UDP-blackholed path costs nothing at connect time (Soft-Sync: TCP carries
everything until the tunnel is ready). The 3 s stalls appear only (a) with *no* `/multitransport`
option (FreeRDP's default advertises UDP without Soft-Sync; Naru never does this) and (b) with
`/multitransport:udp` against this shadow server *without* `+multitransport`, which still sends an
Initiate Multitransport Request but does not listen, so the client waits for 3 SYN timeouts
(`rdpudp_fail: no SYN+ACK from the server`) while the server waits for the answer. Whether a Windows
host with UDP disabled behaves like (b) is not known from here.

UDP blackholed mid-session (udp_death, AVC444 1080p60, 40 s runs):

| case | largest frame gap s (3 runs) | reconnects | transport at end |
|---|---|---|---|
| drop-stays | 14.696, 14.7, 14.684 | 1, 1, 1 | TCP |
| drop-5s-then-restore | 5.527, 5.496, 5.46 | 0, 0, 0 | UDP + TCP |

NLA (NTLM, SAM file): good password connect 24.9 ms, first frame 279.6 ms; wrong password -> `error=0x20014 ERRCONNECT_LOGON_FAILURE Logon failed. | info=0x0  | byUser=0` (clean error, no hang).

Blocks not run: `ceiling`, `udp_pacing` (superseded by `impair`/`impair_ll`). Interim timings from the previous agent's run are in `build/bench/prev-run/`.
