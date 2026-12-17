# Client graphics performance (60 / 120 fps): work log and results

STATUS (2026-12-17 ~08:40, renderer-track agent): **DONE** for the local scope. Milestone 1 (CPU path)
and milestone 2 (GPU post-decode path) are in the merged engine now in `Frameworks/` (0001+0003-0006; patch
0004 unchanged by this agent). GPU path = default (H264_METAL_DEFAULT 1, `FREERDP_H264_METAL=0` forces the
CPU path) - decision and evidence in "Milestone 2". Colour check automated (`scripts/bench/decbench/colorcheck.sh`,
PASS). Presentation at 60/120 Hz measured in the real session window. Frame interpolation is wired into the
renderer (interpolation.md §6). Left: see "Open" at the end.

Machine: M1 Max (10 cores), macOS 27, loopback against the patched FreeRDP shadow test server
(`scripts/test-gfx-server.sh`, full-motion pattern), same harness as `bench.md`.

## Milestone 1: thread-pool fix in the YUV decode path (patch 0004, staged engine)

### Profile (verified before changing anything)
`sample` of naru-bench, AVC444 1080p full motion, baseline engine (`Frameworks/` = 0001+0003):
the rdpgfx thread is in `gdi_SurfaceCommand` 982/1005 samples; ~75 % of those are
`winpr_SubmitThreadpoolWork -> CountdownEvent_AddCount -> EnterCriticalSection` (pool_decode in
yuv.c submits one WinPR work item per tile; every worker signals the same CountdownEvent lock),
VideoToolbox decode itself is ~7 %. `neon_YUV444ToX` / `neon_LumaToYUV444` /
`neon_ChromaV2ToYUV444` are visible but small. Bench.md's diagnosis holds.
(`YUV_TILE_SIZE` is 512 in this build, not 64: fewer items, but the lock is still the bottleneck.)

### Change (`patches/0004-client-decode-performance.patch`, libfreerdp/codec/yuv.c, h264.c, h264.h)
1. `pool_decode` / `pool_decode_rect`: work is cut into full-width bands of 64 rows (multiple of 16,
   so 2x2 chroma blocks and the AVC444v1 16-row auxiliary blocks fall where they do for the whole
   rectangle) and run with `dispatch_apply_f` (libdispatch: no per-item allocation, no shared
   lock); batches under 64 K pixels run inline. Non-Apple builds keep the WinPR pool with the
   same bands.
2. AVC444 combine: rectangles are combined one after another (bands of one rectangle in
   parallel). Upstream combined all rectangles of a view concurrently; the combine writes a few
   samples past a rectangle's right edge (vector read-modify-write), so adjacent rectangles
   raced: **upstream output for multi-rectangle AVC444 updates is nondeterministic** (decbench
   mode 1: base hashes differ run to run; patched: identical every run and identical to a
   single-threaded build of the same code).
3. AVC444 with LC=0 (luma + chroma in one PDU): both views are combined first and the union of
   their rectangles is converted to RGB once (upstream converted after each view: up to 2x the
   YUV444->RGB work). Only views that produced a picture contribute their rectangles.

### Correctness
- `decbench` (scratch `perf/decbench/`): full-motion AVC420 / AVC444v1 / AVC444v2 streams from
  FreeRDP's own encoder, 60 frames each at 1920x1080 and 1366x768, decoded through
  `avc420_decompress` / `avc444_decompress` into a gdi-layout surface. Full-frame rects: per-frame
  output hashes of patched == baseline (bit-identical) for all three codecs at both sizes.
  Multi-rectangle (odd sizes/offsets): AVC420 identical; AVC444 deterministic and equal to the
  single-threaded build; baseline is nondeterministic there (race, see 2.).
- End-to-end bench: patch_maxdiff and chroma stripes/checker unchanged (table below).

### Results: full-screen motion, server HW encoder (`--vt-pipelined`), 60 fps target, 3 runs, medians

| config | engine | fps | srv fps | drop % | lat p50 / p95 ms | client CPU % | CPU ms/frame | srv enc p50 ms | maxdiff | stripes / checker |
|---|---|---|---|---|---|---|---|---|---|---|
| AVC444 1080p | before | 23.3 | 22.2 | 12.00 | 81.9 / 325.3 | 99.9 | 42.87 | 40.14 | 3.5 | 1.00 / 1.00 |
| AVC444 1080p | after  | 20.8 | 20.7 | 0.00 | 49.9 / 51.2 | 11.5 | **5.56** | 41.33 | 3.5 | 1.00 / 1.00 |
| AVC420 1080p | before | 38.5 | 38.5 | 0.00 | 33.6 / 35.5 | 70.4 | 18.29 | 20.89 | 5.0 | 0.00 / 0.00 |
| AVC420 1080p | after  | 37.4 | 37.4 | 0.00 | 24.8 / 26.5 | 20.1 | **5.36** | 20.95 | 5.0 | 0.00 / 0.00 |
| AVC444 1440p | before | 12.5 | 28.8 | 67.59 | 639.0 / 650.3 | 133.9 | 107.76 | 0.08 | 4.0 | 1.00 / 0.97 |
| AVC444 1440p | after  | 13.2 | 12.8 | 0.00 | 81.2 / 83.0 | 12.5 | **9.41** | 67.20 | 4.0 | 1.00 / 1.00 |
| AVC420 1440p | before | 26.7 | 23.0 | 0.00 | 58.9 / 89.3 | 111.8 | 41.74 | 34.16 | 5.0 | 0.00 / 0.00 |
| AVC420 1440p | after  | 26.9 | 23.5 | 0.00 | 38.3 / 39.2 | 24.2 | **8.99** | 33.62 | 5.0 | 0.00 / 0.00 |
| AVC444 4K | before | 11.8 | 9.9 | 0.00 | 104.2 / 110.2 | 36.7 | 30.84 | 83.07 | 6.3 | 1.00 / 0.37 |
| AVC444 4K | after  | 12.1 | 10.2 | 0.00 | 97.5 / 101.4 | 17.3 | **14.17** | 81.39 | 7.8 | 1.00 / 0.44 |
| AVC420 4K | before | 21.5 | 20.2 | 0.00 | 27.3 / 51.6 | 25.1 | 11.71 | 19.15 | 9.0 | 0.00 / 0.00 |
| AVC420 4K | after  | 21.6 | 20.3 | 0.00 | 26.3 / 50.7 | 16.5 | **7.65** | 19.31 | 10.0 | 0.00 / 0.00 |

Reading: the client is no longer the bottleneck anywhere in this table; fps now equals the
server's render/encode rate (its HW encoder needs 21 ms per AVC420 1080p frame and ~41 ms for the
two AVC444 views). Drops and the 0.3-0.6 s latency tails are gone. Raw: `build/perf/base`,
`build/perf/cpu1` (`results.json`, `raw/motion/...`). 4K checker 0.37/0.44: encoder quality at
10 Mbit/s (bench.md), not decode.

### Client-only decode cost (decbench, no server, no network; per frame, after warm-up)
Includes the VideoToolbox decode itself (two decodes per AVC444 frame).

| stream | before: wall p50 / CPU ms | after: wall p50 / CPU ms |
|---|---|---|
| AVC420 1080p | 1.77 / 1.99 | 1.62 / 1.19 |
| AVC444v2 1080p | 5.42 / 5.76 | 4.11 / 2.98 |
| AVC420 1440p | 2.67 / 3.71 | 2.42 / 2.17 |
| AVC444v2 1440p | 7.94 / 10.69 | 6.56 / 5.71 |
| AVC420 4K | 5.23 / 8.83 | 4.72 / 4.98 |
| AVC444v2 4K | 16.34 / 27.18 | 12.03 / 11.51 |

(the end-to-end CPU ms/frame above is higher than decbench because it also covers the network
stack, ZGFX, the surface->primary copy and the bench's own per-frame checks, and it runs next to
the server process on the same 10 cores.)

## Harness changes (no measurement change)
- `scripts/bench/build-client.sh`: `NARU_BENCH_BIN` (output dir) and `NARU_BENCH_XC` (xcframework)
  for A/B builds; defaults unchanged.
- `scripts/bench/bench.py`: `NARU_BENCH_CLIENT`, `NARU_BENCH_OUT` (results dir),
  `NARU_BENCH_SIZES`, and `NARU_BENCH_CODECS` / `NARU_BENCH_FPS` now also apply to the `motion`
  block; defaults unchanged.

## Milestone 2: GPU post-decode path (patch 0004, `libfreerdp/codec/h264_metal.{h,m}`)

VideoToolbox output (IOSurface) and the caller's gdi surface are mapped into Metal (unified memory, no copy;
mappings cached); compute kernels do the AVC444 view combine and YUV->BGRX with FreeRDP's integer arithmetic
(batched: one dispatch per kernel per frame, not per tile). Any GPU failure falls back to the CPU for that
frame. **Switch:** compile-time default `H264_METAL_DEFAULT` (1 = GPU) in h264_metal.m; at run time the
environment variable `FREERDP_H264_METAL=0|1` (read once per process); `FREERDP_H264_METAL_STATS=1` logs
GPU timing. No profile setting (not needed: the outputs are bit-identical).

### Correctness / colour (hdr.md P0) - automated: `scripts/bench/decbench/colorcheck.sh [sizes]`
- `decbench formula`: FreeRDP's YUV->RGB (shared by the CPU path and the Metal kernels) vs the ideal
  full-range BT.709 matrix over all 16.7 M Y'CbCr triples: **max |diff| 1 level per channel** (rounding
  of the 8-bit integer coefficients 403/48/120/475 >> 8), NEON == generic bit for bit.
- GPU path vs CPU path, AVC420 / AVC444v1 / AVC444v2, 1366x768, 1920x1080, 2560x1440, 2560x1600, 3840x2160,
  three rect layouts (full frame, odd-sized rects, 64x64 server tile grid), 60 frames each: **all 45
  combinations bit-identical** (per-frame FNV hash; on a mismatch the script dumps 8 frames, prints the max
  per-channel diff and deletes the dumps). Log: `build/perf/colorcheck.log`. Exit status != 0 on failure.
- Layer tagging: `MetalDesktopView` keeps `colorspace = sRGB` (the render harness reports it on every run:
  `layer_colorspace = kCGColorSpaceSRGB`); `copyDisplayedImage` tags sRGB.
- WARNING for whoever runs it: an earlier version of the script dumped every frame of every size
  (5.3 GB) and filled the disk (it is at ~6 GB free). Fixed: max 8 frames, deleted right after.

### End-to-end, GPU vs CPU path (bench.py motion, server HW encoder, 3 runs, medians)

| config | path | fps | lat p50 / p95 ms | client CPU % | CPU ms/frame | maxdiff | stripes/checker |
|---|---|---|---|---|---|---|---|
| AVC444 1080p | CPU | 20.5 | 50.3 / 51.4 | 12.0 | 5.87 | 3.5 | 1.00/1.00 |
| AVC444 1080p | GPU | 20.6 | 48.5 / 49.6 | 7.3 | **3.55** | 3.5 | 1.00/1.00 |
| AVC420 1080p | CPU | 37.0 | 25.7 / 27.0 | 10.1 | 2.73 | 5.0 | 0/0 |
| AVC420 1080p | GPU | 37.0 | 25.3 / 26.8 | 9.6 | **2.57** | 5.0 | 0/0 |
| AVC444 1440p | CPU | 13.0 | 82.3 / 84.3 | 12.8 | 9.79 | 4.0 | 1.00/1.00 |
| AVC444 1440p | GPU | 12.9 | 79.9 / 82.1 | 7.4 | **5.74** | 3.5 | 1.00/0.97 |
| AVC420 1440p | CPU | 25.9 | 39.9 / 41.1 | 11.6 | 4.50 | 5.0 | 0/0 |
| AVC420 1440p | GPU | 26.0 | 39.0 / 40.1 | 9.6 | **3.71** | 5.0 | 0/0 |
| AVC444 2560x1600 | CPU | 13.4 | 88.2 / 91.5 | 12.2 | 10.64 | 3.5 | 1.00/1.00 |
| AVC444 2560x1600 | GPU | 13.1 | 83.4 / 87.3 | 7.4 | **5.56** | 3.5 | 1.00/1.00 |
| AVC420 2560x1600 | CPU | 25.4 | 42.7 / 45.0 | 12.4 | 4.86 | 4.0 | 0/0 |
| AVC420 2560x1600 | GPU | 25.2 | 42.1 / 43.7 | 9.9 | **3.95** | 4.0 | 0/0 |
| AVC444 4K | CPU | 11.8 | 100.1 / 104.7 | 18.3 | 15.57 | 5.8 | 1.00/0.38 |
| AVC444 4K | GPU | 11.8 | 99.1 / 104.3 | 8.4 | **7.09** | 8.5 | 1.00/0.39 |
| AVC420 4K | CPU | 21.4 | 26.2 / 50.8 | 16.5 | 7.72 | 9.0 | 0/0 |
| AVC420 4K | GPU | 21.5 | 26.5 / 51.1 | 9.1 | **4.23** | 10.0 | 0/0 |

Raw: `build/perf/e2e-{gpu,cpu}-hw` (1080p/1440p/4K, previous agent, staged perf engine = same 0004),
`build/perf/e2e1600-{gpu,cpu}` (2560x1600, current Frameworks engine, `build/perf/run-e2e-1600.sh`).
maxdiff (source pattern vs decoded patch) differs only where the server's encoder output differs between
runs (4K checker 0.38/0.39 is encoder quality at 10 Mbit/s); the decoders are bit-identical (colorcheck).
Low-latency encoder runs (`e2e-*-ll`) are limited by the server/network (drops on both paths alike).

**Decision: GPU path is the default for every codec and size.** It passes the identical correctness
check (bit-exact everywhere), and it is faster in client cost everywhere: CPU ms/frame -6 % (AVC420 1080p)
to -55 % (AVC444 4K), end-to-end latency equal or lower (-1.8 / -2.4 / -4.8 ms for AVC444 1080p / 1440p /
2560x1600). Caveat measured in decbench (protocol-thread wall time, back-to-back decode, no other load):
the GPU path's wall time is within +-15 % of the CPU path, slightly higher for full-frame AVC420
(+0.2..+0.5 ms) and for the artificial 4K 64x64-tile-grid stress (p50 +1..+3 ms); it is lower for tiled
AVC420 at 1080p-2560x1600. Neither changes the max sustainable fps class (table below). The CPU path stays
as the automatic per-frame fallback and via `FREERDP_H264_METAL=0`.

### Client capacity (max sustainable fps) - decode + upload + draw, per frame, serial on the protocol thread

decbench wall p95 (VT decode + post-decode, `build/perf/colorcheck.log`, 4 reps x 60 frames) + renderer upload
p50 (IOSurface dirty-rect copy, previous agent's renderbench with the current MetalRenderer: 1080p 0.44,
1440p 0.76, 1600p ~0.85, 4K 1.78 ms) + draw CPU 0.1 ms. Full-frame updates (the worst realistic case);
"64px tiles" = 8100 tiles per 4K frame (stress).

| codec | size | CPU path fps (full / tiles) | GPU path fps (full / tiles) |
|---|---|---|---|
| AVC420 | 1366x768 | 433 / 353 | 348 / 337 |
| AVC444v2 | 1366x768 | 265 / 123 | 206 / 200 |
| AVC420 | 1920x1080 | 334 / 226 | 261 / 248 |
| AVC444v2 | 1920x1080 | 176 / 147 | 147 / 140 |
| AVC420 | 2560x1440 | 257 / 103 | 182 / 190 |
| AVC444v2 | 2560x1440 | 106 / 92 | 119 / 95 |
| AVC420 | 2560x1600 | 231 / 129 | 185 / 167 |
| AVC444v2 | 2560x1600 | 110 / 86 | 109 / 87 |
| AVC420 | 3840x2160 | 131 / 60 | 123 / 39 |
| AVC444v2 | 3840x2160 | 66 / 39 | 66 / 36 |

So: 120 fps is sustainable client-side for AVC420 up to 4K (full-frame) and AVC444 up to ~1440p; 60 fps for
AVC444 at 4K full-frame; 4K tiled AVC444 at full motion tops out near 36-39 fps (server-side encoders cannot
produce that anyway: the local one does 10 fps there). GPU time per draw: 0.15-0.44 ms (not on the critical
path). Note these are with nothing else on the machine.

### Presentation in the real session window (render harness, real MetalDesktopView / MetalRenderer)

`build/perf/harness` (SwiftPM package symlinking the app's Sources; `swift build -c release -Xswiftc
-enable-testing`; usage at the top of `Sources/RenderHarness/main.swift`). One session window for a batch of
configurations, 480x300 pt, alpha 0.2, bottom-right, never activated. Timing from
`CAMetalDrawable.presentedTime`; latency = upload published -> first on glass. Results `build/perf/render/b*.txt`.

| source | display | presented fps | intervals = 1 refresh | interval p50 / p95 / p99 ms | latency p50 / p95 ms | client CPU % |
|---|---|---|---|---|---|---|
| 120 fps (small region, AVC420, server gives 114) | 120 Hz built-in | **109.8** | 90.7 % | 8.3 / 16.7 / 16.7 | 29.5 / 38.8 | 19.0 |
| same | 60 Hz external | 60.0 | 100 % | 16.7 / 16.7 / 16.7 | 37.6 / 41.8 | 17.0 |
| 60 fps (bar, AVC444) | 60 Hz external | **60.0** | 99.7 % | 16.7 / 16.7 / 16.7 | 38.0 / 38.5 | 11.8 |
| same | 120 Hz built-in | 60.0 | (every 2nd) | 16.7 / 16.7 / 25.0 | 31.8 / 32.2 | 12.6 |
| 30 fps | 120 Hz | 30.0 | - | 33.3 / 50.0 / 54.2 | 25.0 / 33.2 | 8.2 |
| 30 fps | 60 Hz | 29.9 | - | 33.3 / 50.0 / 66.7 | 48.6 / 49.9 | 7.0 |
| 1 fps (idle) | 120 Hz | 1.0 | - | - | 28.2 | **1.3** (link pauses) |

The 120 Hz source cannot fully saturate 120: the server renders 114 fps; the client presented 96 % of them
with 90.7 % of intervals exactly one refresh. 30 fps jitter (p95 50 ms) is the server's frame cadence.

### Flash on connect / reconnect fixed (MetalRenderer, reported by the window-track agent)
Before: a freshly allocated (unpainted) gdi buffer was presented at once on first connect and after 0.35 s
on a resize/reconnect. Now a desktop that has received no upload is never presented: the first desktop
draws black until its first upload; a resized/reconnected desktop stays behind the previous frame until
>= 90 % is painted, or until 1.0 s after a *partial* paint; `hasPendingDesktop` only keeps the link ticking
for a desktop that has content. Verified with harness `flash=` mode (every drawn frame read back, mean luma;
draws without a source counted, sampled per 100 ms): flapping relay 1.5 s and 3 s (`build/storm-test/flap_relay.py`),
server kill + restart, dynamic resize 1200x720 -> 2000x1280: luma median 66-71, **0 outliers (> 25 levels),
0 black draws** in all four (`build/perf/render/flash*.txt`).

### Real Windows host (dause-pc, AVC444v2 over UDP, fixed 1920x1080)
`build/perf/winhost-render.sh` (LOCK, naru-remote opens a self-closing console, then the harness). The
console did not open in this run (the Run dialog keystrokes went out 0.6 s after connect, during the
session's activation resizes; a read-only screenshot afterwards showed the user's normal desktop and no
console/Run dialog, nothing typed anywhere visible). So only the idle desktop (4-7 fps) was measured:
GPU path presented 6.3 fps, latency p50 29.1 ms; CPU path 5.5 fps, 27.6 ms; interpolation `auto` on the
idle desktop: exactness 10 real + 10 generated frames, 0 mismatched pixels; mostly "idle gap" skips. **Not
re-tried** (input to the live desktop needs care): the motion run should wait >= 3 s after `ready` before
`key win+r` (or the orchestrator starts the motion with its own tool, quits, and the harness then attaches).

### Open
- Real-host motion measurements (84 fps source, 120 Hz) - needs one more careful session (above).
- 4K tiled AVC444 GPU wall time p50 +1-3 ms vs CPU (stress layout only).
- The local 120 fps source reaches 114 fps (server-bound); a true 120 fps local source was not available.
- On-screen time still needed for a full repeat of the presentation + interpolation batches: ~4 min
  (dim window); everything else (colorcheck, capacity, e2e bench) is headless.
