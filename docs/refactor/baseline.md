# Refactor baseline: before (v1.0.0) vs after (de3318c)

Measured 2026-12-19 on an Apple M1 Max (10 cores, built-in 120 Hz display), on localhost only. No real Windows host was used. The point of this page is to let any later structural change show that it did not hurt the product's core promise: smooth and clean on weak or unstable links.

- **before** = `3fa452b` (tag `v1.0.0`). **after** = `de3318c` (folders moved, no logic change). Each build was made in its own `git worktree` with `Frameworks`/`vendor` symlinked in. Neither the working tree nor the in-progress edits by other agents were measured.
- **Same instrument for both.** Each worktree got the current `Tools/naru-probe/main.swift`, which adds `--frame-log`, `--input-lat` and the `gaps:` line. Between v1.0.0 and de3318c the probe differs only in that instrumentation, and the facade/engine sources differ only in moved paths and comments (`git diff 3fa452b de3318c -M -- Sources`). Every cell below is therefore comparable. None is "not comparable".
- Each cell is the **median over n runs [min–max]**. Runs were interleaved before/after/before/after, so slow drift hits both builds alike. Other agents were building and testing on the same machine during the runs. That load shows up as rare outlier runs, recognisable by a high `dec ms`.

## How to regenerate

| What | Command | Time |
|---|---|---|
| Network rows 1–7 | `python3 scripts/bench/baseline/run.py OUT before=PROBE_A after=PROBE_B [--reps 3] [--rows a,b]` then `python3 scripts/bench/baseline/report.py OUT [OUT2 …]` | 44 min for all 27 rows × 3 reps × 2 builds |
| Quick check, one build | `scripts/bench/quick-baseline.sh [label]` (9 rows, 1 run each, ports 35110/35111) | ≈ 2.5 min |
| Input → socket write (9a) | `scripts/bench/baseline/inlat.sh OUT before=PROBE_A after=PROBE_B` | 3.2 min |
| Multi-monitor engine memory (8) | `scripts/bench/baseline/multimon.sh OUT before=… after=…` | 2.5 min |
| Window render / present stages (8, 9b) | `scripts/bench/baseline/render_stages.sh OUT [HARNESS]` then `python3 scripts/bench/baseline/render_stages.py OUT` (needs an unlocked screen; 480×300 pt window, alpha 0.2) | 5.5 min for 3 reps |
| Before/after render summary | `scripts/bench/baseline/render.sh OUT before=HARNESS_A after=HARNESS_B` (p50 per stage only) | ≈ 8 min (est.) |

Making the before build: `git worktree add $W 3fa452b && ln -s $PWD/Frameworks $PWD/vendor $W/`, then copy `Tools/naru-probe/main.swift` to `$W/Sources/naru-probe/main.swift` and run `swift build --product naru-probe` in `$W` (≈ 10 s; the RenderHarness release build takes ≈ 40 s). Remove the worktree afterwards.

How the runs are set up. Server: `scripts/test-gfx-server.sh` 1080p60 AVC420, UDP offered, port 35100. Link: `scripts/bench/net/relay2.py` on 35101, which applies control changes within 50 ms. Probe: `/sec:tls /gfx:AVC444:on,AVC420:on /network:auto /multitransport:tcp-only|udp` with `--seconds` 12, 18, 25 or 40. Raw logs of this run are in `build/bench-baseline/` (ignored).

Column definitions:
- **fps** and the gap columns cover the window from the first frame + 3 s to the end. Gap columns are frame arrival gaps (ms). ">100ms" counts the gaps over 100 ms.
- **dec**: the mean of the engine's per-second decode time.
- **CPU**: (user + sys) / wall time of the whole probe process.
- **RSS / footprint**: peak values from `/usr/bin/time -l`.
- **freeze**: the longest gap ending after the fault.
- **heal→frame**: time to the first frame after the heal.
- **heal→normal**: time until the next 1 s holds 85–115 % of the pre-fault fps with no gap above max(50 ms, 2 × pre-fault p95).
- **fault→reconnecting**: time from the fault to the client's `reconnecting` state.

## 1–5, 7. Steady rows (TCP base: one-way 15 ms = RTT 30 ms unless stated)

| row | build | n | fps | gap p50/p95/max ms | >100ms | dec ms | CPU % | RSS / fp MB |
|---|---|---|---|---|---|---|---|---|
| normal (direct) | before | 3 | 58.9 [58.6–60.0] | 16.6 / 20.6 / 99 [26–99] | 0 | 2.23 | 9.3 | 97 / 65 |
| | after | 3 | 60.0 [59.7–60.0] | 16.6 / 18.8 / 26 [23–73] | 0 | 2.07 | 9.5 | 98 / 65 |
| RTT 50 | before | 3 | 60.0 | 16.8 / 21.3 / 30 | 0 | 2.17 | 9.1 | 98 / 65 |
| | after | 3 | 60.0 | 16.7 / 20.2 / 31 | 0 | 2.05 | 8.7 | 97 / 65 |
| RTT 100 | before | 6 | 60.0 [58.2–60.0] | 16.7 / 20.1 / 33 [19–82] | 0 | 2.19 | 8.1 | 97 / 64 |
| | after | 6 | 59.9 [45.8–60.0] | 16.7 / 18.6 / 33 [19–300] | 0 [0–5] | 2.11 | 8.1 | 96 / 64 |
| RTT 150 | before | 3 | 47.3 [47.3–48.0] | 17.3 / 45.1 / 64 | 0 | 2.24 | 6.7 | 98 / 65 |
| | after | 3 | 48.8 [47.7–48.9] | 18.7 / 32.9 [32.6–48.1] / 41 | 0 | 2.02 | 6.6 | 98 / 65 |
| jitter 0–20 ms | before | 3 | 60.0 | 16.5 / 31.1 / 58 | 0 | 2.04 | 8.2 | 97 / 65 |
| | after | 3 | 59.9 | 16.5 / 31.1 / 41 | 0 | 1.91 | 7.6 | 97 / 64 |
| jitter 0–40 ms | before | 3 | 60.1 | 15.6 / 39.9 / 54 | 0 | 1.85 | 7.2 | 97 / 64 |
| | after | 3 | 60.0 | 14.6 / 41.6 / 55 | 0 | 1.77 | 6.9 | 96 / 64 |
| jitter 0–80 ms | before | 3 | 50.5 [50.2–51.0] | 10.9 / 65.0 / 100 | 0 [0–2] | 1.78 | 5.3 | 96 / 64 |
| | after | 3 | 51.5 [51.2–51.6] | 11.4 / 60.4 / 97 | 0 [0–3] | 1.77 | 5.4 | 96 / 64 |
| TCP loss 1 % | before | 6 | 60.0 | 16.6 / 18.0 / 54 [52–217] | 0 [0–1] | 2.03 | 9.1 | 97 / 64 |
| | after | 6 | 59.6 | 16.6 / 18.3 / 136 [53–219] | 0 [0–2] | 2.08 | 9.8 | 97 / 65 |
| TCP loss 2 % | before | 6 | 59.6 | 16.6 / 18.5 / 136 [54–220] | 0 [0–2] | 1.94 | 8.2 | 96 / 63 |
| | after | 6 | 59.3 | 16.6 / 18.5 / 218 [52–219] | 1 [0–1] | 2.11 | 9.9 | 96 / 63 |
| TCP loss 5 % | before | 3 | 56.8 [56.4–57.8] | 16.5 / 50.4 / 220 | 4 [3–5] | 2.22 | 9.1 | 97 / 65 |
| | after | 3 | 58.6 [57.4–60.0] | 16.5 / 31.4 / 202 | 2 [0–3] | 2.02 | 8.5 | 98 / 66 |
| UDP, no loss | before | 3 | 60.0 | 16.7 / 18.4 / 25 | 0 | 2.29 | 10.8 | 97 / 65 |
| | after | 3 | 60.0 | 16.6 / 18.5 / 22 | 0 | 2.32 | 10.0 | 99 / 66 |
| UDP loss 1 % | before | 3 | 52.5 [52.1–54.2] | 16.6 / 18.6 / 232 | 6 [6–7] | 2.04 | 7.9 | 99 / 66 |
| | after | 3 | 54.3 [53.9–56.8] | 16.6 / 18.8 / 228 | 5 [3–6] | 2.12 | 8.6 | 97 / 64 |
| UDP loss 2 % | before | 3 | 49.3 [48.1–52.3] | 16.5 / 20.7 / 288 | 9 [7–12] | 2.02 | 7.0 | 98 / 65 |
| | after | 3 | 51.6 [47.7–53.7] | 16.5 / 27.3 / 286 | 10 [9–14] | 1.98 | 6.8 | 99 / 66 |
| UDP loss 5 % | before | 3 | 35.2 [34.3–37.3] | 16.4 / 131.8 / 831 | 18 [15–19] | 2.14 | 5.8 | 99 / 66 |
| | after | 3 | 39.3 [30.6–40.3] | 16.3 / 100.6 / 836 | 18 [17–19] | 1.94 | 5.7 | 99 / 66 |
| cap 8 Mbit/s | before | 6 | 60.0 | 16.7 / 18.2 / 25 [20–111] | 0 [0–1] | 2.09 | 9.4 | 97 / 64 |
| | after | 6 | 59.9 [30.7–60.0] | 16.6 / 18.7 / 28 [20–192] | 0 [0–21] | 2.13 [2.07–8.89] | 9.5 | 97 / 65 |
| cap 2 Mbit/s | before | 3 | 59.7 [53.4–59.9] | 16.7 / 18.7 / 32 | 0 | 2.27 | 8.6 | 96 / 64 |
| | after | 3 | 59.1 [53.8–59.8] | 16.7 / 19.3 / 50 | 0 [0–1] | 1.99 | 8.2 | 97 / 64 |

Every connection was kept, with 0 reconnects, in every steady row. The UDP rows ran on the RDP-UDP2 tunnel (UDP + TCP). The test pattern needs only ≈ 0.6 Mbit/s, so the caps do not bind. A real desktop needs a stream that does, for example `--motion full`.

## 4, 6. Stall and outage (fault at 5 s; TCP stalled both ways, sockets kept open)

| row | build | n | freeze ms | heal→frame ms | heal→normal ms | fault→reconnecting ms | kept |
|---|---|---|---|---|---|---|---|
| stall 150 ms | before / after | 3 / 3 | 157 / 157 | 26 / 34 | 26 / 34 | – / – | yes |
| stall 500 ms | before / after | 3 / 3 | 523 / 519 | 37 / 37 | 37 / 37 | – / – | yes |
| outage 3 s, liveness off | before / after | 3 / 3 | 3007 / 3021 | 36 / 41 | 36 / 41 [22–800] | – / – | yes |
| outage 10 s, liveness off | before / after | 3 / 3 | 10012 / 10018 | 21 / 36 | 30 [21–3288] / 42 [36–1985] | – / – | yes |
| outage 3 s, liveness on | before / after | 3 / 3 | 3027 / 3054 | 37 / 42 | 37 / 42 | – / – | yes |
| outage 10 s, liveness on | before / after | 3 / 3 | 10013 / 10018 | 24 / 40 | 24 / 40 | – / – | yes |
| outage 25 s, liveness on | before / after | 3 / 3 | 25020 / 25028 | 42 / 36 | 42 / 36 | – / – | yes |
| **heartbeat server** outage 3 s, lv off | before / after | 3 / 3 | 3015 / 3029 | 13 / 26 | 33 / 43 | – / – | yes |
| heartbeat server outage 10 s, lv off | before / after | 3 / 3 | 10003 / 10055 | 33 / 54 | 45 / 59 | – / – | yes |
| heartbeat server outage 3 s, lv on | before / after | 3 / 3 | 3053 / 3069 | 46 / 48 | 60 / 64 | – / – | yes |
| heartbeat server outage 10 s, lv on | before / after | 3 / 3 | 10434 / 10472 | 462 / 488 | 462 / 488 | **8161 / 8157** [8151–8169] | yes (1 reconnect) |

- On the pattern server, liveness never declares the link dead, even after 25 s. This is by design (`docs/handoff/liveness.md` §3.3): that server neither sends heartbeats nor has answered a probe, and quiet is never taken for dead. The "heartbeat server" rows therefore use the liveness test server (1280×720, 30 fps, heartbeat 1 s like Windows) through a second relay on 35103. Those rows are the real detection baseline: `reconnecting` 8.16 s after the fault, and the first frame on the new connection ≈ 0.47 s after the heal.
- With liveness off, no outage up to 25 s causes a reconnect: the stalled TCP simply resumes. With a frame rate of 30 fps (heartbeat server) or 60 fps, heal→frame can only be resolved to about one frame interval (33 / 17 ms).

## 8. 4K and multi-monitor memory

Engine side, headless (`multimon.sh`: multi-monitor test bench, progressive, 30 fps small motion, one fresh server per run). n = 3 per cell; spread ≤ 5 MB.

| layout | build | desktop | fps | RSS / footprint MB |
|---|---|---|---|---|
| 1 monitor (the bench keeps 1920×1080) | before / after | 1920×1080 | 30.1 / 30.1 | 160 / 143 both |
| 2 × 4K side by side | before | 7680×2160 | 5.6 | 605 / 588 |
| | after | 7680×2160 | 5.6 | 609 / 592 |

For comparison, 4K60 AVC420 with one monitor, from the input-latency runs (n = 1 sampled): 3840×2160 at 37 fps. The 5.6 fps for 2 × 4K is a limit of the server encoder, not of the client.

**Window side** (measured 2026-12-19 on the working tree of `36abf9e` + the trace fields of 9b, `render_stages.sh`, one RenderHarness process per run, the session window 480×300 pt on the built-in 120 Hz display). Footprint is `phys_footprint` of the whole process (engine + window) at the end of each measured mode. "Metal allocated" is `MTLDevice.currentAllocatedSize`. n = 3; the median is shown, with [min–max] where they differ.

| remote | content | interp | footprint MB | Metal allocated MB | CPU % | GPU per draw (commit→GPU end p50) ms |
|---|---|---|---|---|---|---|
| 1920×1080 | 60 fps bar | off | 98 | 35 | 11.4 [11.1–15.3] | 0.25 |
| | | auto | 138 [131–139] | 67 [59–67] | 13.3 [13.2–14.5] | 0.31 |
| | 7 fps small | off | 95 [94–96] | 32 [32–35] | 5.1 | 0.47 |
| 3840×2160 | 60 fps bar (server delivers ≈ 36–39 fps) | off | 204 [203–206] | 112 [112–115] | 9.3 | 0.31 |
| | | auto | 352 [345–413] | 244 [242–314] | 13.5 | 0.36 |
| | 7 fps small | off | 203 | 112 | 4.3 | 0.31 |

- With interpolation on (auto), the interpolator was attached and had allocated its buffers: +40 MB footprint / +32 MB Metal at 1080p, and +148 MB / +132 MB at 4K. It generated **0 frames** on this pattern, however. The bar jumps, so every pair was skipped ("jump", "in-place change"). The memory of an interpolator that is actually generating (VideoToolbox processing sessions running) is therefore **not** in this table. The test server has no motion the interpolator accepts. The synthetic sources of `Tools/harness/interp` do have such motion.
- Multi-monitor window-side memory is still not measured. `Tools/harness/multimon-onscreen` needs a second display and full-screen steps. This Mac had only the built-in display connected.

## 9. End-to-end latency, stage by stage

**(a) Input → socket write.** Method: `inlat.sh`, a key down+up every 50–100 ms, with `wlog.dylib` recording the socket writes on the same CLOCK_UPTIME_RAW clock. The input PDU is 27 bytes. Values are ms, median of 3 runs, each run ≈ 100 sends.

| condition | build | p50 | p95 | p99 | max |
|---|---|---|---|---|---|
| idle (1 fps) | before | 0.85 | 3.34 | 8.78 | 8.78 [4.91–11.33] |
| | after | 0.86 | 5.41 | 10.30 | 10.30 [8.18–20.09] |
| 1080p60 | before | 0.15 | 0.26 | 0.27 | 0.28 |
| | after | 0.16 | 0.27 | 0.33 | 0.38 [0.36–2.96] |
| 4K60 (≈ 37 fps) | before | 0.18 | 0.27 | 0.32 | 0.32 |
| | after | 0.18 | 0.26 | 0.31 | 0.33 |

The idle case is the slowest: the protocol thread sleeps in its wait and wakes for the input. That makes idle p99 the stage to target if input latency ever matters. The idle tail is noisy, with p99 between 4.9 and 20 ms across runs.

**(b) Frame arrival → glass, stage by stage** (measured 2026-12-19, `render_stages.sh`, n = 3 runs per row, all stages pooled over the runs). The setup:
- the real session window (RenderHarness), 480×300 pt, alpha 0.2, on the **built-in display at 120 Hz**;
- the recorded vsync interval was 8.33 ms at p5, p50 and p95, i.e. a steady 120 Hz, no ProMotion rate changes;
- default settings: late-latch JIT on, interpolation off, AVC420;
- real frames only, first presentation of each.

Every stamp is `CACurrentMediaTime()`:
- `PresentTrace.uploadStart` and `copyStart` are new (they exist only while `MetalRenderer.traceUploadStages` is on);
- `arrival` is the publish at the end of `upload()`;
- the vsync timeline comes from a second `CADisplayLink` on the session view (harness only);
- "glass" is `presentedTime`.

The engine's frame callback calls `upload()` synchronously (`RDPSession.onFrame`), so callback → upload entry is not a separate stage. Decode sits before it: the engine's `dec ms`, ≈ 2 ms at 1080p.

Stages (p50 / p95 / p99 ms, share of the mean total):

| stage | 1080p 60 fps bar (flowing, phase locked) | 1080p 59 fps bar (flowing, phase drifts) | 4K "60" fps bar (≈ 36 fps arrive) | 1080p 7 fps small (sparse) | 4K 7 fps small (sparse) |
|---|---|---|---|---|---|
| A upload entry → copy start (locks, in-flight wait) | 0.00 / 0.01 / 0.01 · 0 % | 0.00 / 0.01 / 0.01 · 0 % | 0.00 / 0.01 / 0.01 · 0 % | 0.01 / 0.01 / 0.02 · 0 % | 0.01 / 0.01 / 0.01 · 0 % |
| B copy → publish | 0.05 / 0.13 / 0.22 · 0 % | 0.06 / 0.15 / 0.22 · 0 % | 0.10 / 0.17 / 0.25 · 1 % | 0.04 / 0.05 / 0.10 · 0 % | 0.02 / 0.05 / 0.06 · 0 % |
| C publish → `draw()` (main hop; JIT timer wait) | 0.04 / 5.22 / 6.09 · 5 % | 0.04 / 6.70 / 9.21 · 6 % | 0.05 / 6.21 / 8.75 · 5 % | 0.06 / 0.09 / 0.14 · 0 % | 0.05 / 0.09 / 0.11 · 1 % |
| D `draw()` → commit (nextDrawable, encode) | 0.08 / 0.13 / 0.16 · 0 % | 0.08 / 0.16 / 0.19 · 0 % | 0.11 / 0.13 / 0.15 · 0 % | 0.16 / 0.22 / 0.30 · 1 % | 0.12 / 0.23 / 0.24 · 1 % |
| E commit → GPU end | 0.26 / 0.78 / 1.48 · 2 % | 0.26 / 0.56 / 0.80 · 2 % | 0.31 / 0.54 / 0.57 · 2 % | 0.49 / 0.58 / 0.64 · 2 % | 0.36 / 0.71 / 0.90 · 2 % |
| F GPU end → next vsync (wait for the latch) | 3.73 / 7.66 / 7.90 · 17 % | 4.97 / 7.90 / 7.97 · 21 % | 3.28 / 7.72 / 7.92 · 16 % | 4.05 / 7.54 / 7.76 · 19 % | 3.44 / 7.51 / 7.65 · 16 % |
| **G next vsync → glass** | **16.68 / 16.70 / 16.70 · 76 %** | **16.68 / 16.70 / 25.02 · 71 %** | **16.69 / 16.70 / 25.02 · 76 %** | **16.68 / 16.70 / 25.03 · 78 %** | **16.68 / 25.02 / 25.03 · 80 %** |
| total (upload entry → glass) | 21.16 / 29.77 / 30.57 | 21.44 / 29.79 / 32.29 | 21.53 / 26.09 / 31.97 | 21.13 / 25.02 / 32.53 | 21.26 / 26.22 / 32.15 |
| frames / draws on arrival : JIT | 1055 / 743 : 312 | 1385 / 1036 : 349 | 638 / 478 : 160 | 211 / 211 : 0 | 210 / 210 : 0 |

What the split shows:
- **G is the largest stage everywhere: 71–80 % of the total, p50 = 16.68 ms = exactly 2 refreshes at 120 Hz.** G in refreshes, flowing 1080p60: 2 T in 1022 frames, 1 T in 26, 3 T in 7. Sparse 1080p: 2 T in 185, 3 T in 7.
- Checked against the vsync timeline by the commit's phase after the previous vsync V:
  - a commit 1.0–7.5 ms after V is always on glass at V + 3 T, i.e. the next vsync + 2 T;
  - a commit 0–0.5 ms after V still makes V's latch about half the time (V + 2 T, the "1 T" cases);
  - a commit in the last ≈ 0.8 ms before the next vsync partly misses it (+1 T, the 3 T / p99 = 25 ms cases).
- So at 120 Hz the window path is: latch at (about) the next vsync, then a fixed **2 refreshes** to scanout start. It is not 1 refresh as at 60 Hz (present-latency.md §3). Both are ≈ 16.7 ms.
- One sparse run with an opaque window (alpha 1, 320×200 pt) gave the same result: G = 2 T in 67 of 70 frames, total p50 21.49 ms. The alpha 0.2 of the test window is therefore not the cause.
- F is the variable part: the phase of the commit against the vsync, mean ≈ T/2 (3.5–4.6 ms), never more than 1 T.
- The JIT timer adds C at p95/p99 when a latch window is already taken:
  - publish → timer due p50 3.5 ms (4K: 3.6, 59 fps: 4.5);
  - the timer fires late by p50 0.03–0.17 ms and p99 0.23–0.78 ms.
- Upload (A + B) and the GPU (E) together are under 3 % of the total.
- "Waiting for the next latch" = C (JIT) + F ≈ 21–27 % of the mean. The fixed composite G ≈ 71–80 %.
- The next change that could move the total therefore has to remove a refresh from G. Candidates: a full-screen / direct-to-display path, or a different layer presentation mode. Tuning upload, encode or GPU work cannot gain more than ≈ 0.6 ms.
- The harness's own end-to-end figure, `latency_p50` (publish → glass), was 21.0–21.4 ms in these runs.

Raw logs: `build/bench-baseline/render-stages/` (ignored), one `*.jsonl` per run with every presented draw's stamps and the vsync timeline. The opaque check is in `render-stages-opaque/`.

## Before vs after: verdict

Nothing differs beyond noise, as expected for a move-only commit. Where medians differ, the ranges overlap, or a single outlier run explains the difference:
- normal: before has one 99 ms gap;
- RTT 100 and cap 8 Mbit/s: after each has one bad run, with `dec` at 5.0 and 8.9 ms, i.e. machine load;
- RTT 150, UDP loss and TCP loss 5 %: after is slightly better, within the spread;
- heal→frame on the heartbeat server: +13 to +21 ms after, below one 30 fps frame interval.

How noisy each row is:
- **Very noisy**: TCP loss 1–2 % gap max. The relay's loss model turns 1 loss in 10 into a 200 ms block, so each run has a coin-flip chance of one 217 ms gap.
- **Noisy**: UDP loss 2–5 %, jitter 80 ms, heal→normal after long outages (a 0.8–3.3 s tail in 1 run of 3), the idle input-latency tail, and any run in which other agents were building (high `dec ms`).
- **Stable** (spread under 2 %): fps and gap p50 on the clean rows, memory, freeze length, and fault→reconnecting.

Recommendation for later comparisons: use n ≥ 5 for loss rows. Treat a change as real only when the medians move beyond the other build's full range.
