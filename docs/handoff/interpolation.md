# Frame interpolation — handoff (phase 1 complete; phase 2 integration DONE, see §6; phase 3 real-host fixes §7)

Purpose: when the server sends 15–30 fps, generate in-between frames on the client so motion looks smoother,
by the amount chosen in `PerformanceSettings.frameInterpolation` (off / auto / x2 / x3 / x4).

Phase 1 delivered (no existing file under `Sources/` was touched):
- Component: `Sources/NaruSession/Interpolation/` (5 new files, unused so far). It builds inside the NaruSession
  target with 0 errors / 0 warnings
  (`swift build --target NaruSession --scratch-path .build-interp`, together with the other agents' renderer
  rework and MultiMonitor files as they were at 07:00).
- Harness + probes: `build/interp-tests/harness` (SwiftPM package: `Sources/interp-harness/Interpolation` is the
  same code, `Harness/` the tests) and `build/interp-tests/probe` (single-file API probes). Scratch originals:
  `/private/tmp/claude-501/s/040464070820/scratchpad/interp`.
- Screenshots: `build/interp-tests/shots/` (prev / generated / current crops).

Machine for all numbers: M1 Max, macOS 27, Xcode 27.2 SDK. Displays: two 60 Hz 4K externals plus the
built-in 120 Hz XDR panel (2056×1329 pt @2x).

## 1. Verified VideoToolbox facts (headers, swiftinterface and probes, not documentation)

`VTLowLatencyFrameInterpolationConfiguration` / `…Parameters` (header `VTFrameProcessor_LowLatencyFrameInterpolation.h`):
- Availability macOS 26.0+. `VTFrameProcessor` itself is 15.4+. `maximumDimension(forSpatialScaleFactor:)` and
  `maximumPixelCount(forSpatialScaleFactor:)` are macOS 27+ only.
- Swift signatures (from the swiftinterface):
  - `VTLowLatencyFrameInterpolationConfiguration(frameWidth: Int, frameHeight: Int, numberOfInterpolatedFrames: Int)`
    (failable init), plus a `spatialScaleFactor:` init for 2× upscale with a single 0.5 phase.
  - `.supportedPixelFormats: [OSType]`, `.sourcePixelBufferAttributes`, `.destinationPixelBufferAttributes`,
    `class var isSupported`.
  - `VTLowLatencyFrameInterpolationParameters(sourceFrame:previousFrame:interpolationPhase: [Float], destinationFrames:)`
    (failable). `sourceFrame` is the current frame and `previousFrame` the older one.
  - `VTFrameProcessor().startSession(configuration:) throws`, then `process(parameters:completionHandler:)`
    (async callback) or the AsyncSequence `process(parameters:)` (26+). `processWithCommandBuffer:` also exists.
    `endSession()`.
- `isSupported` returns true on M1 Max. No entitlement is needed. It works from an ad-hoc / linker-signed CLI
  process with no entitlements at all (all probes and the harness run like that). It also works with no window
  and from a background (non-frontmost) process: the headless harness is exactly that.
- **Pixel format: only `'420v'`** (8-bit 4:2:0 NV12, video range), for every frame count and also with spatial
  scaling. No BGRA, no 10-bit, no full range, no float. This matches the HDR agent's probe
  (`build/hdr-tests/interp_probe.log`). `VTFrameRateConversion` (15.4+) takes only `'RGhA'`.
  Source/destination attributes are IOSurface-backed, exact size, and have no extended pixels.
- **Sizes (measured).** The API reports max dimension 1920 and max pixel count 2 073 600. In practice:
  - Width and height must be multiples of 16. Otherwise `process` fails with -19740 (underlying -50).
  - Sessions larger than **921 600 px** (1280×720 area) fail. `startSession` does **not** throw; the first
    `process` then fails with -19730 "Processor is not initialized". Failing sizes include 1280×736, 1280×800,
    1600×900, 1920×1088 and 2560×1440.
  - The one exception is exactly 1920×1080 (and 1080×1920). It works but takes ~87 ms per pair (vs 5.6 ms at
    1280×720), so it is a different slow path. It is never used.
  - The minimum tested size is 16×16, which works.
  - Consequence: processing is always ≤ 921 600 px. The component validates every new session with one blank
    pass before using it.
- **Phases.** `numberOfInterpolatedFrames = n` gives 2^n − 1 grid points (n=1: 0.5; n=2: ¼, ½, ¾; n=3: ⅛ grid).
  Off-grid phases are accepted, but cost follows a dyadic bisection. Back-to-back at 1280×720:
  [0.5] 5.6 ms, [0.25] 11 ms, [⅓] 16.5 ms, [¼,½,¾] 17 ms, [¼,¾] 16.7 ms, [⅓,⅔] 27.7 ms, [0.375,0.625] 27.6 ms.
  So 3× is possible, but true ⅓/⅔ phases cost 5 passes. The component snaps phases to the vsync grid on a
  ¼ grid (⅛ when ¼ is too far off).
- **Speed depends on duty cycle.** Back-to-back, 1280×720 takes 5.6 ms. Paced at 30 Hz or 60 Hz the same call takes
  **14.7 ms**; 896×496 goes from 2.4 ms to 8.8 ms. The ANE seems to drop its clock between calls. This is
  measured, not explained (`probe2.swift`, env PACE_MS). Real-time use is always paced, so plan with the paced
  numbers.
- **Where it runs:** on the Neural Engine. Evidence (indirect): the ANE compiler logs "Resolved compile flags …
  SpatialSplitGenericDAG" at session start; there is a per-size compile of ~1 s on first use per boot, and
  25–90 ms when the compiled model is cached. CPU stays at 4–20 % of one core for the whole process, harness
  included. GPU time of our own kernels is the difference between the "proc" and "model" columns. Not verified
  with powermetrics (needs sudo).
- **Session start:** ~1.0–1.3 s for a new size on first use (blocking), 25–90 ms afterwards. Header:
  "ML model loading may take longer than a frame time". The start always runs on a background queue.
- **Two VT memory behaviours, both measured** (`probe/leak_per_call.swift`, `probe/leak_cycle.swift`):
  1. Inside one session, every *distinct* IOSurface passed in stays referenced until `endSession`: 1.8 MB per
     call with fresh 1280×720 buffers, freed at endSession. This is harmless with a bounded buffer pool.
  2. start → process → endSession cycles with fresh buffers leak ≈ 1.1 MB per cycle after endSession.
  Design answer: one process-wide backend. Sessions are cached per size (LRU, max 4) and never created per RDP
  session or resize, and all VT buffers come from per-size pools.
  Result: 400 and 800 interpolator create/destroy cycles both settle at +33 MB total, i.e. no growth.
  Before this change the leak was +562 MB per 400 cycles.
- No scene-cut / discontinuity flag exists in the low-latency parameters. Scene cuts are detected by us.

Other candidates, measured and rejected as fallbacks:

| Candidate | Result on M1 Max | Verdict |
|---|---|---|
| Vision `VNGenerateOpticalFlowRequest` (+ our own warp) | 36 ms at 640×360, 49–55 ms at 720p / 1080p (flow only, before any warp) | too slow for a 30 fps pair budget; not worth it |
| `VTFrameRateConversion` (macOS 15.4+) | **13 s** session start, 41–49 ms/pair at 720p/1080p, 110 ms at 4K, `'RGhA'` only | not real time |
| rife-metal (cinemore) | not built (instructions: read only). **License is Apache-2.0** (not MIT). Weights: Practical-RIFE v4.25 (MIT), ~11 MB inline; v0.1.8, 3 stars, macOS 13+, CGImage / BGRA CVPixelBuffer API | only candidate for macOS 14–25. Needs its own benchmark (GPU) before adoption. Adds 22 MB repo, weights and attribution. Not recommended for v1 |
| FG-Metal (nimbold) | C++23, Apache-2.0, 1 star, FidelityFX OF + MetalFX or RIFE | not evaluated further: a C++23 SDK for one optional feature is too heavy |
| MetalFX frame interpolation + VT motion | macOS 26, 2× only, same OS floor as VT low-latency | no gain over the chosen backend |
| LSFG, DLSS-derived models | proprietary | excluded |

**Backend decision.** VT low-latency is the only backend. On macOS < 26 (or when `isSupported` is false),
`FrameInterpolator.isAvailable` is false. The profile setting should then show as unavailable ("requires macOS 26").
Recommendation: ship no fallback in v1. If users on 14–25 matter later, benchmark rife-metal `.fast` on the GPU
at ≤ 720p crops through the same `InterpolationBackend` protocol (which needs a BGRA path). Weigh the Apache-2.0
NOTICE requirement plus the ~11 MB weights.

## 2. Design (as implemented)

Files (all `internal`, names prefixed `Interp…` / `Interpolation…` to avoid clashes with session types):
- `InterpolationTypes.swift`: `InterpolationMode` (`init(multiplier:)` maps NaruModel's `multiplier`: nil→auto,
  1→off, n→fixed), `InterpRect`, `InterpSkipReason`, `InterpolationStats` (HUD), `InterpolationTuning`.
- `InterpolationScheduler.swift`: pure timing logic with no Metal; it is the testable core.
- `FrameInterpolator.swift`: owner. It handles feeding, history, the pair job, composite, pull, stats and teardown.
- `InterpolationKernels.swift`: Metal kernels compiled at runtime once per GPU: BGRA→420v (+ luma histogram),
  static-tile mask, composite.
- `VTInterpolationBackend.swift`: `InterpolationBackend` protocol + the shared VT backend.

API (serves both renderer shapes):
```swift
let interp = FrameInterpolator(device: device)              // isAvailable tells if a backend exists
interp.setMode(InterpolationMode(multiplier: profile.performance.frameInterpolation.multiplier))
interp.setView(viewID, refreshRate: Double(screen.maximumFramesPerSecond))   // per view; removeView(id)
interp.configure(width:height:pixelFormat:)                  // on every desktop (re)allocation
interp.onNewContent = { signal.contentChanged() }            // wake display links
// feeding (protocol / decoder thread), one call per real frame:
interp.ingest(base:stride:dirty:time:)          // CPU BGRA framebuffer (today's path)
interp.ingest(pixelBuffer:dirty:time:)          // IOSurface CVPixelBuffer (reworked renderer)
interp.ingest(texture:dirty:time:)              // any MTLTexture of the same size/format
// pulling (display link), per view:
if let f = interp.frame(view: id, at: link.targetTimestamp, refreshInterval: link.targetTimestamp - link.timestamp) {
    draw(f.texture); f.hold(until: commandBuffer)   // f.isNew, f.keepTicking, f.isGenerated
}
interp.snapshot()   // InterpolationStats for the HUD
interp.shutdown()   // never blocks; an in-flight pair finishes and is discarded
```

**History (the 2-deep copy, kept cheap).** The interpolator keeps its own ring of ≥ 4 full-size textures, growing
to 6 under pressure, in the desktop's pixel format. A new frame goes into the oldest slot that no GPU user and no
scheduled real frame holds. Only the union of the dirty rects since that slot was last current is copied (usually
the last 3–4 frames' rects), never a full frame after the first. Several rects merge into their bounding box when
that is < 2× their area. The copy is a CPU `replace(region:)` from the framebuffer, or a GPU blit from a texture or
IOSurface. Slots are refcounted for GPU users (jobs, draws), so nothing in use is overwritten. The renderer's own
double buffer cannot serve as history: it rewrites the older buffer on the next upload, while a real frame is shown
up to one interval late.

**Pair job (private serial queue, one in flight; a pair arriving while one runs is skipped as "busy").**
1. Region R = bounding box of this frame's dirty rects.
2. Processing size P per adaptive level: frame aspect, multiples of 16, ≤ 921 600 px at level 0 and halved per level
   (1920×1080 → 1280×720 / 896×496 / 640×352; 2560×1600 → 1200×752 / 848×528 / 592×368; 3840×2160 → 1280×720 / …).
   Window S = P / s, with scale s = clamp(min(P/R), s_fullframe, 1). If R fits, this is a **native-resolution
   crop** around the change (s = 1). Otherwise R is downscaled into P (never upscaled). One VT session per level
   size covers every crop, so no session is created per crop.
3. GPU: prev and cur → 420v at S→P. This uses BT.709 video range, a 2×2 tap box filter when s < 0.75 and the
   chroma averaged per 2×2. In the same pass it builds 32-bin luma histograms.
4. Scene cut: if R ≥ 40 % of the frame and the histogram L1 distance ≥ 0.6, the pair is skipped.
5. VT call with the planned phases (1–3 destinations).
6. GPU composite per phase into a full-size output texture: blit real prev, then over R only:
   - real pixel if the 3×3 neighbourhood of 16×16 tiles is entirely static (prev == cur bit-exact);
   - else real pixel if prev == cur at that pixel *and* |generated − real| < 0.25;
   - else the generated pixel (420v → RGB, bilinear from P).
7. Mark the generated items ready; then adapt the level. Step down after 2 consecutive pairs > 45 % of the source
   interval. Step up after 30 pairs < 15 %. The first 5 pairs after any change are not judged.

**Why not the plain per-pixel "prev == cur → real" guard that was asked for.** Measured: it erases moving content.
Text inside a moving window passes over pixels that are white in both real frames, and the plain guard punches
those strokes out (screenshot `movingWindow-…-gen` before the fix showed half-erased text). The implemented rule
keeps every pixel away from motion bit-exact; in the harness this was 0 differing pixels over every run. Next to
motion it lets the model's pixel through only where it disagrees with the static value. That happens for 17–27 % of
the prev==cur pixels next to motion; they are exactly the strokes in motion.

**Schedule (InterpolationScheduler).**
- Source cadence: median of the last 9 inter-frame intervals Î (only gaps ≤ 200 ms).
- Mode → count: let `ticks = Î / refresh_fastest_view`. If < 1.5, do nothing (source already at display rate;
  e.g. 60 fps on 60 Hz). Otherwise auto = min(4, round(ticks)), xN = min(N, round(ticks)).
- A pair is not interpolated (shown at once, D = 0) when any of these holds:
  - the gap is > 200 ms or > 2.5 Î (start of a motion run: first feedback after idle is immediate);
  - the change is < 4 096 px (64²) total or thinner than 24 px (caret blink, typed character, clock; the pointer is
    not in the framebuffer anyway);
  - "jump": the rects form ≥ 2 separate clusters, each ≤ 65 536 px. A small object redrawn away from its old place
    (measured: VT cross-fades two ghosts when motion exceeds object size);
  - scene cut, busy, backend warming / failed, or an unsupported pixel format.
- Delay while interpolating: a real frame is shown at `E = t + D` with
  `D = (1 − φmin)·Î + c + L`, where c = arrival→ready time (EMA·1.2 / decaying peak + 1.5 ms) and L = display-link
  lead (one refresh of the slowest view: the link asks one refresh before `targetTimestamp`). E is snapped to the
  nearest vsync of the fastest view. Generated frames sit on the vsync ticks between E − gap and E, with phases from
  the actual tick times: irregular cadence and 24 → 60 are handled per pair. Phases the job could not finish in time
  are dropped before scheduling.
- Real frames are never hidden (2026-12-20): every real frame gets its own vsync. Generated frames only sit on the
  ticks strictly between the previous real frame's vsync and this one (none within r/2 of a real frame), and while
  the source is slower than the display (Î ≥ 1.5 r) a real frame is scheduled at least one refresh after the
  previous real one (a pair skipped as busy / tiny change right behind a delayed frame used to land on that
  frame's vsync, r/2 apart, and hide it). A faster source, or a burst that would queue past `maxRealFrameDelay`,
  keeps the r/2 step (frames are dropped, never queued). Before the fix, 24 → 60 lost 15 of 71 real frames in the
  scheduler test (a pair's first tick was the previous real frame's vsync at the 2/3-refresh real cadence) and
  4–8 of 73 in the real-time `timing` harness; 60 → 120 with busy skips lost 11–27 of 181. Now 0 everywhere
  (`InterpolationSchedulerTests.testEveryRealFrameIsShownAndGeneratedFramesOnlyFillGaps`, `Tools/harness/interp`
  `timing` checks).
- Pull: the latest ready item with time ≤ target + r/2, except that a real frame due on this vsync (within ±r/2)
  that has not been shown wins over a later generated frame in the same window (a guard; the plan already keeps
  them apart). A generated frame that missed its own slot is never
  shown late; the previous image stays. When nothing new comes, the newest real frame simply stays on screen.
  `keepTicking` tells the view to keep its display link alive while items are pending.
- Multi-view: phases are planned for the fastest view and the lead for the slowest. Each view pulls with its own
  target and refresh and gets the nearest frame. Pruning waits for the slowest active view. Schedule items are
  dropped after 250 ms even if no view pulls (hidden window), so nothing stays pinned.

**Pixel formats / HDR.** History and output textures use the desktop's own `MTLPixelFormat` and the kernels read
and write float. The only 8-bit-specific step is VT's 420v input. `FrameInterpolator.supports(pixelFormat:)` is
true only for 8-bit BGRA/RGBA. For 10-bit / float / HDR desktops the renderer must bypass the interpolator, and
pairs are skipped if fed anyway. HDR interpolation would need tone-mapping into 420v and back, which loses highlights
in generated pixels: future work.

**4:2:0 in generated pixels (HDR agent's point a).** Chosen mitigation: accept 4:2:0 only where the model's output is
actually shown:
- Real frames are always exact.
- Static tiles (and everything outside R) are exact real pixels.
- Generated pixels appear only on content in motion, and only for the in-between refreshes.
Measured on a moving window with red / green / black text lines, against a ground-truth mid frame rendered by the
synthetic source:

| | luma MAE | chroma MAE |
|---|---|---|
| generated frame | 15.6 levels | 3.4 |
| repeating the previous frame (what no-interpolation shows) | 37.4 levels | 6.4 |

So the generated frame is closer to the truth than the status quo in both luma and chroma. The colour of moving
thin coloured text is visibly softer in the generated frame (see shots). Rejected alternative: luma from VT plus
chroma from warped real frames. VT exposes no motion field, so this needs a second flow pass (VTOpticalFlow ≥ 40 ms).

**Colour / brightness match (point b).** All conversions run on the GPU: BT.709 full-range RGB ↔ video-range
Y′CbCr with explicit 16–235/240 scaling in both directions. Measured on flat patches that are identical in both real
frames, full-frame video motion, guard off (raw model output):
- mean signed difference generated − real: B +0.26, G +0.07, R +0.16 levels;
- mean |Δ| 1.27 levels.
That is within the 1–2 level bound, so there is no 2× flicker from conversion. (The moving-window number for "flat
patches next to motion" is −15…−28 levels, but that is legitimately moving text and window edges over those pixels,
not a colour shift.)

**Remote cursor.** It is unaffected. The cursor is never in the framebuffer: `RDPSession.onPointer` turns
FreeRDP's pointer into an `NSCursor` (`RemoteCursor.swift` / `CursorFactory`), and `MetalDesktopView.refreshCursor()`
sets it. macOS draws it. Verified read-only in `RDPSession.swift`, `MetalDesktopView.swift` and `RemoteCursor.swift`.

## 3. Measurements

How to read the numbers:
- **Measured** means the harness ran that exact case on this machine.
- **Synthetic sources**: CPU BGRA framebuffer with dirty rects, like FreeRDP's gdi. The scenarios are:
  - a 640×420-pt window with black, red and green text moving at 600 pt/s over a static text page;
  - text scrolling at 400 pt/s inside a 60 % pane;
  - full-frame panning "video";
  - a blinking caret;
  - a window switch every 12 frames;
  - a small 48-pt icon jumping 120 pt per frame.
- **Headless** = virtual display that asks one refresh before each target (like CADisplayLink); 4 s per case.
- **"made slot"** = share of generated frames that were shown at their own refresh.
- **"real-frame latency"** = arrival → first target time at which that frame (or anything newer) is chosen. Off
  baseline: 27 ms at 60 Hz (one refresh of link lead + quantisation).
- **CPU** = whole harness process (including the synthetic source drawing), % of one core.
- **mem** = phys_footprint growth during the run (history ring, output textures, VT model and pools).

### 3a. On screen, real 120 Hz (built-in XDR panel, CAMetalLayer + NSView.displayLink, presentedTime feedback)

Test window 1000×625 pt on the built-in display. The desktop source is 2560×1600 unless noted. 5 s per run.
"Late gens" = presented more than half a refresh after plan, beyond the constant compositor offset of real frames.

| source | mode | distinct images/s on glass | generated/s | late gens | repeated refreshes | VT proc ms (model) | processing size | arrival→glass latency |
|---|---|---|---|---|---|---|---|---|
| 30 fps | off | 30.0 | 0 | – | 421 | – | – | 43.0 ms |
| 30 fps | auto (→120) | **119.1** | 90.0 | 3 | 4 | 18.6 (14.0) | 592×368 | 92.4 ms (**+49**) |
| 60 fps | off | 60.0 | 0 | – | 282 | – | – | 34.0 ms |
| 60 fps | auto (→120) | **114.9** | 58.1 | 2 | 24 | 9.2 (6.1) | 592×368 | 62.8 ms (**+29**) |
| 30 fps 1920×1080 video | auto | 118.7 | 89.4 | 3 | 6 | 17.7 (13.9) | 640×352 | 90.2 ms |
| 30 fps 3840×2160 scrolling text | auto | 119.1 | 89.4 | 29 | 4 | 21.1 (14.1) | 640×352 | 84.5 ms |

Earlier runs of the same 120 Hz test before the final schedule fixes: x2 at 30 fps gave 59.8 images/s, and 24 → 120
auto gave 94.3 images/s.

The on-screen latency numbers are the authoritative ones. The headless 60→120 row (29.4 vs 27.2 ms) under-counts
because its "anything newer" rule counts generated frames.

### 3b. Headless matrix, 60 Hz and 120 Hz targets (all sizes and scenarios asked for; final code)

| scenario | frame | src→Hz | mode | out fps | gen | made slot | proc ms (VT ms) | proc size, scale | real-frame latency ms | CPU % | mem MB | skips |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| movingWindow | 1920x1080 | 15→60 | auto | 56.5 | 174 | 98.3% | 22.57 (19.30) | 896x496 ×1.00 | 102.8 | 6 | +91 | idle gap:1 |
| movingWindow | 1920x1080 | 24→60 | auto | 50.5 | 129 | 86.0% | 13.03 (10.84) | 640x352 ×0.81 | 72.6 | 8 | +97 | idle gap:1,busy:2 |
| movingWindow | 1920x1080 | 30→60 | auto | 57.8 | 118 | 94.1% | 11.09 (8.83) | 896x496 ×1.00 | 47.9 | 6 | +71 | idle gap:1,busy:2 |
| movingWindow | 1920x1080 | 30→120 | auto | 108.0 | 332 | 97.0% | 18.51 (15.59) | 640x352 ×0.81 | 61.4 | 9 | +122 | idle gap:1,busy:4 |
| scrollingText | 1920x1080 | 15→60 | auto | 59.0 | 179 | 98.9% | 21.14 (18.07) | 896x496 ×0.57 | 100.2 | 6 | +91 | idle gap:1 |
| scrollingText | 1920x1080 | 24→60 | auto | 52.2 | 131 | 89.3% | 12.12 (6.55) | 640x352 ×0.41 | 69.7 | 7 | +97 | idle gap:1,busy:2 |
| scrollingText | 1920x1080 | 30→60 | auto | 55.2 | 115 | 92.2% | 10.51 (5.20) | 640x352 ×0.41 | 51.3 | 12 | +74 | idle gap:1,busy:5 |
| scrollingText | 1920x1080 | 30→120 | auto | 112.5 | 343 | 97.1% | 17.38 (14.25) | 640x352 ×0.41 | 57.7 | 8 | +98 | idle gap:1,busy:2 |
| video | 1920x1080 | 15→60 | auto | 59.0 | 180 | 97.8% | 22.17 (18.28) | 896x496 ×0.46 | 100.5 | 5 | +91 | idle gap:1 |
| video | 1920x1080 | 24→60 | auto | 51.5 | 127 | 91.3% | 16.40 (11.87) | 640x352 ×0.33 | 74.9 | 9 | +97 | idle gap:1,busy:3 |
| video | 1920x1080 | 30→60 | auto | 56.2 | 118 | 91.5% | 12.57 (8.68) | 896x496 ×0.46 | 48.7 | 7 | +70 | idle gap:1,busy:2 |
| video | 1920x1080 | 30→120 | auto | 107.8 | 332 | 97.9% | 17.90 (14.26) | 640x352 ×0.33 | 60.6 | 10 | +105 | idle gap:1,busy:3 |
| movingWindow | 2560x1440 | 15→60 | auto | 58.2 | 178 | 97.8% | 22.27 (18.20) | 896x496 ×0.84 | 101.9 | 5 | +149 | idle gap:1 |
| movingWindow | 2560x1440 | 24→60 | auto | 49.2 | 113 | 91.2% | 13.46 (10.42) | 640x352 ×0.61 | 67.0 | 7 | +154 | idle gap:1,busy:3 |
| movingWindow | 2560x1440 | 30→60 | auto | 57.5 | 119 | 93.3% | 11.72 (8.92) | 896x496 ×0.86 | 48.7 | 6 | +116 | idle gap:1,busy:1 |
| movingWindow | 2560x1440 | 30→120 | auto | 108.2 | 336 | 96.7% | 17.69 (14.23) | 640x352 ×0.61 | 60.2 | 8 | +185 | idle gap:1,busy:3 |
| scrollingText | 2560x1440 | 15→60 | auto | 58.8 | 179 | 98.9% | 22.04 (18.34) | 896x496 ×0.43 | 100.7 | 6 | +149 | idle gap:1 |
| scrollingText | 2560x1440 | 24→60 | auto | 50.8 | 120 | 90.0% | 14.40 (10.76) | 640x352 ×0.31 | 70.8 | 8 | +154 | idle gap:1,busy:1 |
| scrollingText | 2560x1440 | 30→60 | auto | 56.0 | 117 | 89.7% | 12.98 (8.80) | 896x496 ×0.43 | 49.0 | 8 | +101 | idle gap:1,busy:3 |
| scrollingText | 2560x1440 | 30→120 | auto | 109.5 | 333 | 97.6% | 17.66 (13.84) | 640x352 ×0.31 | 60.3 | 10 | +185 | idle gap:1,busy:2 |
| video | 2560x1440 | 15→60 | auto | 58.5 | 179 | 98.9% | 23.45 (18.00) | 896x496 ×0.34 | 101.5 | 7 | +149 | idle gap:1 |
| video | 2560x1440 | 24→60 | auto | 50.0 | 123 | 87.8% | 15.67 (11.29) | 640x352 ×0.24 | 72.8 | 10 | +154 | idle gap:1,busy:2 |
| video | 2560x1440 | 30→60 | auto | 54.8 | 118 | 84.7% | 13.05 (8.73) | 896x496 ×0.34 | 48.8 | 10 | +116 | idle gap:1,busy:2 |
| video | 2560x1440 | 30→120 | auto | 109.8 | 345 | 94.5% | 22.57 (14.84) | 640x352 ×0.24 | 65.9 | 13 | +184 | idle gap:1,busy:2 |
| movingWindow | 2560x1600 | 15→60 | auto | 57.0 | 179 | 94.4% | 25.94 (20.34) | 848x528 ×0.80 | 105.3 | 5 | +160 | idle gap:1 |
| movingWindow | 2560x1600 | 24→60 | auto | 50.2 | 121 | 90.1% | 15.64 (10.83) | 592x368 ×0.57 | 72.3 | 8 | +166 | idle gap:1,busy:1 |
| movingWindow | 2560x1600 | 30→60 | auto | 52.0 | 112 | 88.4% | 14.62 (10.13) | 848x528 ×0.82 | 53.7 | 6 | +125 | idle gap:1,busy:8 |
| movingWindow | 2560x1600 | 30→120 | auto | 106.2 | 331 | 95.5% | 19.10 (14.52) | 592x368 ×0.58 | 63.0 | 8 | +200 | idle gap:1,busy:5 |
| scrollingText | 2560x1600 | 15→60 | auto | 58.2 | 179 | 97.2% | 25.25 (20.39) | 848x528 ×0.41 | 102.3 | 6 | +161 | idle gap:1 |
| scrollingText | 2560x1600 | 24→60 | auto | 50.5 | 125 | 88.0% | 18.78 (12.69) | 592x368 ×0.29 | 74.9 | 9 | +166 | idle gap:1,busy:3 |
| scrollingText | 2560x1600 | 30→60 | auto | 49.8 | 108 | 78.7% | 14.60 (10.13) | 848x528 ×0.41 | 48.2 | 9 | +127 | idle gap:1,busy:12 |
| scrollingText | 2560x1600 | 30→120 | auto | 108.0 | 337 | 96.7% | 19.32 (14.81) | 592x368 ×0.29 | 61.6 | 10 | +214 | idle gap:1,busy:4 |
| video | 2560x1600 | 15→60 | auto | 58.8 | 179 | 98.3% | 25.81 (20.39) | 848x528 ×0.33 | 101.5 | 7 | +161 | idle gap:1 |
| video | 2560x1600 | 24→60 | auto | 51.0 | 121 | 88.4% | 15.32 (10.79) | 592x368 ×0.23 | 71.9 | 10 | +151 | idle gap:1,busy:1 |
| video | 2560x1600 | 30→60 | auto | 48.2 | 102 | 77.5% | 15.03 (10.24) | 848x528 ×0.33 | 47.5 | 11 | +127 | idle gap:1,busy:18 |
| video | 2560x1600 | 30→120 | auto | 103.5 | 321 | 96.3% | 20.08 (13.74) | 592x368 ×0.23 | 65.4 | 13 | +215 | idle gap:1,busy:5 |
| movingWindow | 3840x2160 | 15→60 | auto | 58.8 | 179 | 98.3% | 22.71 (18.26) | 896x496 ×0.56 | 101.4 | 6 | +307 | idle gap:1 |
| movingWindow | 3840x2160 | 24→60 | auto | 49.8 | 123 | 86.2% | 13.51 (9.68) | 640x352 ×0.41 | 69.2 | 9 | +281 | idle gap:1,busy:2 |
| movingWindow | 3840x2160 | 30→60 | auto | 58.5 | 119 | 97.5% | 12.74 (8.84) | 896x496 ×0.57 | 48.7 | 8 | +239 | idle gap:1,busy:1 |
| movingWindow | 3840x2160 | 30→120 | auto | 110.2 | 341 | 96.8% | 18.49 (14.01) | 640x352 ×0.41 | 60.4 | 10 | +410 | idle gap:1,busy:2 |
| scrollingText | 3840x2160 | 15→60 | auto | 58.2 | 178 | 98.3% | 25.46 (18.32) | 896x496 ×0.29 | 102.1 | 8 | +307 | idle gap:1 |
| scrollingText | 3840x2160 | 24→60 | auto | 49.5 | 114 | 90.4% | 14.09 (8.52) | 640x352 ×0.20 | 68.4 | 12 | +281 | idle gap:1 |
| scrollingText | 3840x2160 | 30→60 | auto | 47.0 | 108 | 65.7% | 14.71 (8.96) | 896x496 ×0.29 | 47.6 | 12 | +239 | idle gap:1,busy:12 |
| scrollingText | 3840x2160 | 30→120 | auto | 108.2 | 333 | 97.3% | 20.36 (13.65) | 640x352 ×0.20 | 64.3 | 15 | +411 | idle gap:1,busy:3 |
| video | 3840x2160 | 15→60 | auto | 57.8 | 176 | 98.3% | 28.39 (17.90) | 896x496 ×0.23 | 105.7 | 11 | +307 | idle gap:1 |
| video | 3840x2160 | 24→60 | auto | 48.8 | 118 | 85.6% | 19.79 (11.15) | 640x352 ×0.16 | 70.1 | 16 | +313 | idle gap:1,busy:1 |
| video | 3840x2160 | 30→60 | auto | 56.2 | 120 | 96.7% | 16.88 (8.83) | 896x496 ×0.23 | 61.0 | 18 | +240 | idle gap:1 |
| video | 3840x2160 | 30→120 | auto | 114.2 | 344 | 99.1% | 25.19 (15.70) | 640x352 ×0.16 | 66.3 | 20 | +379 | idle gap:1,busy:2 |
| movingWindow | 1920x1080 | 30→60 | off | 30.2 | 0 | 0.0% | 0.00 (0.00) | 0x0 ×0.00 | 27.0 | 1 | +16 | off:121 |
| movingWindow | 3840x2160 | 30→60 | off | 30.2 | 0 | 0.0% | 0.00 (0.00) | 0x0 ×0.00 | 27.9 | 3 | +65 | off:121 |
| caret | 1920x1080 | 30→60 | auto | 30.2 | 0 | 0.0% | 0.00 (0.00) | 0x0 ×0.00 | 27.2 | 0 | +22 | idle gap:1,tiny change:120 |
| caret | 3840x2160 | 30→60 | auto | 30.2 | 0 | 0.0% | 0.00 (0.00) | 0x0 ×0.00 | 26.6 | 0 | +71 | idle gap:1,tiny change:120 |
| sceneCut | 1920x1080 | 30→60 | auto | 57.0 | 110 | 98.2% | 11.16 (8.88) | 896x496 ×1.00 | 48.3 | 6 | +71 | idle gap:1,scene cut:9,busy:1 |
| movingWindow | 1920x1080 | 60→60 | auto | 49.8 | 0 | 0.0% | 0.00 (0.00) | 0x0 ×0.00 | 27.2 | 2 | +30 | idle gap:1,at display rate:240 |
| movingWindow | 1920x1080 | 60→120 | auto | 103.8 | 226 | 96.0% | 7.96 (5.90) | 640x352 ×0.82 | 29.4 | 9 | +82 | idle gap:1,busy:14 |
| movingWindow | 1920x1080 | 30→60 | auto | 49.2 | 109 | 92.7% | 10.67 (8.48) | 640x352 ×0.81 | 57.6 | 7 | +103 | idle gap:1,at display rate:3,busy:10 |
| movingWindow | 1920x1080 | 30→60 | fixed(3) | 58.8 | 118 | 98.3% | 10.98 (8.87) | 896x496 ×1.00 | 47.9 | 5 | +71 | idle gap:1,busy:2 |
| movingWindow | 1920x1080 | 15→60 | fixed(4) | 58.8 | 180 | 98.3% | 20.80 (18.16) | 896x496 ×1.00 | 100.8 | 5 | +91 | idle gap:1 |

Notes:
- Rows after the 4K block:
  - two "off" baselines;
  - caret (never interpolated: tiny change);
  - scene cut (9 of 10 cuts detected; the 10th fell in the warm-up pairs);
  - 60→60 (pass-through: "at display rate");
  - 60→120;
  - 30→60 with ±30 % arrival jitter;
  - fixed x3;
  - fixed x4.
- The adaptive level settles at level 1 (≈ 450 k px) for x2 and at level 2 (≈ 225 k px) for 4× / 120 Hz. This is
  because the paced ANE call takes 8.8 ms at 896×496 and 14–15 ms at 1280×720 or for three phases. Level 0 at 30 fps
  measured 45 % made-slot before adaptation, so the step-down is needed.
- "made slot" is lowest for full-frame content at 2560×1600 and 4K, 30→60 (66–78 %). There the time from arrival
  to ready is dominated by our own GPU work at full resolution (blit + tile mask + composite of 8 M px:
  proc − model ≈ 5–8 ms) and by the history copy. See risks / optimisations.
- 24→60: 86–91 % made, 49–52 fps out (ideal 60). Some ticks are dropped as unreachable when a pair is short.

### 3c. Exactness and quality (harness `exact`, generated frames read back and compared bit-for-bit)

| case | generated frames checked | static pixels away from motion ≠ real | gen vs ground truth (luma / chroma MAE) | hold-previous vs truth |
|---|---|---|---|---|
| moving window 1920×1080 x2 | 36 | **0** | 15.6 / 3.4 | 37.4 / 6.4 |
| moving window 3840×2160 x2 (scale 0.83) | 36 | **0** | 16.1 / 3.2 | 37.7 / 6.4 |
| scrolling text 2560×1600 x2 (scale 0.41) | 36 | **0** | 29.0 / 0.5 | 53.8 / 0.6 |
| moving window 1920×1080 x4 (3 phases) | 90 | **0** | 15.7 / 3.4 | 37.5 / 6.5 |
| video 1920×1080 x2 | 36 | **0** | 0.5 / 0.7 | 0.9 / 0.7 |
| small icon jumping 120 px | 0 (all 39 pairs skipped as "jump") | 0 | – | – |

- Colour / brightness bias, raw model output on flat patches: +0.07…+0.26 levels, mean |Δ| 1.27.
- Screenshots in `build/interp-tests/shots/`, looked at:
  - Text in the moving window is readable in generated frames, including red and green lines, at 1080p and 4K.
  - Static background text is pixel-exact.
  - In the strip the window uncovers or covers, background text is smeared for that one generated frame (the
    model guesses occluded content); this is the main visible artifact.
  - Scrolling text processed at scale 0.41 is softer in generated frames.
  - `smallFast-*-gen` shows the failure the "jump" rule now avoids: two faded copies instead of one object halfway.

### 3d. Lifecycle

- Resize (1920×1080 → 2560×1440 → 1280×720 → 3840×2160 within one interpolator): the first interpolated pair arrives
  ≈ 370 ms after `configure` (368–377 ms, `run.sh` resize, 2026-12-20; it was 103–110 ms when this was first
  written, before the 5-sample / 5-frame auto hold and the translation path), with sessions already cached for these sizes. A size never seen before costs ~1 s,
  and frames show without interpolation meanwhile. No crash, no stale frames.
- 400 and 800 create → feed → shutdown cycles: **every** cycle closed with a pair in flight. Results: 0
  interpolators alive after settle; footprint +32.7 MB after 400 and +32.5 MB after 800 (flat, i.e. no leak);
  threads 6 → 11 (GCD pool).
- Background / no window: works; the headless harness is a background CLI process.
- Multiple sessions: the backend serializes calls per size and lets different sizes overlap. Two sessions
  interpolating at the same time share one ANE, so expect roughly additive model time. Not measured.

## 4. Phase-2 integration plan (implemented as described, with the deviations listed in §6)

The reworked `MetalRenderer` already has the right seams: IOSurface BGRA double buffer, `FrameRef` with dirty rects /
arrival / sequence, `frameHistory()`, and `presentationSlotLocked()` ("A frame interpolator hooks in here").

1. **Ownership.** `MetalRenderer` gets `private(set) var interpolator: FrameInterpolator?`, created lazily when
   `mode != .off && FrameInterpolator.isAvailable && FrameInterpolator.supports(pixelFormat: Self.desktopPixelFormat)`.
   Add `func setFrameInterpolation(_ mode: InterpolationMode)` (main thread). Nil the interpolator (after `shutdown()`)
   when turned off, so the off path costs nothing.
2. **Settings.** `SessionWindowController.init(request:)`, next to `renderer.setSmoothScaling`, calls
   `renderer.setFrameInterpolation(InterpolationMode(multiplier: request.profile.performance.frameInterpolation.multiplier))`.
   If profiles can change live, call it again on change.
3. **Resize.** In `setFramebuffer(...)`, after the new `Desktop` is made, call
   `interpolator?.configure(width:height:pixelFormat: Self.desktopPixelFormat)`. Configure on the size that is
   *promoted* (`promotePendingLocked`), not on the pending one. Until promotion the interpolator must not be fed
   frames of the new size: feed only uploads that go to `desktop`, not `pending`.
4. **Feeding.** At the end of `upload(...)`, after the back buffer was written and published as front (outside the
   mutex), call
   `interpolator?.ingest(base: front.base, stride: front.bytesPerRow, dirty: rects.map(InterpRect.init), time: front.arrival)`.
   This is a CPU dirty-rect copy from the IOSurface memory, the same cost as the renderer's own `copy`. The
   alternative `ingest(pixelBuffer: front.pixelBuffer, …)` uses a GPU blit plus a wait under 1 ms. Prefer the CPU
   path on the protocol thread; use the pixel-buffer path when the H.264 zero-copy path produces frames without CPU
   pixels. Add `InterpRect.init(_ r: naru_rect)` in a small extension in the renderer file, because Interpolation/
   must not import NaruRDP.
5. **Drawing.** Change `draw(in:synchronous:)` to `draw(in:synchronous:target:refresh:viewID:)`.
   `presentationSlotLocked()` stays for the non-interpolated path. With an interpolator, call
   `interpolator.frame(view: viewID, at: target, refreshInterval: refresh)` *outside* the renderer mutex (it has its
   own lock), draw `f.texture` with the existing pipeline, and call `f.hold(until: commandBuffer)` before commit. If
   it returns nil (no frame fed yet), fall back to the slot. The nearest sampler / smooth-scaling logic is unchanged
   (same size as the desktop).
6. **Display link.** In `MetalDesktopView.tick()`:
   - pass `link.targetTimestamp`, `link.targetTimestamp - link.timestamp` and a stable view ID;
   - draw when `signal.dirty.exchange(false)` **or** the interpolator's last frame had `keepTicking`;
   - do not pause after 30 idle ticks while `keepTicking` is true.
   `interpolator.onNewContent = { [weak signal] in signal?.contentChanged() }` wakes a paused link when generated
   frames become ready. The tick needs a link reference: `DisplayLinkProxy.tick(_ link:)` already receives it.
   During live resize (synchronous draw) bypass the interpolator and draw the newest real frame.
7. **Refresh rate / multi-monitor.** In `updateFrameRateRange()` (which already reacts to screen changes), call
   `renderer.interpolator?.setView(viewID, refreshRate: Double(screen.maximumFramesPerSecond))`, and
   `removeView(viewID)` in `teardown()`. One `FrameInterpolator` per session (renderer), one view ID per
   `MetalDesktopView`; a session spread over several windows / displays registers each. The preferred frame-rate
   range must allow the full display rate while interpolating; it already does (min 60, max screen).
8. **Teardown.** `MetalDesktopView.teardown()` → `removeView`. Renderer `deinit` / session close →
   `interpolator?.shutdown()` (non-blocking; an in-flight pair is discarded). VT sessions are process-wide and stay
   cached (≤ 4 sizes). On app termination `VTLowLatencyBackend.shared.endAllSessions()` is optional.
9. **Prewarm.** `configure` already starts the level-0 session. Optionally prewarm at connect, before the first
   motion, so the first ~1 s model compile per size and boot is not visible.
10. **Settings UI** (NaruLibraryUI, not this agent's): on macOS < 26 show the option disabled with "requires macOS 26".
    Consider labelling `auto` as "up to display refresh".

**HUD rows** (`SessionWindowController.updateHUD`, from `renderer.interpolator?.snapshot()`, differentiated over the
0.5 s HUD interval like the existing rows):
- `Interpolation`: `VT low-latency · auto ×4` / `off` / `unavailable (macOS < 26)` / `paused: <last skip reason>`
- `Source fps`: `stats.sourceFPS` (median cadence)
- `Output fps`: presented fps (existing row) and `generatedShown` per second
- `Generated / dropped`: Δ`generatedFrames` / Δ`generatedDropped` per second, plus the skip-reason counts (idle, tiny,
  jump, scene cut, busy, warming)
- `Processing`: `avgProcessingMs` (VT `avgModelMs`), `avgArrivalToReadyMs`
- `Processing size`: `processingWidth×processingHeight @ scale` and `level`
- `Added latency`: `realFrameDelayMs`

## 5. Open risks / known limits

- **Latency is the price.** Measured on glass at 120 Hz: +49 ms for 30→120 and +29 ms for 60→120. Headless 60 Hz:
  +21 ms (30→60), +74 ms (15→60). Typing and pointer-driven feedback after idle are not delayed: the first frame
  after > 200 ms idle, tiny changes and caret blinks are shown at once. Continuous drags do carry the delay. This
  is inherent: a generated frame needs the next real frame.
- The ANE is 2.6× slower when paced than back-to-back. Processing therefore runs at ≈ 450 k px (x2) or ≈ 225 k px
  (x4 / 120 Hz), and full-screen content at 4K is processed at scale 0.16–0.3 and looks soft in generated frames.
  Real frames are unaffected.
- Our own GPU work at 4K full-frame (≈ 5–8 ms) reduces made-slot to 66–78 % for full-screen motion at 2560×1600 / 4K,
  30→60. Optimisations not done:
  - composite into the output only over R and keep the outputs as copies of the last real frame (dirty-rect update)
    instead of a full 4K blit each time;
  - compute the static-tile mask only on the dirty rects;
  - or return base + overlay (R-sized texture) and let the renderer draw two quads. This also cuts memory, see next.
- Memory: history ≥ 4 + outputs 1–6 full-size textures. 4K: +240 MB (x2) to +410 MB (x4) measured; 1080p: +70…120 MB.
  The overlay design above would remove most of the output part.
- Occlusion strips next to moving windows are smeared in generated frames (model behaviour).
- Motion larger than the object (jump) is skipped by the cluster rule. A single big rect containing a fast small
  object (e.g. a GFX codec sending one large region) is not caught, and shows as two ghosts in generated frames.
- The 921 600 px limit and the 1920×1080 special case are empirical, on M1 Max / macOS 27. Other chips may differ.
  Every session is validated with one blank pass, and on failure the level steps down automatically.
- 24 → 60 reaches 49–52 fps out, not 60. Irregular cadence (±30 % jitter) gives ~49 fps out at 93 % made.
- Scene-cut detection is a histogram test. Switching between two similar-looking text windows is not detected, and
  can morph for one generated frame.
- HDR / 10-bit: not supported by the VT API. Interpolation must stay off (the gate is in place).
- Not measured: two RDP sessions interpolating at once; a GPU-heavy concurrent load; the H.264 / AVC444 decode path
  (only gdi-style CPU frames were fed).

## 6. Phase 2: integrated into the renderer (renderer-track agent, 2026-12-17 ~08:40)

### What was wired (files)
- `MetalRenderer.swift`: `setFrameInterpolation(_:)` (runtime, no reconnect; off/unavailable/10-bit -> the
  interpolator is shut down and dropped, so the off path does no work), `setHighBitDepthStream(_:)` (for the
  HDR work: bypasses interpolation), `setInterpolationView/removeInterpolationView`, `interpolationStats()`,
  `interpolationHUDRows(now:)`. `configure` on the first desktop and on promotion of a resized one (never
  on the pending one); `ingest(base:…)` at the end of `upload` (CPU dirty-rect copy from the just-published
  IOSurface, under the desktop's write lock); `draw(in:synchronous:target:refresh:viewID:) -> DrawResult`
  pulls `frame(view:at:refreshInterval:)` outside the renderer mutex, skips the draw when the frame on glass
  is still the right one (`isNew == false`, unless `forceRedraw`), holds the texture until the command buffer
  completes; live resize (synchronous) bypasses the interpolator. Diagnostics hooks for the harness:
  `presentTrace`, `drawSourceHook`, `interpolatorFeedHook`. `InterpRect(naru_rect)` extension.
- `MetalDesktopView.swift`: stable `interpolationViewID`, refresh rate registered in `updateFrameRateRange`
  (so a move between the 120 Hz and 60 Hz panel re-plans), removed in `teardown`; `tick(link)` passes
  `targetTimestamp` / interval, keeps the link alive while the schedule has frames due (`keepTicking`),
  pauses after 30 idle ticks otherwise (unchanged idle behaviour). `forceRedraw` on drawable size changes.
- `SessionWindowController.swift` (2 small marked edits): `renderer.setFrameInterpolation(...)` from
  `profile.performance.frameInterpolation` in init; HUD rows appended from `renderer.interpolationHUDRows`
  (Interpolation backend/mode, Source fps, Output fps (+generated/s), Generated / dropped, Processing ms +
  added latency, Processing size @ scale + level, Skipped reasons). Strings are English (L10n is not mine).
- `Interpolation/FrameInterpolator.swift`: `ingest` returns the frame's sequence number; **outputs cap 8 ->
  14** (integrated x4 at 30 fps ran out: `noBuffers(output slots)`, 122 dropped/6 s); **exact dirty-rect
  mask** in the composite (`InterpolationKernels.swift`: pixels outside the frame's dirty *rects* - not just
  outside their bounding box - are always the real pixel; before, 1 001 px in 14/20 generated frames between
  separated rects came from the model).

### Measurements (real session window vs local GFX server, render harness `build/perf/harness`)
Window 480x300 pt dimmed, remote 2000x1280 / 1920x1080 AVC444v2, moving bar pattern, 6 s per row after 3 s
warm-up. Latency = upload published -> first time on glass (presentedTime). "On time" = generated frame on
glass at its planned vsync, relative to the real frames' constant compositor offset. Results:
`build/perf/render/b1..b7.txt`.

| source -> display | mode | presented fps | intervals = 1 refresh | generated shown / dropped | gen on time | latency p50 (off -> on) | client CPU % |
|---|---|---|---|---|---|---|---|
| 30 -> 120 Hz | off | 30.0 | - | - | - | 25.0 | 8.2 |
| 30 -> 120 Hz | auto (x4) | **117.2** | 97.4 % | 542 / 7 | 79.6 % (rest 1 refresh late, real frames shift the same way) | 75.1 (**+50**) | 20.8 |
| 30 -> 120 Hz | x2 | 54.9 | (every 2nd) | 157 / 25 | 99.3 % | 57.8 (+33) | 16.9 |
| 30 -> 60 Hz | off | 29.9 | - | - | - | 48.6 | 7.0 |
| 30 -> 60 Hz | x2 | **59.2** | 98.9 % | 183 / 2 | 93.2 % | 65.8 (**+17**) | 18.1 |
| 30 -> 60 Hz | auto | 59.5 | 99.2 % | 188 / 0 | 85.6 % | 100.1 (+52, see note) | 17.2 |
| 60 -> 60 Hz | auto | 60.1 | 100 % | 0 ("at display rate" 374) | - | 38.5 (off 38.0: **+0.5**) | 12.7 |
| 60 -> 120 Hz | auto | 67.7 | 35 % | 82 (mostly "jump" skips) | - | 31.6 (off 31.8) | 16.2 |
| 1 fps idle -> 120 Hz | auto | 1.0 | - | 0 ("idle gap") | - | 28.5 (off 28.2) | **1.4** (off 1.3) |
| 2560x1600 full motion 28 -> 60 Hz | x2 | 48.1 | 80.6 % | 137 / 21 | 96.2 % | 67.2 | 37.6 |
| 2560x1600 full motion 28 -> 120 Hz | auto | 93.7 | 70.6 % | 412 / 15 | 64.0 % | 66.3 | 40.0 |
| 24 -> 60 Hz (bar) | auto | 31.7 | 51 % | 49 (113 "jump" skips) | - | 47.8 (off 40.3) | 8.7 |

Notes: interpolation added latency is the price (+17 ms x2 at 60 Hz, +33 ms x2 / +50 ms x4 at 120 Hz); the
scheduler's planned delay was 50 ms for both x2 and auto at 60 Hz, so the 100 ms auto@60 Hz latency in one
run is unexplained (one run only; repeat it). The test bar (16 px, server-side bounding boxes) moves far per
frame at 24 and 60 fps, so the "jump" rule (two separate small clusters) skips most of those pairs - that
is the rule working, not a failure, but it means 24 -> 60 was not exercised with smooth motion here.

### Exactness in the integrated path (readback of what the renderer actually drew, bit for bit)
Every run with `exact=N` blits the drawn source texture of N real and N generated frames and compares with a
CPU copy of the frames fed at upload time: **real frames: 0 mismatched pixels (100 frames over all runs);
generated frames: 0 pixels outside the dirty rects differ from the real frame (100 frames)**, after the
dirty-mask fix. Inside the rects, 1.6-2.1 % of the static (prev == cur) pixels come from the model (the
by-design guard next to motion, §2). Real-host (Windows idle desktop): 10 + 10 frames, 0 mismatches.

### Leaks / lifecycle (10 sessions opened and closed, 2.5 s of interpolation each, then `leaks`)
- interpolation auto: footprint after each close 257 -> 264 -> 306 -> 268 -> 271 -> 296 -> 268 -> 284 -> 309
  -> 269 MB (flat, oscillating with the VT session cache); `leaks`: 416 leaks / 19 968 bytes.
- interpolation off (baseline): footprint flat at ~144 MB; `leaks`: 415 leaks / 19 856 bytes.
- So the interpolator adds no leak (the remaining ~2 KB per session are small NSArray/NSSet objects present
  without interpolation too - session/AppKit side, not attributed; MallocStackLogging was not used). The VT
  workaround (process-wide sessions + pools) holds: +~120 MB resident, not growing. 0 live engines after.
- Runtime toggle without reconnect works (the harness switches off/auto/x2 inside one session).

### Still open
- 2560x1600+/4K full-screen motion: on-time 64 % at 120 Hz (96 % for x2 at 60 Hz), output 94 of ~112 fps;
  our own full-size GPU work per pair is the limit (§5 optimisations not done).
- Edge smear next to moving window borders: unchanged (model behaviour).
- 24 -> 60 with smooth motion not measured in the integrated path (test pattern triggers "jump").
- Real Windows motion (84 fps source on 120 Hz `auto`) not measured yet (perf.md "Real Windows host").
- Settings UI must show "requires macOS 26" when `FrameInterpolator.isAvailable` is false (NaruLibraryUI).

## 7. Phase 3: real-Windows findings fixed (interpolation agent, 2026-12-17 09:10–09:40)

Status: component done and measured headless; leaks checked in the real session code. **On-screen runs
(local window batches, real host) not done: the Mac's screen was locked from ~09:13** (`CGSSessionScreenIsLocked`
= 1, every window occluded, the display link never draws: `draws_fps` 0 even with interpolation off). Run
`scripts/bench/render/interp-local.sh all` and `build/perf/winhost-render2.sh` with the screen unlocked.
Headless harness now symlinks the live sources (`build/interp-tests/harness/Sources/interp-harness/Interpolation
-> Sources/NaruSession/Interpolation`; old copy in `build/interp-tests/backup-0849/`).

### 7a. Root cause of the 5.9 % "static pixels inside dirty rects that differ" (real host, `auto@120`)
The motion source was `for /l … echo NARU-FPS-TEST %i …` at ~12 k lines/s: every frame shows a *new*
screenful (≈180 lines scrolled per frame, more than the window holds), so the change is in-place redrawn
text, not motion. Pixels that are identical in both frames are the black background and the repeated
`NARU-FPS-TEST` prefixes; the old guard (§2: static 16 px tiles, else "prev == cur and |model − real| < 0.25")
let the model through on every pixel near changing digits where the model disagreed by > 64 levels — i.e.
the model's cross-fade / smear of the digits. Reproduced with the synthetic `consoleFlood` scenario.
Not the cause: chroma subsampling (the 4:2:0 round trip gives ±1–2 levels, far below the 0.25 threshold),
nor pixels outside the rects (0 there).

### 7b. Fix: three paths per pair (FrameInterpolator.process)
1. **Exact translation path** (new, default): GPU search for one integer translation v of the dirty box
   (coarse 4×4-block grid: ±512 px along each axis + ±64 px 2-D; then full resolution ±2 px around the 4 best
   coarse candidates and the last pair's v). A changed pixel is explained if cur(p) ≈ prev(p − v) or
   prev(p) ≈ cur(p + v) (24-level tolerance for H.264). Accepted at ≥ 97 % explained, or ≥ 80 % when the
   previous pair found the same v ± 2 px (redrawn repetitive text matched by coincidence once at 80 %:
   (76, 0) on `consoleFlood`). In-between frames are **shifted real pixels** (u = round(v·φ)): consistent
   moving content from the nearer frame, else the real pixel where prev == cur, else the side that is not the
   moving layer. Never a blend, no 4:2:0, no model. GPU 2–4 ms at 1080p (analysis 1.4–3.5, fine 0.2–0.7,
   composite 0.1).
2. **In-place change** (new skip reason): no translation and ≥ 50 % of the box bit-identical in both frames →
   no in-between frames (a cross-fade would smear text). After 2 such pairs the next ones are shown at once
   (no delay) and only analysed (≈ 2 ms) until motion returns.
3. **Model (VT)** for the rest (video, non-rigid motion) with the **strict per-pixel guard**: prev == cur →
   real pixel, no dilation (the old tile/threshold guard remains only as `legacyTileGuard` for A/B).

### 7c. Exactness and quality, headless `exact` (1920×1080, 30 fps, x2, 36 generated frames each)
"static ≠ real": pixels identical in both real frames that the generated frame changed and that are not an
exact copy of the translated content. "covered": static pixels over which moving content passes (the
justified exception: e.g. black between console lines that a scrolled line covers at φ = 0.5; each such
pixel is an exact copy of a real pixel). Edge energy = Σ|∇Y| generated / truth (1 = as sharp as truth).

| scenario | path | static ≠ real | covered | non-copy px | luma MAE vs truth (hold-prev) | edge energy |
|---|---|---|---|---|---|---|
| consoleScroll 18 px/frame | translation | **0** | 8.57 M | 0 | **0.50** (53.3) | 0.992 |
| consoleScroll | VT strict | 0 | – | – | 32.8 | 0.43 |
| consoleScroll | VT legacy guard (before) | 6.98 M | – | – | 21.3 | 0.53 |
| scrollingText 13–14 px/frame | translation | **0** | 4.88 M | 0 | **7.9** (50.9) | 0.996 |
| scrollingText | VT strict / legacy | 0 / 5.20 M | – | – | 28.5 / 22.9 | 0.47 / 0.50 |
| movingWindow (20, 12) px/frame | translation | **0** | 0.83 M | 0 | **5.0** (37.8) | 1.002 |
| movingWindow | VT strict / legacy | 0 / 0.82 M | – | – | 19.1 / 15.9 | 0.46 / 0.56 |
| video pan 10 px/frame | translation | 0 | 0.66 M | 0 | 0.12 (0.93) | 1.000 |
| consoleFlood (real-host case) | in-place skip | 0 (no frames) | – | – | – | – |

Update 2026-12-20: the current code classifies the `exact consoleScroll` run as **in-place change** (≥ 50 % of
the box bit-identical: the scrolled console lines are mostly black), so it takes the in-place path and generates
0 frames (`gen checked 0`); the "translation, 36 frames" row above describes the code of 2026-12-17. The run still
checks 0 pixels changed outside the rects. `run.sh` prints this as `KNOWN`; it is the intended in-place behaviour,
not a regression to fix.
Outside the dirty rects: 0 differing pixels in every run. Shots: `build/interp-tests/shots/consoleScroll-*`
(VT output on scrolled text is garbled, translation output equals the truth), `movingWindow-…-gen0.50.png`.
Trade-off of the strict guard on the model path: on text it punches holes (MAE +3…+11 vs legacy) — which
is why text motion must not reach the model at all; on video static pixels inside the box are rare.

### 7d. `auto` policy for ratios near 1 (scheduler `autoLevel`, 5-frame hysteresis)
ticks = refreshes per source frame. ≥ 1.9 (source ≤ 0.53 × refresh: 30→60, 24→60, 60→120): interpolate.
1.6–1.9 (65–75 fps on 120 Hz): only pairs that take the exact translation path (cheap: 4–6 ms arrival→ready);
model pairs there are shown as is (the real host measured +19 ms and 57 "busy" skips with the model).
< 1.6: pass-through. Fixed ×N keep the plain 1.5 rule. Headless 120 Hz (movingWindow 1080p):

| source | mode | out fps | 1-refresh intervals | latency avg (off) |
|---|---|---|---|---|
| 65 | off | 65.2 | 24 % (68 % two, 8 % three) | 10.5 |
| 65 | auto (translation) | 106 | 88 % | 24.4 (+14) |
| 60 | auto | 99 | 81 % | 23.2 (off 11.4) |
| 75 | auto (band) | 83 | 56 % | 13.9 |
| 85 | auto | pass-through | 56 % | 10.8 |
| 30 | auto | 111.5 | 92 % | 40.7 (off 9.9) |
The 24 % one-refresh intervals of 65 fps on 120 Hz with interpolation off is the cadence itself (exact 65-in-120
gives 10/65 = 15 %; arrival jitter turns some 2-refresh holds into 1 + 3), reproduced headless without any
renderer, i.e. not pacing jitter added by the renderer.

### 7e. Integration fixes found with the window harness before the screen locked
- **Display-link lead is measured, not assumed.** On the 60 Hz external display the integrated run dropped
  157 of 181 generated frames although jobs took 8 ms. Headless with the pull moved 2 refreshes ahead of the
  target: 3 % made slot (1 refresh: 97 %). CADisplayLink there asks ~2 refreshes early. `frame(view:at:)` now
  records `targetTimestamp − now` per view (decaying max + 1 ms) and the scheduler plans with the largest one;
  headless with a 2-refresh lead: 98.3 % made (latency +16 ms, the honest cost of that lead).
- **Translation aliases on periodic content.** The local server's `--motion full` pattern (gradient + 64 px
  checker moving 4 px/frame) was matched at (−68, 0) and (−4, 2) as well as the true (−4, 0) under the
  24-level tolerance. Fine candidates are now ranked by mean error over the pixels they explain, and a pair
  is rejected (no shift) when another candidate > 2 px away explains ≥ 98 % as many pixels with ≤ 1.25× + 0.25
  levels the error (periodic stripes / checkers / identical lines). After the fix the 30 fps server pattern reported
  (−4, 0) as last motion in all 7 runs (6–21 % of its pairs went to the model: the +8 px bar and rejected
  aliases); the 60 fps pattern still reported (−5, 1) and (−18, 0) once each, so a temporal preference was
  added (the previous pair's shift wins when within 2 % explained / 15 % error of the best). Not re-measured
  (screen locked) — **open risk: aliases on synthetic periodic patterns; verify on the real host.**
- **Processing estimate**: 90th percentile of the last 20 arrival → ready times instead of a decaying max (one
  slow pair such as a model warm-up stayed in the plan for ~3 s: a 30 → 60 run planned 71 ms with 8 ms jobs).
  This is the most likely cause of the single 100 ms 30 → 60 "auto" run of §6 (harness warm-up 2 s < decay).

### 7f. Latency guarantees (headless timing, movingWindow 1080p, final code)
- A real frame is never held for a generated one: real items are always "ready"; generated frames that miss
  their refresh are skipped. Real frames on screen vs their planned refresh: 0 refreshes for 93–98 %, never more
  than 2 (30→60: 0:112 1:4 2:5; 30→120: 0:112 1:1 2:8; 24→60: 0:88 1:6 2:3; 15→60: 0:52 1:4 2:5).
- Added latency = the planned delay D = (1 − φmin)·Î + c + lead, capped at `maxRealFrameDelay` = 100 ms (pairs
  needing more are shown at once). Measured latency avg, off → auto: 30→60 24.9 → 44.3 (+19), 30→120 9.9 → 42.3,
  24→60 22.2 → 52.3, 15→60 → 78.2, 60→120 11.4 → 23.2, 65→120 10.5 → 24.4. Model path (video): 30→60 54.7,
  30→120 61.5.
- Not delayed at all: the first frame after > 200 ms idle, tiny changes, jumps, scene cuts, in-place changes
  (after 2 such pairs), sources near the display rate (auto).

### 7g. Full-screen 2560×1600, 28 → 120 (headless timing; on-screen not re-measured)
Output-slot copies are now refreshed by dirty rects (`Slot.baseSeq/written`) instead of a full blit per pair,
and the 16 px tile mask kernel runs only in the legacy guard mode. Model path (`INTERP_NOTRANSLATE=1`): 97.7 %
made slot, 88 fps out, proc 23.5 ms (model 15.5). Translation path (the server pattern / scrolling): 97.9 %,
96.5 fps out, proc 11.3 ms (the full-frame search reads every pixel once). 4K video 30 → 60 auto: 91.7 %.

### 7h. 24 → 60 with small per-frame motion
movingWindow (24 fps, 25 px/frame diagonal, translation path): 51.2 fps out of an ideal 60, 88.7 % made slot,
84 % one-refresh intervals, latency 52 ms (off 22). Ticks that fall within 1/8 of a real frame are not
generated (phase grid 0.125–0.875), which is most of the gap to 60.

### 7i. Edge smear next to moving windows
Rigid window drags take the translation path: the window and the strip it uncovers are exact real pixels
(movingWindow: 0 non-copy pixels, MAE 5.0 vs truth, edge energy 1.00). Remaining: a diagonal move leaves a
dx/2 × dy/2 notch at the leading corners outside both dirty rects (those pixels keep the real background by the
"outside the dirty rects is always real" rule). Windows with soft shadows / animated content fall back to the
model (smear there unchanged) or, when mostly static, to in-place.

### 7j. Other changes
- HUD: `Interpolation/InterpolationHUD.swift` builds the rows with localized labels (keys in
  `Resources/ko.lproj/Localizable.strings`: row labels, skip reasons, "exact shift N · model N" method row).
- Profile editor: under the frame-interpolation picker a note when unavailable ("Requires macOS 26 or later…"
  / "Not supported on this Mac…", Korean in `KoreanStrings`): `ProfileEditor.swift` (`import VideoToolbox`,
  `frameInterpolationUnavailableNote`), `NaruLibraryUI/Strings.swift`.
- Lifecycle: 400 create/feed/shutdown cycles: 0 alive, +26 MB (flat). Resize 4 sizes: no errors.
  10 real sessions (RenderHarness `cycles=10`, auto, local server): footprint after each close 166–277 MB
  oscillating, `leaks` 416 / 19 936 B (baseline without interpolation 415 / 19 856 B): no leak added.
- Debug: `NARU_INTERP_DEBUG=1` prints per-pair GPU stage times and search winners.

### 7k. Call-site change needed in MetalRenderer.swift (owner: multi-monitor agent)
`interpolationHUDRows(now:)`: keep the rate computation, replace the returned rows:
```swift
if mode.isOff { hudLastInterp = nil; return InterpolationHUD.inactiveRows(unavailableReason: nil) }
guard let s = interpolationStats() else {
    hudLastInterp = nil
    return InterpolationHUD.inactiveRows(unavailableReason: interpolationUnavailableReason() ?? "unavailable")
}
… (outFPS / genPerS / dropPerS as now) …
return InterpolationHUD.rows(stats: s, mode: mode, outFPS: outFPS, generatedPerS: genPerS, droppedPerS: dropPerS)
```
(the `modeText` / `skips` locals become unused). Nothing else: all other call sites are unchanged and
backward compatible.

### 7l. Real-host run (request to the orchestrator; Mac screen must be unlocked)
1. Start in the user's session, via Win+R, a self-closing console that scrolls ~1 line per frame for ~40 s and
   then floods:
   `powershell -NoProfile -Command "1..2600|%{'NARU-SCROLL {0,6} {1}' -f $_,('abcdefghij'*(1+$_%7)); Start-Sleep -m 15}; 1..300000|%{'NARU-FPS-TEST {0} {0} {0} {0} {0} {0} {0} {0} {0} {0}' -f $_}"`
2. Within ~5 s run `build/perf/winhost-render2.sh 5` (argument = seconds since the console started). It takes
   the LOCK, sends no input, reconnects at 1920×1080 over UDP, runs ≤ 60 s:
   scroll phase off@120, auto@120, x2@120 + exactness, auto@60; flood phase (from 44 s) x2@120 + exactness,
   auto@120. Output: `build/perf/render/winhost2.txt` (compact), `winhost2-raw.txt`.
Expect: scroll pairs on the translation path (`T/M` = translated / model pairs, motion ≈ (0, −16…−20)),
flood pairs as "in-place change"; `UNEXPLAINED` (static px changed and not shifted content) = 0, `outside` = 0,
real-frame mismatches 0.

### 7m. On-glass run and the stuck-estimate fix (orchestrator, 2026-12-17 17:30 KST)
- §7l was run: results and numbers in `HANDOFF.md` §0f (`build/perf/render/winhost2.txt`). Exactness holds on the
  real host (UNEXPLAINED 0, outside 0, real-frame mismatches 0).
- Bug found on glass: off → auto on a 60 Hz display generated nothing for 16 s. The renderer makes a new
  interpolator when the mode leaves off; its first (cold, 59 ms) pair seeded `avgJob`; with that estimate the
  planned delay exceeded `maxRealFrameDelay`, every pair was dropped as unreachable (counted "busy"), no job ran,
  and the estimate never changed. Fix in `FrameInterpolator.swift`: `seedSamples` (first 3 samples clamped to half
  the source interval) and `noteUnreachableLocked()` (8 unreachable pairs in a row → forget the estimate, one
  level smaller, try again; retry distance doubles up to 240 while retries keep failing, back to 8 after 60
  planned pairs). After: 57.8 fps in the same sequence (`build/perf/render/interp-timing30.txt`).
