# HDR and colour accuracy in Naru: verdict, implementation, renderer spec

STATUS (2026-12-17 ~10:15 KST, renderer agent): **P2 presentation BUILT (§3.6) and verified offscreen (§6.7):
31/31 checks, SDR drawables before/after bit-identical; on-screen EDR check PENDING ON-SCREEN** — run
`build/hdr-tests/onscreen/run.sh` once the screen is unlocked (~25 s, small window; refuses while locked).
`HDRMode.presentationAvailable` is now `true` (the editor shows the `.edr` caption).

STATUS (2026-12-17 09:25 KST, colour-engine agent): **P1 DONE and the engine/facade/profile parts of P2–P4 DONE;
the renderer step (P2 presentation) is SPECIFIED (§3.3), not built.** Nothing in `Frameworks/` or `Sources/NaruSession/` was
touched. Measurements: §6. Open: §3.5, §5.

| Deliverable | Where | State |
|---|---|---|
| FreeRDP patch | `patches/0011-videotoolbox-colour-metadata.patch` (needs 0001 + 0004; applies after 0001–0010) | done |
| Staged engine | `build/xcframework-colour/FreeRDP.xcframework` (all 10 client patches via `scripts/build-freerdp.sh`, log `build/hdr-tests/staged-build.log`) | built, verified |
| Facade | `Sources/NaruEngine/naru_colour.c` / `naru_colour.h` (new), `NaruRDP.h` section "colour / HDR", marked hooks in `naru_stats.c` and `naru_session.c` | done; compiles against current and staged engine |
| Profile setting | `DisplaySettings.hdr` (`.auto` / `.off`), Advanced-tab picker, en/ko strings | done; not yet sent to sessions (renderer step) |
| Tests | `build/hdr-tests/run-colour.sh` (reruns everything), `colourtest.m`, `mk-colourtest.sh`; `run-colour.log`, `logs/` | PASS |
| Real Windows | `Tools/winhost/logs/colour-{staged,current}.log`, `Tools/winhost/colour-*.png` | done (§6.5) |
| Renderer spec | §3.3 | applied (§3.6) |
| Renderer (P2 presentation) | `MetalRenderer.swift`, `MetalDesktopView.swift`, `RDPSession.swift`, `SessionWindowController.swift` (§3.6) | done; offscreen verified (§6.7); on-screen pending |
| Renderer tests | `build/hdr-tests/present/run.sh` (offscreen), `build/hdr-tests/onscreen/run.sh` (on screen, pending) | PASS offscreen |

Also changed (shared, minimal): `scripts/build-freerdp.sh` applied only `patches/000*.patch`, so **0010 and later were silently
skipped by every engine build**; the glob is now `[0-9][0-9][0-9][0-9]-*.patch`. Engine working copy:
`/private/tmp/claude-501/s/773180564591/scratchpad/colour-src` (git: HEAD~1 = tag + 0001–0010, HEAD = 0011; `../colour/regen.sh`
rewrites the patch and checks the whole set against a pristine export). Scratch may be cleaned: the patch file is the source of truth.

Machine: M1 Max, macOS 27.0.1 (26A434).

| Display | Refresh | EDR potential | EDR at idle | Colour space |
|---|---|---|---|---|
| Built-in XDR | 120 Hz | 16.0 | 1.2 | "Color LCD", P3 |
| 27USD35 | 60 Hz | 1.0 | | |
| MSI MP273U | 60 Hz | 1.0 | | |

`maximumReferenceExtendedDynamicRangeColorComponentValue` is 0 on all three displays, because no reference preset is active (`hdr-tests/screens.log`).

Labels: **[DOC]** means a spec, official document or source file says so. **[MEAS]** means measured here. **[INF]** means inference.

---
## 1. Verdict: "HDR over RDP"

**The protocol**
- **No published RDP protocol carries HDR, a wide colour gamut, or more than 8 bits per channel.** [DOC]
- MS-RDPEGFX **v19.0 (2026-05-11)** is the latest revision, and no preview is pending. Its change log has no codec or colour changes. Its contents:
  - Capability sets: only 8.0, 8.1, 10.0 to 10.6 and 10.7 (§2.2.3.1–2.2.3.10).
  - Pixel formats: only `XRGB_8888` and `ARGB_8888` (§2.2.1.4, "32bpp").
  - Codec IDs: Uncompressed, CAVIDEO, ClearCodec, Progressive(V2), Planar, AVC420, Alpha, AVC444(v2) (§2.2.2.1).
  - The only colourimetry is "full-range BT.709" (§3.3.8.3, normative reference ITU-R BT.709-5).
  - A search for HDR, 10-bit, BT.2020, PQ, HLG or scRGB finds no signalling.
  - Sources: https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpegfx/82e6dd00-914d-4dcc-bd17-985e1268ffb7 and the revision page …/da5c75f9-cd99-450c-98c4-014a496942b0
- MS-RDPBCGR `TS_UD_CS_CORE`: `highColorDepth` goes up to 24 bpp, and `supportedColorDepths`/`RNS_UD_CS_WANT_32BPP_SESSION` up to 32 bpp, which is 8 bits each for A, R, G and B. There is no 30- or 48-bit option. [DOC] https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpbcgr/00f1da4a-ee9c-421a-852f-c19f92343d73
- MS-RDPEDISP `DISPLAYCONTROL_MONITOR_LAYOUT` has geometry, orientation and scale only. It has no colour, luminance or HDR fields. [DOC]

**HEVC and the 11.x capability sets**
- These are undocumented. FreeRDP reverse-engineered them:
  - PR #12871 "Azure undocumented stuff": `RDPGFX_CAPVERSION_111/112/113/115`, with the comment "Undocumented versions used by Azure".
  - PRs #14144/#14145: HEVC420 (0x0010) and HEVC444 (0x0012), and the flags `HEVC_ENABLE` (0x400) and `HEVC_I444` (0x2000).
  - PR #14526 (2026-12-09): HEVC420 negotiated with Windows 11 build 26300.
- None of these flags or codecs carries bit depth or colour space. [DOC: FreeRDP source and PRs]
- The bitstream itself could carry Main10 and PQ in its SPS/VUI, but no Windows source is known to send that. [INF]
- FreeRDP upstream's FFmpeg HEVC decoder explicitly rejects 10-bit ("10 bit surfaces) must not be passed on", `h264_ffmpeg.c`) and forces BT.709. [DOC]
- FreeRDP has no issue or PR about HDR, 10-bit or colour management. Nor do xrdp and gnome-remote-desktop; the latter only has issue #257 (an HDR host looks dim) and MR !421 (signal full-range BT.709). [DOC, absence]

**Microsoft products**
- AVD HEVC hardware acceleration is GA (June 2025). It requires:
  - Windows App or Remote Desktop **on Windows** only ("Other platforms and versions aren't supported");
  - an NVv3, NVadsA10 v5 or NCasT4_v3 host;
  - HEVC 4:2:0 (4:4:4 falls back to 4:2:0).
  - Source: https://learn.microsoft.com/en-us/azure/virtual-desktop/graphics-enable-gpu-acceleration [DOC]
- Windows 365 GPU SKUs: HEVC 4:2:0. [DOC]
- None of these pages, nor "Graphics encoding over RDP", the AVD/W365 "What's new" pages or the Windows App release notes for any platform, mentions HDR, 10-bit or high dynamic range. [DOC, absence] The claim that "AVD supports HDR" could not be verified. It is most likely a mix-up with Citrix. [INF]

**Windows hosts**
- Since IddCx 1.10, remote indirect display drivers can do HDR10 and wide colour gamut on FP16 surfaces. The documentation adds that "HDR metadata isn't provided to remote drivers" and that the client must supply colourimetry and SDR white level. https://learn.microsoft.com/en-us/windows-hardware/drivers/display/iddcx1.10-updates [DOC]
- This is how **Citrix HDX** ships real HDR: 10-bit HEVC 4:4:4, an NVIDIA or Intel VDA, and the **Windows-only** Workspace app. [DOC]
- Nothing documents Microsoft's own RDP stack using this path. No Microsoft page says whether HDR can be enabled inside an RDP session. One Microsoft Q&A anecdote says that a host whose physical monitor runs at 10-bit gives broken colours over RDP. [INF]
- The RDP session's desktop is composed and encoded as 8-bit BT.709 SDR, which is consistent with everything above. [INF]

**Other remote desktop products (for scale)**
- Moonlight/Sunshine do real HDR on macOS: HEVC Main10 with PQ, and since v6.2.0 the HDR metadata is used for tone mapping on macOS. This is not RDP. [DOC]
- Parsec: 10-bit is experimental and HDR is not supported. [DOC]
- Jump Desktop 10 *tone-maps* Windows HDR to SDR. [DOC]
- Amazon DCV, HP Anyware, Splashtop: no HDR. [DOC/INF]

**What a user sees today against a Windows 10/11 host:** an 8-bit BT.709 SDR desktop, with or without HDR enabled on the host monitor. No Mac RDP client, Microsoft's included, can show true HDR from a Windows desktop. Naru cannot either, because no server sends it. What Naru can and must do is show that SDR picture colour-correctly, which it already does (§4.2).

---

## 2. What Naru should ship, in order

1. **P0: colour correctness of the SDR stream. It is already correct; keep it correct in the GPU path.**
   - Today the session layer is `bgra8Unorm` with `CGColorSpace.sRGB` (`MetalDesktopView.swift:58-59`).
   - Measured on the P3 XDR panel (§4.2): tagging is what keeps sRGB red at P3 (234,51,35) instead of the oversaturated (255,0,0).
   - The renderer rewrite must keep a tagged colour space whatever format it moves to. Losing the tag is the one real regression risk.
   - The YCbCr→RGB maths in a GPU shader must match FreeRDP's: full-range BT.709, `prim_internal.h:229-267` (403/-48/-120/475 per 256).
2. **P1: detect HDR streams and render them as correct SDR (cheap insurance).**
   - This costs about 40 lines in the engine patch plus one HUD row.
   - Today a Main10 PQ/BT.2020 stream decodes and is shown **dim and washed out**. Measured: 100-nit white appears as RGB8 127, roughly 21 nits; sRGB red appears as (119,77,53), brown.
   - Fix by reading the VUI and either:
     - tone-mapping to SDR with `VTPixelTransferSession` on the CPU path (measured to work, 0.93 ms at 720p), or
     - letting the GPU path handle it.
3. **P2: true HDR passthrough via EDR, only in the GPU zero-copy path, gated on a server that sends Main10 PQ/HLG.**
   - Every piece is proven here: VUI propagation, 10-bit hardware decode, EDR layer, headroom tracking, SDR fallback, display moves.
   - No real server exists to exercise it. Build it when the GPU path lands, keep it behind the profile setting, and test it with the prototype stream or a modified test server.
4. **P3: do not ship SDR→HDR "enhancement" (inverse tone mapping).**
   - A remote desktop is mostly white UI and documents. Highlight expansion makes window backgrounds and text glare, while the true highlights that benefit (video and photos) are rare and already clipped at 8-bit.
   - Banding increases, because 8-bit steps are stretched over a larger range.
   - As far as I know, Windows' own Auto HDR is limited to DirectX 11/12 games for this reason. [INF, from memory, not re-verified]
   - It would be a gimmick with complaints attached. If ever wanted, a uniform "SDR brightness" gain is the only defensible variant, and macOS brightness already does that.
5. **10-bit SDR (less banding):** this comes for free with P1/P2 if a server ever sends Main10 with an SDR transfer. In the prototype, 10-bit decode keeps 702 distinct luma codes on a ramp versus 176 at 8-bit. No Windows host is known to send it. Do not advertise it.

---

**Status of this list (2026-12-17):** P0 done (renderer agent: sRGB tag kept, colorcheck). **P1 done** (patch 0011, §3.1, §6).
P2: engine + facade support done (HDR plane, §3.2), presentation specified (§3.3). P3: nothing built, by design. P4: profile
setting done (§3.4). 10-bit SDR: through the 8-bit convention path unless wide gamut (§3.1 table).

---

## 3. Implementation (what exists now) and the renderer spec

### 3.1 Engine: `patches/0011-videotoolbox-colour-metadata.patch`

Files: `libfreerdp/codec/h264_videotoolbox.m`, `h264.c`, `h264.h`, `hevc.c`, `h264_metal.{h,m}`, new `h264_colour.{c,h}`,
`CMakeLists.txt`, public `include/freerdp/codec/h264.h` / `hevc.h`.

**What the decoder reads.** In `videotoolbox_ensure_session`, after the format description exists (H.264 and HEVC),
`videotoolbox_describe()` reads CoreMedia's extensions (= the SPS VUI): `BitsPerComponent`, `FullRangeVideo`,
`ColorPrimaries`, `TransferFunction`, `YCbCrMatrix`, mapped to ITU-T H.273 code points with
`CV*GetIntegerCodePointForString`; chroma from the HEVC SPS parser of 0001 (H.264: 4:2:0). Absent = 2 (unspecified).
CoreMedia has no string for matrix 0: "primaries described, no matrix key" is reported as 0 (identity) — that is how a
Windows-style HEVC 4:4:4 stream (matrix 0) shows up [MEAS: `colourtest sdrhash` prints `matrix 0` for it].
Stored in `H264_CONTEXT.colour` (`H264_COLOUR`, internal) with the chosen path; logged at DEBUG
(`com.freerdp.codec`, "VideoToolbox HEVC colour: …").

**Accessors (public, additive).**
- `H264_CONTEXT_OPTION_COLOUR` (get): packed `matrix | transfer<<8 | primaries<<16 | (depth-8)<<24 | full<<28 | chroma<<29 | valid<<31`;
  macros `H264_COLOUR_MATRIX/TRANSFER/PRIMARIES/BIT_DEPTH/FULL_RANGE/CHROMA/VALID(v)`. 0 until a picture was decoded.
- `H264_CONTEXT_OPTION_COLOUR_PATH` (get): `H264_COLOUR_PATH_NONE / _RDP / _SDR_GAMUT / _HDR_TONEMAP`.
- `H264_CONTEXT_OPTION_HDR_OUTPUT` (set/get): keep the last decompress call's region rectangles for `h264_context_convert_hdr`.
- `h264_context_convert_hdr(h264, UINT32* dst, stride, dx, dy, dstW, dstH, const BYTE* sdr, sdrStep)`: the last picture's
  regions as `[PQ BT.2020 RGB10A2, SDR BGRX]` word pairs (§3.2). HEVC wrappers: `FREERDP_HEVC_CONTEXT_OPTION_COLOUR /
  _COLOUR_PATH / _HDR_OUTPUT`, `freerdp_hevc_context_convert_hdr`. Feature test for callers: `#if defined(H264_COLOUR_VALID)`.

**Decision table (mis-tagged or unusual streams).** Evidence: MS-RDPEGFX defines only full-range BT.709 8-bit (§1); the real
Windows 11 host labels its AVC444v2 stream correctly (8-bit, full range, BT.709/BT.709/BT.709, §6.5); Windows' HEVC 4:4:4 says
"video range, matrix 0" for full-range BT.709 Y'CbCr (hevc.md); gnome-remote-desktop shipped without a correct label until
MR !421 (§1). So labels on 8-bit SDR streams are not trustworthy and the protocol's own definition wins; a stream that goes to
the trouble of saying PQ / HLG, or 10-bit wide gamut, means it.

| Stream as signalled | Known sender | Path | Conversion |
|---|---|---|---|
| H.264 (AVC420 / AVC444 / AVC444v2), any VUI | Windows (real host: 8-bit 4:2:0 full, 1/1/1) | RDP | FreeRDP's integer full-range BT.709, VUI ignored; **bit-identical to before** |
| HEVC 8-bit, SDR transfer (1, 2, 6, 14, 15, …), any matrix / range flag / primaries | Windows HEVC 4:2:0 / 4:4:4 (vflag + matrix 0), test server | RDP | same; honouring the range flag would crush/clip Windows 4:4:4 |
| HEVC 8-bit labelled BT.601 matrix | none known | RDP | protocol says BT.709; treating it as 601 would shift every colour of a desktop that is BT.709 |
| HEVC 8-bit labelled BT.2020 (SDR) | none known | RDP | an 8-bit 2020 desktop is a mislabel; the desktop is sRGB |
| HEVC ≥ 10-bit, BT.709 / unspecified primaries, SDR transfer | none known | RDP | VideoToolbox hands 8-bit planes (rounded); same as 8-bit |
| HEVC ≥ 10-bit, primaries BT.2020 (9) or P3-D65 (12), SDR transfer | none known (synthetic only) | SDR_GAMUT | 10-bit decode, VUI honoured (matrix, range), the SDR transfer taken as the sRGB curve (greys unchanged), gamut → BT.709, clip, sRGB encode, dither |
| HEVC PQ (16) or HLG (18), any bit depth / chroma | none known over RDP (Moonlight / Citrix use other protocols) | HDR_TONEMAP | 10-bit decode, VUI honoured, EOTF, gamut → BT.709, tone map, sRGB encode, dither |
| …in the two HDR paths: matrix 0 (identity) or unspecified | Windows uses 0 for Y'CbCr | | BT.2020 NCL if primaries are BT.2020, else BT.709 (the data is Y'CbCr) |
| …matrix 10 (BT.2020 constant luminance) | none | | treated as NCL (approximation) |
| …the Mac cannot output 10-bit | (Intel, old) | falls back to RDP | warning logged; HDR then looks dim as before |

**Conversion (HDR paths).** Constants in `h264_colour.h`:
`H264_COLOUR_REFERENCE_WHITE_NITS 203` (BT.2408 graphics white = HLG 75 %), `H264_COLOUR_KNEE 0.9`, `H264_COLOUR_PEAK_NITS 1000`,
HLG `DISPLAY_NITS 1000`, `GAMMA 1.2`. Per pixel: Y'CbCr10 → R'G'B' (BT.2020/709/601 matrix, video or full range from the VUI)
→ EOTF (PQ: nits / 203; HLG: inverse OETF then the BT.2100 OOTF `1000 · Ys^0.2 · E / 203`; SDR: sRGB curve) → 3×3 to linear
BT.709 (from the primaries) → negatives clipped → tone map on max(R,G,B): identity up to 0.9, above it
`y = k + (1-k)·u(1+u/w²)/(1+u)`, `u = (m-k)/(1-k)`, `w = (1000/203 - k)/(1-k)` (extended Reinhard: slope 1 at the knee, 1.0 at
1000 nits, hue kept) → sRGB encode → 8 bits with a 4×4 ordered dither (`FREERDP_H264_COLOUR_DITHER=0` turns it off, tests only).
Result: content up to 183 nits is reproduced exactly; 203 nits (UI white of an HDR desktop) → linear 0.95 = sRGB 249;
≥ 1000 nits → 255. Not SDR→HDR boosting: an SDR stream never takes this path.
- CPU (`h264_colour.c`): tables (EOTF 4097 entries with interpolation, sRGB encode 65536 entries), bands of 32 rows over
  `dispatch_apply_f`. GPU (`h264_metal.m` kernel `kHdr`, its own library compiled without fast math; the integer kernels and
  their library are unchanged): the same arithmetic in float with the transfer functions computed directly. Either may be used
  per frame (GPU default; CPU on any GPU failure or `FREERDP_H264_METAL=0`), they agree to ≤ 1 code.
- `h26X_decompress`: the HDR branch comes before the existing 4:4:4 / Metal / CPU branches and is only taken for paths ≥ 2,
  so every RDP-path frame runs exactly the old code (one extra compare).

### 3.2 C facade (`Sources/NaruEngine/naru_colour.c`, `NaruRDP.h` section "colour / HDR")

```c
typedef enum { NARU_COLOUR_PATH_NONE, NARU_COLOUR_PATH_RDP, NARU_COLOUR_PATH_SDR_GAMUT, NARU_COLOUR_PATH_HDR_TONEMAP } naru_colour_path;
typedef struct { bool known; uint8_t bit_depth, chroma; bool full_range; uint8_t primaries, transfer, matrix; bool hdr;
                 naru_colour_path path; bool hdr_output; char summary[64]; } naru_colour_info;
bool naru_session_get_colour_info(naru_session*, naru_colour_info* out);            /* any thread */
typedef enum { NARU_HDR_AUTO = 0, NARU_HDR_OFF = 1 } naru_hdr_mode;
void naru_session_set_hdr_mode(naru_session*, naru_hdr_mode);                        /* any thread, default AUTO */
void naru_session_set_hdr_output(naru_session*, bool wanted);                        /* renderer: a view can show HDR */
typedef struct { const uint32_t* texels; uint32_t width, height, stride; uint64_t generation; naru_rect dirty; bool active; } naru_hdr_plane;
bool naru_session_lock_hdr_plane(naru_session*, naru_hdr_plane* out, bool clear_dirty);
void naru_session_unlock_hdr_plane(naru_session*);
```
- `summary` (HUD): "8-bit BT.709 SDR" (every Windows session), "10-bit BT.2020 SDR → sRGB" / "… SDR (wide gamut)",
  "10-bit BT.2020 PQ → SDR (tone-mapped)" / "10-bit BT.2020 PQ (HDR)" (the last forms while the HDR plane is produced).
- Hooks (marked `colour`): `naru_stats.c:37` include, `:303` `naru_colour_surface_command(s, gfx, cmd, rc)` in the RDPGFX
  SurfaceCommand wrapper after gdi decoded (reads COLOUR / COLOUR_PATH of the surface's H.264 or HEVC context: relaxed atomics),
  `:361` `naru_colour_channel_reset(s)` on a (re)connected RDPGFX channel; `naru_session.c:33` include, in `naru_session_free`
  (line ~1250 at 09:25) `naru_colour_session_free(s)`. State lives in a small session-keyed table inside naru_colour.c (no change to `naru_internal.h`).
- **HDR plane** (only with mode AUTO + `set_hdr_output(true)` + an HEVC stream on path ≥ 2): desktop-sized (= the
  `desktop_resized` framebuffer), two words per pixel (`MTLPixelFormatRG32Uint`): [0] PQ BT.2020 R'G'B' RGB10A2 (bits 30–31 = 3
  where written), [1] the BGRX the decoder wrote into the SDR surface at that pixel. Written on the GFX thread right after each
  HDR surface command (`freerdp_hevc_context_convert_hdr` at the surface's output origin, only the decoded regions), under the
  plane mutex; `dirty` = union of the commands' rectangles. Unscaled surface→output mappings only (a scaled one stays SDR).
  Freed (generation + 1) by mode OFF, `set_hdr_output(false)` or a channel reset; reallocated (zeroed) when the desktop size
  changes. The first HDR frame after enabling is not in the plane (the option takes effect with the next decode).
- Why the second word: anything else that later draws over the video (another codec, a solid fill, a cache blit, a window
  moved over it) changes the SDR framebuffer but not the plane; the renderer shows HDR only where the framebuffer still equals
  word [1]. No other GFX command needs hooking. A false positive needs a later SDR write of exactly the same 24 bits at a stale
  HDR pixel (then that pixel shows the old HDR value, visually the same colour).
- Cost: nothing for SDR sessions (one atomic store per video command). HDR + output: 8 B/px plane (66 MB at 4K) and a CPU
  conversion of the decoded regions per HDR frame (~1 ns/px per core, multi-threaded).

### 3.3 Renderer spec (P2/P3-display) — against `MetalRenderer.swift` / `MetalDesktopView.swift` as of 09:20

Everything below is Swift in `Sources/NaruSession/`; engine and facade parts exist and are tested (§6).

1. **Session wiring (`RDPSession`).** Before connecting: `naru_session_set_hdr_mode(h, profile.display.hdr == .off ? NARU_HDR_OFF : NARU_HDR_AUTO)`.
   In the HUD refresh (twice a second, where `naru_session_get_stats` is polled): `naru_session_get_colour_info` →
   HUD row "Colour: \(summary)" (hide while `!known`). Flip `DisplaySettings.HDRMode.presentationAvailable` to `true` in the same
   change (the profile editor caption then promises HDR on HDR displays).
2. **Per-view decision (`MetalDesktopView`).** `hdrCapable = window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1 > 1`,
   evaluated in `viewDidMoveToWindow` and on `NSWindow.didChangeScreenNotification` (never on
   `didChangeScreenParametersNotification`: 757 calls in 8 s, §4). `wantsHDR = hdrCapable && profile.display.hdr == .auto &&
   colour.path >= NARU_COLOUR_PATH_SDR_GAMUT`, with ~1 s hysteresis on the path (stream restarts must not flip the layer).
   Renderer-wide: `naru_session_set_hdr_output(h, anyViewWantsHDR)`.
3. **Layer configuration of a view in HDR mode.** `metalLayer.pixelFormat = .rgb10a2Unorm` (R in the low bits, the plane's
   layout; 32 bpp like today), `metalLayer.colorspace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)`,
   `metalLayer.wantsExtendedDynamicRangeContent = true`, `metalLayer.edrMetadata = .hdr10(minLuminance: 0.005, maxLuminance: 1000,
   opticalOutputScale: 203)` (203 nits = EDR 1.0, so SDR UI white in the PQ layer is as bright as Mac UI white). A second render
   pipeline state whose colour attachment is `.rgb10a2Unorm`. SDR mode = exactly today's `bgra8Unorm` + `sRGB` (P0 untouched).
   Switch only on (a) the hysteresis-filtered path change, (b) a screen change, (c) a profile change; changing `pixelFormat` /
   `colorspace` on a live layer is allowed (re-pick the pipeline).
4. **Plane textures, double-buffered with the slots.** `Slot` gains `hdrPlane: MTLTexture?` (`.rg32Uint`, shared storage, the
   region's size), allocated only while some view of the session is in HDR mode (`setHDRPresentation(true)` from the main thread,
   nil again on false → zero cost otherwise) plus `hdrStale` / `hdrStaleAll` like `stale` / `staleAll`. In `upload` (protocol
   thread), after the BGRA copy of `refresh[k]` into the back slot: `naru_session_lock_hdr_plane(h, &p, clear_dirty: true)`; if
   `p.width/height == target.width/height`, `replace(region:…)` the rectangles `refresh[k] ∪ hdrStale ∪ p.dirty` (clipped to the
   region, offset by `region.rect`) from `p.texels + y * p.stride + 2 * x` (bytesPerRow `p.stride * 4`) into `back.hdrPlane`;
   append `p.dirty` to the front slot's `hdrStale`; unlock. A size mismatch (resize race) skips the copy and marks the back slot
   `hdrStaleAll`. A plane `generation` jump (freed / reallocated) marks both slots `hdrStaleAll`. The renderer needs `h`
   (the session handle) for this; `RDPSession` already passes it to the renderer owner.
   The pending-desktop promotion rules are unchanged: a new desktop allocates its own plane textures, and the plane copy follows
   the same back-buffer/publish order, so HDR content becomes visible with the desktop it belongs to.
5. **Draw (HDR mode).** Same vertex stage and viewport/fit; fragment `naru_fragment_hdr` with texture 0 = the slot's BGRA
   texture, texture 1 = `slot.hdrPlane` (or a 1×1 zero texture when nil → everything takes the SDR branch and looks exactly like
   the SDR pipeline would). Per desktop texel the composite is the kernel verified in `colourtest.m` (`kCompositeSource`, `render`
   mode: HDR texels bit-exact, SDR texels within 1 PQ code of float64):
   ```metal
   // texel p of the region: HDR where the plane is valid and the SDR framebuffer still holds what the decoder wrote
   float3 composite(texture2d<float> sdr, texture2d<uint> hdr, uint2 p) {
     const float4 s = sdr.read(p); const uint2 h = hdr.read(p).rg;
     const uint bgrx = uint(rint(s.b*255)) | (uint(rint(s.g*255)) << 8) | (uint(rint(s.r*255)) << 16);
     if ((h.x >> 30) == 3u && (h.y & 0xFFFFFFu) == bgrx)
       return float3(h.x & 1023u, (h.x >> 10) & 1023u, (h.x >> 20) & 1023u) / 1023.0;   // PQ, BT.2020
     const float3 l = srgb_eotf(s.rgb);                                                  // sRGB → linear BT.709
     return pq_oetf(m709to2020 * l * 203.0);                                             // SDR white = 203 nits
   }
   ```
   With `exact || !smooth` read the nearest texel; otherwise do the bilinear filter by hand on the four neighbouring composited
   texels (in PQ space) — a hardware sampler cannot be used because the validity test needs integer texels. Output alpha 1.
6. **Interpolation.** Off while any view is in HDR mode: call the existing `renderer.setHighBitDepthStream(true)` (it already
   bypasses the interpolator and the HUD shows the reason); generated frames would only exist for the SDR framebuffer. With HDR
   mode off (SDR display, profile OFF) interpolation runs as today on the tone-mapped 8-bit framebuffer.
7. **Multi-monitor.** Each view decides by its own `window.screen`; an XDR view and an SDR view of one session coexist (the SDR
   view ignores the plane). Regions: the plane is in framebuffer coordinates like the gdi buffer, so region `k` copies
   `region.rect` of it. A window straddling two displays is composited by WindowServer (values above SDR are tone-mapped on the
   SDR side): acceptable.
8. **Fallbacks.** No plane (lock fails, OFF, plane freed) → SDR branch per pixel inside the PQ layer = the same picture as SDR.
   Display loses EDR (moved to SDR screen) → back to the SDR layer. Engine without patch 0011 → `known == false`, never HDR.
   `copyDisplayedImage` (tests) stays SDR (reads the BGRA slot).
9. **Tests for that step.** Extend the render harness: a view on the built-in XDR panel in HDR mode, plane fed by
   `colourtest`'s PQ stream through a fake session or the local test server with an HDR encoder (testbench idea in §3.5), drawable
   read back (`framebufferOnly = false`) and compared with the composite reference; and the P0 check (SDR mode still
   `bgra8Unorm` + sRGB).

### 3.4 Profile setting and UI (done)

- Model: `DisplaySettings.hdr: HDRMode = .auto` (`enum HDRMode: String { case auto, off }`, `HDRMode.presentationAvailable`
  static `false` until the renderer step), decoded with `(try? decodeIfPresent) ?? .auto` (missing or unknown value → auto;
  checked with a scratch decode test: missing → auto, "sparkly" → auto, "off" round-trips). No FreeRDP option
  (`ConnectionArguments` unchanged): it is applied with `naru_session_set_hdr_mode`.
- UI: Profile editor → Advanced, picker "HDR video" / "HDR 영상": "Automatic" / "Off (always SDR)", "자동" / "끔(항상 SDR)".
  Caption while `presentationAvailable == false`: "Matters only when the remote computer sends HDR video. Windows Remote Desktop
  currently sends standard dynamic range (SDR) only, and SDR is always shown in accurate colour. In this version both settings
  convert HDR video to accurate SDR." (ko: "원격 컴퓨터가 HDR 영상을 보낼 때만 적용됩니다. 현재 Windows 원격 데스크톱은 SDR 영상만
  보내며, SDR은 항상 정확한 색으로 표시됩니다. 이 버전에서는 두 설정 모두 HDR 영상을 정확한 SDR로 변환해 표시합니다.") After the
  renderer step the `.edr` caption: "… Automatic shows HDR video as HDR on displays that support it and as accurate SDR elsewhere;
  Off always converts it to SDR." Keys `field.hdr`, `hdr.auto`, `hdr.off`, `field.hdr.caption.sdrOnly`, `field.hdr.caption.edr`.

### 3.5 Still open
- ~~Renderer step (§3.3) and the session wiring of the mode / HUD row~~ — done (§3.6).
- On-screen confirmation on the XDR panel: `build/hdr-tests/onscreen/run.sh` (pending, screen locked).
- An end-to-end HDR source: give the test server's HEVC encoder (`patches/testbench/0002`) a Main10 PQ mode (10-bit source
  buffer, colour properties as `colourtest.m` `encode()` sets them, the shadow surface's sRGB mapped to PQ at 203 nits) — then the
  whole chain including the GFX surface mapping can be run locally.

### 3.6 Renderer step as implemented (2026-12-17)

Follows §3.3 with these decisions / deviations:
- **Session wiring** (`RDPSession`): `naru_session_set_hdr_mode` right after `naru_session_new` (profile `.off` →
  OFF). The colour path is watched on the protocol thread in `onFrame` (≤ every 250 ms, only while frames arrive:
  no idle cost) and reported as `rdpSession(_:hdrStream:)` (path ≥ SDR_GAMUT) — not from the HUD timer, which only
  runs while the HUD is shown. `setHDROutput(_:)` / `colourInfo()` on the main thread. The renderer gets the engine
  handle with every `upload(…, hdrSession:)`.
- **Hysteresis** (`SessionWindowController`): HDR stream on at once, off after 1 s without it; a new engine session
  (reconnect, display-mode switch) starts that 1-s countdown, cancelled by its first HDR report.
  `hdrAllowed = hdrStream && profile.display.hdr == .auto` is pushed to every view (monitor windows too).
- **Per view** (`MetalDesktopView.updateHDR`): `hdrActive = hdrAllowed && screen potential EDR > 1`, evaluated in
  `viewDidMoveToWindow`, on `NSWindow.didChangeScreenNotification` and when `hdrAllowed` changes (never on
  didChangeScreenParameters). HDR layer = `.rgb10a2Unorm` + `itur_2100_PQ` + `wantsExtendedDynamicRangeContent` +
  `CAEDRMetadata.hdr10(0.005, 1000, opticalOutputScale: 203)`; SDR = exactly the old `bgra8Unorm` + sRGB. The view
  tells the renderer (`setHDRView`) and the controller (`desktopViewHDRChanged` → `naru_session_set_hdr_output(any)`).
  `draw` picks the pipeline from the layer's pixel format, so a layer switch never needs a renderer flag in step.
- **Plane copies** (`MetalRenderer`): `Slot.hdrPlane` (`.rg32Uint`, region-sized, shared) allocated lazily in
  `upload` while any view presents HDR **and** the engine has a plane; freed by the last HDR view leaving
  (`setHDRView(false)`, under each desktop's `writeLock`). Copied in `upload` after the BGRA copy, into the same back
  buffer, published with it: the plane's dirty rectangle ∪ what that buffer missed (`hdrStale`), or everything after a
  new plane (identity = base address + size) / new texture / size race. **Deviation:** the SDR `refresh[k]`
  rectangles are not copied — the plane only changes where its dirty rectangle says (or on reallocation), and the
  composite test against word [1] handles everything SDR drew. `hdrValid` per slot: a draw binds the plane only when
  it belongs to the current plane, else a 1×1 zero texture (every texel takes the SDR branch). Pending-desktop rules
  untouched: a new desktop starts without plane copies, gets them from its own uploads, and is promoted exactly as
  before.
- **Shader**: separate library compiled without fast math (`mathMode = .safe` / `fastMathEnabled = false`);
  `naru_fragment_hdr` = the verified composite + nearest (exact or smoothing off) or bilinear on four composited
  texels (clamped at the texture edge like the SDR sampler). SDR white = `MetalRenderer.hdrReferenceWhiteNits` 203.
- **Interpolation**: off while any view presents HDR (renderer-internal: `hdrViews` non-empty blocks the
  interpolator like `highBitDepthStream`; HUD "off (10-bit / HDR stream)"); back as before when HDR ends.
- **HUD** (`colourHUDRows`): "Colour: <engine summary>" (hidden until a picture was decoded) and "HDR display:
  on | off (profile: always SDR) | off (SDR stream) | off (display has no EDR headroom)", per view joined by " · ".
- **Known behaviour**: when HDR is turned back on (window back on the XDR panel, after the engine plane was freed),
  the picture is the SDR one in the PQ layer until the next decoded frames refill the plane (the engine converts on
  decode only). The plane copy holds the engine plane lock, so the GFX thread waits during a full copy (a 4K
  transition ≈ 66 MB once). Not done: the hysteresis does not filter a path flapping faster than 1 s more cleverly.

---

## 4. Prototype results (all [MEAS]; `build/hdr-tests/`, build with `sh build/hdr-tests/build.sh <outdir>`)

### 4.1 `hdrproto`: 10-bit PQ round trip, EDR presentation and readback (`run1.log`, `run-linear.log`, `run-pq.log`)

**Source.** 1280×720 BT.2020/PQ Y'CbCr 4:2:0 10-bit video range, containing:
- grey patches at 0/1/10/100/203/400/1000/2000/4000/10000 nits;
- BT.2020, P3 and sRGB primaries at 100 nits;
- 1000-nit BT.2020 red and yellow;
- a PQ ramp from 0 to about 1500 nits;
- an sRGB ramp mapped to 0–203 nits.

**Encode, VUI and decode**
- VT hardware HEVC **Main10**. Colour properties BT.2020 / ST 2084 / BT.2020. 3 frames (2104/184/184 bytes).
- The format description rebuilt from raw VPS/SPS/PPS, exactly as 0001 does it, carries `ColorPrimaries=ITU_R_2020, TransferFunction=SMPTE_ST_2084_PQ, YCbCrMatrix=ITU_R_2020, BitsPerComponent=10, FullRangeVideo=0`. The VUI is therefore available to 0001 today and is simply ignored.
- Hardware decode to `'x420'`: about 1.2–2.6 ms per frame. The output buffer carries the same three colour attachments. **The maximum code error at 20 patch centres is 0** (10-bit codes).

**What Naru shows today** (0001's 8-bit planar output plus FreeRDP's BT.709 full-range integer maths, shown in an sRGB layer):

| Intended | Shown | Roughly |
|---|---|---|
| 100-nit white | RGB 127 | 21 nits at a 100-nit SDR white |
| 203-nit white | 143 | 27 nits |
| 1000-nit white | 180 | |
| 10000-nit white | 235 | |
| 0 nits (black) | 16 | raised blacks |
| sRGB red | (119,77,53) | |
| BT.2020 green | (7,123,14) | |

The picture is dim, flat and desaturated, which is the classic "HDR shown as SDR" look. Banding: the PQ ramp has **702** distinct luma codes in the 10-bit decode versus **176** in the 8-bit decode.

**SDR fallback with `VTPixelTransferSession`** (x420 PQ → 32BGRA BT.709): it works.

| Input | Output |
|---|---|
| 1 nit | 28 |
| 10 nits | 73 |
| 100 nits | 190 |
| 203 nits | 231 |
| 400 nits | 250 |
| ≥ 1000 nits | 255 |
| BT.2020 red at 100 nits | (236,0,0) |

Cost: 0.93 ms per 720p frame (the first call takes 102 ms for setup).

**GPU conversion** (Metal compute: Y'CbCr10 → PQ EOTF → BT.2020→P3 → / 203 nits → shoulder to headroom → `rgba16Float`, read back): 0.05–0.09 ms per 720p frame. Maximum relative error on patches below the knee: **0.85 %**.

| Headroom | Patch | Output | Expected |
|---|---|---|---|
| 16 | 1000 nits | 4.945 | 4.926 |
| 16 | 10000 nits | 15.99 | rolled off, < 16 |
| 4 | 1000 nits | 3.855 | |
| 4 | ≥ 2000 nits | ≈ 4.0 | |
| 1 (SDR fallback) | 203 nits | 0.927 | knee at 0.8: tune it, e.g. BT.2390 EETF |
| 1 (SDR fallback) | ≥ 400 nits | 1.0 | |

Colour patches stay accurate, e.g. BT.2020 red at 100 nits gives linear P3 (0.667, -0.032, 0.001) against an expected (0.662, -0.032, 0.001).

**Presentation, linear mode** (test window, `rgba16Float` + `extendedLinearDisplayP3`, `wantsExtendedDynamicRangeContent`, tone-mapped per frame to the live headroom, drawable read back before display at the 1000-nit patch):

| Display | Time | Headroom | Drawable value |
|---|---|---|---|
| Built-in XDR | 0.1 s | 1.20 | 1.199 |
| Built-in XDR | 0.6 s | 2.27 | 2.262 |
| Built-in XDR | 1.1 s | 4.33 | 4.102 |
| Built-in XDR | 1.6 s | 5.82 | 4.844 |
| Built-in XDR | 3.7 s | 5.36 | 4.688 |
| External SDR (27USD35) | all | 1.000 | 1.000 |

- On the built-in display the system grants headroom over about 1.5 s, and the grant then decays slowly. The potential headroom is 16; the granted headroom is about 5.8 at the current brightness.
- On the external SDR display the fallback engaged on the first frame after the move.
- 240 frames were presented and 1 window screen-change was delivered.

**Presentation, PQ mode** (`bgr`-style passthrough: `rgba16Float` + `itur_2100_PQ` + `CAEDRMetadata.hdr10(0.005, 1000, 100)`):
- The drawable holds PQ code 0.752 for the 1000-nit patch (correct: PQ(1000) = 0.7518), and the compositor does the tone mapping.
- The headroom stayed at 4.71 throughout, with no screen-parameter notification storm.
- What the compositor produces after tone mapping cannot be read back. Screenshots are SDR (`shot-*.png`, for eyes only).

### 4.2 `srgbproto`: sRGB tagging on the P3 panel (`run-srgb.log`)

Swatches are sent as sRGB 8-bit in a `bgra8Unorm` layer. Each window is captured with `screencapture -l` and converted to Display P3.

| Display and layer | sRGB red (255,0,0) on screen | Other swatches | Verdict |
|---|---|---|---|
| Built-in P3, **tagged sRGB** (Naru today) | P3 **(234,51,35)** | green → (117,251,76), orange → (239,135,51) | the exact colorimetric conversion: correct |
| Built-in P3, **untagged** | P3 **(255,0,0)** | green (0,255,0) | the sRGB values are reinterpreted as P3 primaries: oversaturated reds, greens and oranges |
| External SDR, tagged | sRGB (255,1,1) | grey 128 → 128 | correct |
| External SDR, untagged | | grey 128 → **139**, orange (255,128,0) → (255,139,2) | the display profile's tone curve is applied raw: lighter mid-tones |

Conclusion: the current sRGB tag is necessary and sufficient for SDR colour correctness on wide-gamut and calibrated displays. The GPU-path rewrite must keep it.

### 4.3 `interp_probe` (`interp_probe.log`)
- `VTLowLatencyFrameInterpolation` is supported. Its `frameSupportedPixelFormats` is `'420v'` only, for 1080p ×2 and for ×2 with super-resolution.
- `VTFrameRateConversion` is supported. Its `frameSupportedPixelFormats` is `'RGhA'` only.

---

## 5. Risks and what cannot be verified here

- **No HDR-capable RDP server exists to test against.** Whether any Windows/AVD build ever sends Main10 or PQ in the 11.x HEVC path is unknown. If it does, it may signal the content differently:
  - for example, scRGB with a private VUI;
  - or video range with full-range samples, as hevc.md found Windows does for 4:4:4;
  - or HDR metadata via SEI only.
  The P1/P2 code keys off the SPS VUI, which is the most likely carrier, but that is unverified.
- **Windows' SDR white level** in an HDR session is not transmitted. 203 nits is a guess, and UI brightness may differ from the host's.
- **Mixed HDR video and SDR UI surfaces in one GFX frame:** the composition order and the PQ encoding of the SDR surfaces are designed but not prototyped.
- **The compositor's tone mapping** in the PQ-layer path cannot be measured numerically; only the pre-display values can. Visual QA on the XDR panel is needed.
- **`VTPixelTransferSession` on 4K 4:4:4 10-bit:** only 720p 4:2:0 was measured. Its tone curve is Apple's, not configurable, and clips at about 400 nits for SDR.
- **`bgr10a2Unorm` + `itur_2100_PQ`** was not run. The prototype used `rgba16Float` for both modes; it is expected to behave identically [INF].
- **Intel Macs / Macs without 10-bit HEVC decode:** not tested. Fall back to the 8-bit + transfer-session path when decode to `'x420'` fails.
- **Multi-monitor sessions** (one window per Mac display) were reasoned about, not tested. Naru has no multi-monitor profile option yet. The single-window move XDR→SDR was tested.
- **The screen-parameter notification storm** (757 in about 8 s) appeared while another app's or our own EDR headroom animated. Never hang expensive work on it.

**Added with the implementation (2026-12-17):**
- **The HDR paths are tested only with synthetic streams** (VideoToolbox-encoded here). No RDP server is known to send PQ/HLG or
  10-bit wide-gamut video; how a future Windows/AVD HDR stream would be labelled is unknown. If it keeps Windows' 4:4:4 habit
  (video-range flag on full-range samples), the HDR path, which honours the flag, would show crushed blacks / clipped whites;
  the fix would be one line in `h264_colour_params` once a real stream is seen.
- Tone curve and reference white are design choices (203 nits → sRGB 249, roll-off to 1000 nits), not measured against a
  Windows HDR desktop. HDR10 static metadata (MaxCLL, mastering display) is not read; peak is fixed at 1000 nits.
- Constant-luminance BT.2020 (matrix 10) is decoded as NCL; DCI-P3 (primaries 11) and other rare primaries are treated as BT.709.
- Main 4:4:4 10 could not be encoded here; the 10-bit 4:4:4 path ran on VideoToolbox-widened 8-bit 4:4:4.
- The renderer step is built (§3.6) and verified up to the presented drawable (§6.7); what the compositor makes of the PQ
  layer on the XDR panel (headroom grant, tone mapping, looks) is pending on-screen (`build/hdr-tests/onscreen/run.sh`).
- The profile setting is sent to sessions (`naru_session_set_hdr_mode` at start).

---

## 6. Implementation measurements (all [MEAS], M1 Max; `build/hdr-tests/run-colour.sh`, logs in `build/hdr-tests/logs/`, `run-colour.log`)

Streams: made with VideoToolbox in `colourtest.m` (HEVC Main / Main10 / Main 4:4:4), decoded through
`freerdp_hevc_context_new/_reset/_decompress` exactly as `gdi_SurfaceCommand_HEVC` does; post-decode path by
`FREERDP_H264_METAL=1|0`. HDR content = the 20 `hdrproto` patches (linear BT.2020 nits), a PQ signal ramp (0–1500 nits), an
sRGB ramp mapped to 0–203 nits; wide-gamut SDR content = 20 desktop sRGB colours. Reference = independent float64 code in
`colourtest.m` (matrices from the primaries' xy, PQ/HLG from BT.2100, the §3.1 tone curve), applied to the same decoded 10-bit
samples (own VideoToolbox decode of the same bytes).

### 6.1 SDR stays bit-identical
- HEVC 8-bit, 7 variants (4:2:0 full, 4:2:0 video flag = Windows, 4:4:4 full, 4:4:4 Windows (video flag + matrix 0),
  tagged BT.601, tagged BT.2020 8-bit, untagged), 10 frames, odd rectangles every other frame: current engine (`Frameworks/`)
  vs staged, GPU and CPU path, 1280×720 and 1920×1080: **identical hashes** (BGR, and all 4 bytes). All take the RDP path.
  (An earlier mismatch was the VideoToolbox *encoder* producing different bytes per run; the A/B now decodes one saved stream.)
- H.264 (decbench streams from FreeRDP's encoder): AVC420 / AVC444v1 / AVC444v2, 1920×1080 and 3840×2160, three rectangle
  layouts, GPU and CPU: current vs staged **all-frames hashes identical** (36/36).
- Side observation (pre-existing, harmless): for BGRX the CPU path leaves the X byte 0, the GPU path writes 0xFF.

### 6.2 HDR → SDR accuracy (1280×720, staged engine)
| Stream | path | max code diff vs float64 (dither off) CPU / GPU | samples ≠ | patch dE00 worst (dither on) | HDR plane max diff |
|---|---|---|---|---|---|
| PQ BT.2020 10-bit 4:2:0 | 3 | 1 / 1 | 0.24 % / 0.08 % | 0.17 | 1 PQ code |
| HLG BT.2020 10-bit 4:2:0 | 3 | 1 / 1 | 0.26 % / 0.16 % | 0.12 | 0 |
| SDR BT.2020 10-bit 4:2:0 | 2 | 1 / 1 | 0.16 % / 0.07 % | 0.13 | 0 |
| PQ BT.2020 8-bit 4:2:0 | 3 | 1 / 0 | 0.35 % / 0 % | 1.00 (yellow 1000: 8-bit source quantisation) | 0 |
| PQ BT.2020 8-bit 4:4:4 (→ 10-bit 4:4:4 decode path) | 3 | 1 / 0 | 0.35 % / 0 % | 1.00 | 0 |
Per-pixel dE00 against the reference ≤ 0.20 (PQ/HLG), ≤ 0.84 (SDR wide gamut, a dark saturated edge pixel). Patch values
(PQ, dither on, intended → shown sRGB): grey 1 nit 15.4 → 15.2, 10 → 62.9 (62.7), 100 → 186.2 (186.3), 203 → 249.4 (249.3),
≥ 1000 → 255; BT.2020 red 100 nits (233.4,0,0) → (234.1,0,0); sRGB red 100 nits (186.3,0,0) → (186.8,0,0.4).
**Before (current engine, same PQ stream): worst patch dE00 27.1** (grey 203 nits shown as 143, 100 nits as 127, sRGB red as
(119,77,53)).
Banding on the PQ ramp (8×8 low-pass error vs the unrounded reference, green): dither off rms 0.16 / max 0.47 codes →
**dither on rms 0.025 / max 0.09** (HLG 0.15/0.48 → 0.05/0.21): the ordered dither visibly helps, kept on.
VideoToolbox cannot encode Main 4:4:4 10 here; the 10-bit 4:4:4 decode/convert path is exercised by an 8-bit 4:4:4 PQ stream
(VideoToolbox widens it to `x444`).

### 6.3 Renderer composite (offscreen, `colourtest render`)
The §3.3 composite kernel on the decoded PQ frame + its HDR plane, right half of the SDR framebuffer overwritten afterwards:
HDR texels **bit-exact** (0 PQ-code diff, 460 800 px); overwritten SDR texels re-encoded to PQ within **1 PQ code** of float64;
SDR white → PQ 594 (203 nits).

### 6.4 Cost
| decode + post-decode, p50 ms/frame (40 frames) | 1920×1080 GPU | 1920×1080 CPU | 3840×2160 GPU | 3840×2160 CPU |
|---|---|---|---|---|
| HEVC PQ 10-bit 4:2:0 (new path) | 1.82 | 3.34 | 4.49 | 11.95 |
| HEVC SDR 4:2:0 / 4:4:4 (unchanged path; noisy synthetic content) | 3.17 / 5.10 | 2.86 / 5.08 | 9.36 / 16.70 | 9.05 / 15.91 |
H.264 SDR before → after (decbench wall p50 / process CPU ms, layout full frame; machine shared with other agents):
1080p AVC420 GPU 1.97/0.80 → 1.75/0.62, AVC444v2 GPU 5.00/1.73 → 4.11/1.37, AVC420 CPU 1.57/1.25 → 1.58/1.26, AVC444v2 CPU
4.19/2.72 → 4.14/2.74 (re-run; first run 3.82 → 4.57 was noise); 4K AVC420 GPU 5.03 → 5.00, AVC444v2 GPU 12.66 → 11.73,
AVC420 CPU 4.66 → 4.64, AVC444v2 CPU 12.61 → 12.17. **No measurable change** (the SDR code path gained one compare).

### 6.5 Real Windows host (read-only, one short session per engine, no input; `Tools/winhost/logs/colour-*.log`)
- Staged engine: NLA + TLS 1.3, RDPGFX 10.7, **H.264 AVC444v2, hardware decode**, UDP; 70 frames in 4.2 s.
- **What Windows 11 (build 26300) signals in its AVC444v2 stream** (SPS VUI via CoreMedia, `WLOG_FILTER=com.freerdp.codec:DEBUG`):
  8-bit, 4:2:0, **video_full_range_flag = 1, colour_primaries = 1, transfer = 1, matrix = 1 (BT.709)** — correctly labelled,
  path RDP. (The HEVC lines in that log are the decoder's own embedded probe pictures; this host offers no HEVC.)
- Screenshots `Tools/winhost/colour-current.png` / `colour-staged.png` (two sessions, a minute apart): pure white (255,255,255)
  dominates both (1.346 M vs 1.345 M px), 82 % of all pixels identical; the rest differ by 1–7 levels in noisy areas (acrylic
  taskbar, anti-aliasing) — the server's lossy encoder in two different sessions, not the client (the engines are proven
  identical on identical bytes, §6.1). Taskbar dominant colours (244–246, 238–239, 228–232) in both.

### 6.6 Robustness
ASan + UBSan (instrumented engine build, both paths): hdr, sdrhash, edge (odd rectangles incl. 1×1 at the corner, HDR plane
with negative / out-of-range offsets and a destination smaller than the picture), render — clean. `leaks --atExit`, 20
create/decode/convert/free cycles of SDR, Windows-4:4:4, PQ and HLG contexts, both paths: **0 leaks**. Facade
(`colourtest facade`, naru_colour.c linked, fake RDPGFX surface at output origin (16,8) of a larger desktop): plane placed and
sized correctly, 0 bad texels, untouched outside the surface, freed by mode OFF; summaries as in §3.2.

### 6.7 Renderer presentation (offscreen; `build/hdr-tests/present/run.sh`, log `present/hdrpresent.log`)
Chain: `colourtest dump` (VideoToolbox-encoded 1280×720 streams, 3 frames, + float64 reference R'G'B' PQ codes from
colourtest's own decode) → `HDRFeed` (engine `freerdp_hevc_decompress` exactly as gdi, surface copied 1:1 to a
1312×736 desktop at (16,8), facade `naru_colour_surface_command` on a fake session = the real plane) → the real
`MetalRenderer.setFramebuffer/upload(hdrSession:)` → real `MetalDesktopView`s in hidden windows (screen locked) →
drawables read back (`drawableHook`). **31/31 PASS.**
| Check | PQ 10-bit | HLG 10-bit | SDR BT.2020 10-bit (path 2) |
|---|---|---|---|
| layer rgb10a2Unorm + ITU-R 2100 PQ + EDR + HDR10 metadata; engine summary | "10-bit BT.2020 PQ (HDR)" | "… HLG (HDR)" | "… SDR (wide gamut)" |
| every video pixel vs float64 | max 1 PQ code, 0.137 % ≠ | 0 | 0 |
| 20 patches (interior means): worst code error / ΔE ITP | 0.50 / 0.60 (yellow 1000) | 0.49 / 0.33 | 0.49 / 0.57 |
| SDR desktop around the video → PQ (white 203 nits) | max 1 code | 1 | 1 |
| back to SDR without new frames: bgra8Unorm + sRGB, drawable = framebuffer byte for byte | yes | yes | yes |
PQ stream only (extended): SDR "window" drawn over the HDR video afterwards → window ≤ 1 code vs SDR→PQ, video around
it ≤ 1 vs float64; scaled view 984×552 (bilinear on composited texels) ≤ 0.51 code vs a float reference; two views on one
renderer, the second on an "SDR display" (`hdrCapableOverrideForTest = false`): HDR view unchanged, SDR view = the
tone-mapped framebuffer byte for byte; interpolation reason "off (10-bit / HDR stream)"; idle → display link paused;
plane textures 2 while HDR, 0 after (Metal allocation 51.5 → 39.5 MB); re-enable → first drawable = SDR picture in PQ
(≤ 1 code, no black frame), HDR again after the next frames (≤ 1); profile OFF → no plane, view SDR, HUD
"10-bit BT.2020 PQ → SDR (tone-mapped)". Grey 203 nits → PQ 594 (= SDR white), 1000 → 770, 10000 → 1023.
**SDR unchanged:** `SDRCheck` (deterministic 1600×1000 desktop: 1:1, 0.6× smooth / nearest, 1.25× smooth, letterboxed)
built against the renderer before this step (`present/baseline-src/`) and after: **all drawable hashes identical**, 1:1
drawable == framebuffer, layer bgra8Unorm + sRGB (`present/sdrcheck-{base,new}.log`). `scripts/bench/decbench/colorcheck.sh`:
PASS (engine unchanged; `present/colorcheck.log`). Multi-monitor e2e on the local server after the change: `windowed` 22/22,
`all` 29/29; with H.264 (`--codec all`) the HUD shows "Colour 8-bit BT.709 SDR · HDR display off (SDR stream)" (that run's
exact-pixel checks fail by design: the harness's pixel-exact checks assume the lossless progressive codec).
Leaks: `leaks --atExit` HDRPresent 416 leaks / 26 KB, none in Naru code (the AppKit baseline, cf. multimon §14.6);
SDRCheck base and new identical.
**Pending on-screen** (`build/hdr-tests/onscreen/run.sh`, ~25 s, refuses while locked; small window, bright patch area
≈ 336×94 pt): EDR headroom actually granted on the XDR panel, drawables reach the display, presented drawable vs
reference, move to the SDR display → sRGB layer and back, 8-s visual hold.


### On-screen run passed (orchestrator, 2026-12-17 17:16 KST)
`build/hdr-tests/onscreen/run.sh` on the built-in XDR panel: 6/6 (EDR headroom 4.98 granted, presented drawable
within 1 PQ code of the float64 reference, SDR layer on the external display, HDR again when moved back).
`HDRMode.presentationAvailable` is now `true`. Still only synthetic streams: no RDP server sends HDR.
