# Local patches to FreeRDP

Upstream base: **FreeRDP tag `3.34.2`** (commit `f7bb5b7`), the clone in `vendor/FreeRDP`.
All patches are plain `git diff` output (a free-text preamble before the first `diff --git` line
is ignored by `git apply`).

## How they are applied

`scripts/build-freerdp.sh` never modifies `vendor/FreeRDP`. It exports the committed tree of the
tag (`git archive 3.34.2`, so stray edits in vendor/FreeRDP's working tree are ignored) into
`<build dir>-src`, applies every `patches/NNNN-*.patch` (four digits) in name order with `git apply` (after a
`git apply --check`), and aborts with an error if any patch does not apply. Patches whose preamble
contains a line `Naru-Scope: test-server` are skipped (they are not part of the client engine).

Manual check that the set still applies to a pristine tree:

```sh
rm -rf /tmp/frdp && mkdir /tmp/frdp && git -C vendor/FreeRDP archive 3.34.2 | tar -x -C /tmp/frdp
git -C /tmp/frdp init -q && for p in patches/[0-9][0-9][0-9][0-9]-*.patch; do git -C /tmp/frdp apply --check "$p" && echo "ok $p"; done
```

## 0001-videotoolbox-hevc-decode.patch (client engine)

HEVC (H.265) decoding in FreeRDP's VideoToolbox backend, for the RDPGFX `HEVC420` / `HEVC444`
codecs (the `WITH_GFX_AZURE` extension, capsets 11.2+ / 11.5). Upstream 3.34.2 decodes HEVC only
with FFmpeg or Media Foundation; Naru builds without FFmpeg, so without this patch no HEVC is ever
negotiated.

- `libfreerdp/codec/h264_videotoolbox.m`: HEVC NAL classification (2-byte headers, VPS/SPS/PPS,
  IRAP), parameter-set parsing (VPS id, SPS id, `chroma_format_idc`, PPS -> SPS), format
  description via `CMVideoFormatDescriptionCreateFromHEVCParameterSets`, 4:2:0 output as planar
  `f420`/`y420`, 4:4:4 output as `444f`/`444v` with the CbCr plane de-interleaved into full-size
  planes (`h264->yuv444`). Samples are passed through unconverted (FreeRDP's own BT.709 full-range
  conversion is applied afterwards, as with FFmpeg). Support is decided once per process by
  decoding an embedded 64x64 IDR per chroma format. The H.264 decoder and the H.264 encoder are
  unchanged in behaviour (the H.264 NAL loop was restructured around a shared classifier).
- `libfreerdp/codec/hevc.c`: `freerdp_hevc_context_new(FALSE)` falls back to a 4:2:0-only context
  if 4:4:4 is unavailable (upstream creates every HEVC context with `hevc444 = TRUE`, so a decoder
  without 4:4:4 would otherwise lose 4:2:0 too).

Verification (details and numbers: `docs/handoff/hevc.md`): upstream `TestFreeRDPCodecH264`
passes including `testDecodeHEVC` / `testDecodeHEVC444` (skipped on unpatched 3.34.2); a
VTCompressionSession-based harness drives real HEVC streams through `freerdp_hevc_*` exactly as
`gdi/gfx.c` does (natural-content PSNR 47-49 dB at 640x360..4K, colour patches within 2 levels); edge cases, 2x3000 fuzzed
access units and odd surface sizes run clean under ASan/UBSan; H.264 decode output is bit-identical
to unpatched 3.34.2; end-to-end, a shadow server with a test HEVC encoder negotiated capset 11.5
with HEVC and the staged engine decoded it in hardware.

## 0003-connection-info-stats.patch (client engine)

Read-only accessors for the stats HUD (`FREERDP_HAVE_CONNECTION_INFO`): negotiated TLS version,
gateway transport kind, RDP-UDP version, multitransport tunnel byte counters
(`docs/handoff/engine.md`).

## 0004-client-decode-performance.patch (client engine, on top of 0001 + 0003)

Client graphics performance for full-screen H.264 (details, numbers: `docs/handoff/perf.md`).

- `libfreerdp/codec/yuv.c`: the decoder's YUV->RGB and AVC444 combine work is cut into bands of
  64 full-width rows (multiple of 16: same chroma/aux-block alignment as the whole rectangle) and
  run with `dispatch_apply_f` on Apple platforms (WinPR pool elsewhere); small batches run inline.
  Upstream queued one WinPR pool item per tile and the pool's single CountdownEvent lock
  serialised the graphics thread with the workers. Rectangles are processed one after another
  (bands of one rectangle in parallel): the NEON combine and 4:4:4 conversion write a few samples
  past an odd-sized rectangle's right edge, so upstream's concurrent rectangles raced
  (nondeterministic output for adjacent rectangles).
- `libfreerdp/codec/h264.c`: AVC444 with LC=0 combines both views, then converts the union of
  their rectangles once (upstream converted after each view). GPU hooks (below), the 4:4:4 planes
  are unmapped from the GPU before they are reallocated or freed.
- `libfreerdp/codec/h264_metal.m` / `.h` (new, compiled with `-fobjc-arc`): the post-decode work on
  the GPU. VideoToolbox outputs IOSurface-backed pictures (`h264_videotoolbox.m`, only when the GPU
  path is on); the IOSurfaces, the decoder's 4:4:4 planes and the destination surface are mapped
  as no-copy shared Metal buffers (cached per decoder context), and Metal compute kernels do the
  AVC444 luma/chroma recombination and YUV420/YUV444->BGRX (FreeRDP's integer BT.709 full-range
  maths and the AVC444 chroma filter, reproduced exactly: output is byte-identical to the CPU
  path). The surface stays in CPU memory, so every other codec, gdi and every reader of the
  framebuffer is unchanged. Switch: `FREERDP_H264_METAL=0` forces the CPU path, `=1` the GPU path;
  default on. Falls back to the CPU per call when Metal is missing or anything fails; HEVC 4:4:4
  stays on the CPU. `FREERDP_H264_METAL_STATS=1` logs GPU time / wait per decoder context.
- CMake: `h264_metal.m`, Metal / Foundation / IOSurface frameworks (the app links Metal and
  IOSurface; `Package.swift`, `scripts/bench/build-client.sh`).

## 0005-drive-redirection-macos.patch (client engine, independent of 0001-0004, 0006)

Drive (shared folder) redirection on macOS; found with a hand-written rdpdr test server
(`build/redir-tests/`, results and decisions: `docs/handoff/redirection.md`).

- `channels/drive/client/drive_file.c`:
  - names sent to the server are NFC (Finder stores NFD; Windows would show separate jamo);
    an exact-name directory query (how Windows checks a name exists) that WinPR's byte-wise
    matcher misses is retried against a normalisation/case-equivalent entry (CoreFoundation);
  - a rename that only changes case or normalisation (same inode) is done with rename();
    WinPR refused it because the "target" existed;
  - FileAllocationInformation no longer moves the end of file unless it shrinks below it
    (upstream treated it like FileEndOfFileInformation: files grew with zeros);
  - FileBasicInformation: attributes 0 = "no change" (upstream cleared read-only), times 0/-1/-2
    = no change, directory times set by path (directories have no handle), creation time set
    with setattrlist;
  - FILE_ATTRIBUTE_REPARSE_POINT is not reported for symlinks (they are followed);
  - delete-on-close / disposition of a directory removes it only when empty (upstream removed
    non-empty directories recursively); Finder metadata (.DS_Store, ._*) does not count;
    disposition fails early with ACCESS_DENIED when the parent is not writable; unlink errors
    are reported instead of a stale last error;
  - FILE_OPEN_IF on an existing file opens it (WinPR opened read-write: failed on read-only files);
  - a rejected ".." path reports ACCESS_DENIED instead of the stale last error (renames into
    ".." were rejected but answered with success);
  - the share path may exceed MAX_PATH (Korean paths reach 260 bytes quickly).
- `channels/drive/client/drive_main.c`: DR_CREATE_RSP.Information reflects created/opened/
  overwritten (Windows derives ERROR_ALREADY_EXISTS from it); the create AllocationSize hint no
  longer writes a byte at AllocationSize-1; volume information: file system "NTFS" instead of
  "FAT32" (Windows refused files > 4 GB), stable serial (statfs fsid; upstream used the free
  space), 512-byte sectors, 64-bit statfs sizes, purgeable space counted as free (as Finder),
  real case sensitivity and name length; share path limit PATH_MAX instead of MAX_PATH; on
  macOS `/drive:x,*` no longer shares "/" (GetLogicalDriveStrings).
- `channels/rdpdr/client/rdpdr_main.c` / `.h` (macOS hotplug): only local, browsable volumes under
  /Volumes are candidates (upstream shared every /Volumes entry, including the "Macintosh HD"
  symlink to "/" and network mounts, matched paths by prefix and treated rdpdr_load_drive()'s
  BOOL as an error code); `DynamicDrives` shares only volumes mounted after connecting; volume
  names are reduced to ASCII drive names; the FSEvents queue is drained before release.
- `channels/rdpsnd/client/mac/rdpsnd_mac.m` (audio output): reports full-scale volume
  (upstream had no GetVolume, so the Client Audio Formats PDU announced volume 0); reopens the
  output on the next wave after the default output device changed (AirPods connected, output
  switched in Control Center) or after the engine stopped itself (upstream then dropped all
  sound until the server reopened the stream).
- `channels/printer/client/cups/printer_cups.c`: printers CUPS only discovered on the network
  (other Macs' Bonjour-shared printers, `CUPS_PRINTER_DISCOVERED`) are not redirected unless one is
  the default, as mstsc redirects installed printers only.

## 0006-urbdrc-macos-libusb-dlopen.patch (client engine, independent of 0001-0005)

USB device redirection (MS-RDPEUSB, channel `urbdrc`, built with `WITH_URBDRC=ON` in
build-freerdp.sh). Only `channels/urbdrc/client/**`; inert when the channel is not built.
Details and measurements: `docs/handoff/usb.md`.

- `libusb/libusb_dl.c` + CMake option `URBDRC_LIBUSB_DLOPEN`: libusb is not linked; every libusb
  function urbdrc uses forwards to `libusb-1.0.0.dylib` dlopen()ed on first use
  (`@executable_path/../Frameworks/`, then `@executable_path/`; `$FREERDP_LIBUSB_PATH` overrides,
  ignored for set-id processes). Keeps LGPL libusb a separate, replaceable file.
- `urbdrc_main.c`: a backend that fails to load (no libusb) disables USB only. Upstream returned the
  error from the DVC plugin entry, which fails drdynvc and so every dynamic channel (graphics too).
- `libusb_udevman.c`: an `addr:` device that cannot be added is a warning (was fatal, same effect);
  idle event-poll timeout 500 us -> 100 ms, woken with `libusb_interrupt_event_handler` on shutdown.
- `libusb_udevice.c`:
  - (all platforms) device reference leak in `udev_get_device_handle` — on macOS libusb then
    refuses every later `libusb_init()` in the process (no USB in any later session); crash in
    `udev_free` when `udev_init` fails after opening the device (NULL `request_queue`).
  - (macOS) a device whose interfaces a macOS driver owns is captured with
    `libusb_detach_kernel_driver` (only succeeds as root / with `com.apple.vm.device-access`) or
    refused before it is announced to the server; captures are counted and undone exactly
    (libusb re-enumerates a device whenever its capture count reaches 0, also 0 -> -1); no
    auto-detach; a device macOS still drives is never reset (= re-enumerated, which would drop a
    mounted disk).

## 0002-sample-server-bind-address.patch (test server only — NOT in the engine)

`server/Sample/sfreerdp.c`: bind address from `$SFREERDP_BIND` (used by `scripts/test-server.sh`
to keep the sample server on 127.0.0.1). Marked `Naru-Scope: test-server`; the engine build skips
it (the engine is built with `WITH_SERVER=OFF`, so it would be dead code anyway). Note: this patch
is currently applied in the *working tree* of `vendor/FreeRDP` (by an older version of
build-freerdp.sh, and `build/freerdp-server` is built from that tree). The engine build is not
affected because it exports the committed tag.

## testbench/0001-shadow-headless-pattern.patch (test server only)

Applied by `scripts/test-gfx-server.sh` to its private copy `vendor/FreeRDP-udp`: turns the shadow
server's "Sample" subsystem into a synthetic test pattern and adds a low-latency switch to the
VideoToolbox H.264 encoder. Not part of the engine; not matched by `patches/NNNN-*.patch`.

## testbench/0002-videotoolbox-hevc-encoder.patch (test server only)

On top of 0001: a VideoToolbox HEVC Main 4:2:0 *encoder*, so a locally built shadow server
(`WITH_GFX_AZURE=ON`, `/gfx-hevc:i420`) can send RDPGFX HEVC for end-to-end tests. Marked
`Naru-Scope: test-server`; never part of the engine. How it was used: `docs/handoff/hevc.md`.

## Image scaling (no FreeRDP patch needed)

FreeRDP only advertises the RDPGFX 10.7+/11.x capsets (and therefore HEVC) when
`freerdp_image_scaling_supported()` is TRUE. With `WITH_SWSCALE=OFF` / `WITH_CAIRO=OFF` that needs a
scaler registered at run time with the public `freerdp_set_image_scaling_function()`. Naru does
that in `Sources/NaruEngine/naru_image_scale.c` (`naru_register_image_scaler()`, called from
`naru_global_init()`), so no patch is required.

## 0007-disp-monitor-count.patch (client engine)

Display Control client (`channels/disp/client/disp_main.c`): `NumMonitors` is clamped to the
server's `MaxNumMonitors` before the PDU header is built, so the header length matches the
monitors written (upstream computed it from the unclamped count: a layout above the limit went
out with an over-long header, which the FreeRDP server rejects). Layouts within the limit are
byte-identical. Naru's facade also fits layouts to the caps itself (keeping the primary and
contiguity), so Naru never triggers the bug; the patch is defence in depth. Staged build:
`build/xcframework-mm/FreeRDP.xcframework` (0001, 0003–0007). See docs/handoff/multimon.md §13.

## testbench/0003-shadow-multimon.patch (test server only)

Multi-monitor mode for the shadow pattern subsystem (`SHADOW_PATTERN_MULTIMON=1`): follows whole
client layouts (connection data + Display Control), bounding-box surface, per-monitor colours and
code rows, `SHADOW_DISP_MAX_MONITORS` / `SHADOW_DISP_AREA_FACTOR` caps overrides. On top of
testbench 0001 + 0002; launcher `build/multimon-tests/engine/mm-server.sh`.

## 0008-audiotoolbox-aac.patch (client engine, independent of 0001-0007)

Compressed sound without FFmpeg / fdk-aac / faad2: AAC-LC decode and encode with Apple's
AudioToolbox (`AudioConverter`) in FreeRDP's dsp layer. Details, measurements and the real-host
format list: `docs/handoff/audio.md`.

- `libfreerdp/codec/dsp_audiotoolbox.c/.h` (new), selected by the cmake option
  `WITH_AUDIOTOOLBOX_DSP` (`cmake/ConfigOptions.cmake`, default ON on Apple unless FFmpeg dsp or
  fdk-aac is used; `config.h.in`, `libfreerdp/codec/CMakeLists.txt` links AudioToolbox).
  Decoder: one raw access unit per wave (what Windows 11 sends; ADTS is recognised and split),
  AudioSpecificConfig from the format extra bytes (bare / HEAACWAVEINFO) or built from rate and
  channels; 16-bit interleaved PCM out at the negotiated rate/channels (the mac backend plays it
  unchanged); an undecodable unit resets the converter and becomes 1024 frames of silence (clock
  and server pacing unchanged). AAC-LC, 1–2 channels only. Encoder: any PCM rate (AudioToolbox
  resamples) after the dsp channel mix, raw units out, bit rate = nAvgBytesPerSec × 8 clamped to
  the encoder's range.
- `libfreerdp/codec/dsp.c` / `dsp.h`: supports/decode/encode/reset/free dispatch.
- `channels/rdpsnd/client/rdpsnd_main.c`: a server switch between formats that differ only in
  nAvgBytesPerSec (Windows offers AAC 192…16 kbit/s) keeps the device and decoder open; the
  "Opening device" line is INFO and shows rate/channels/bit rate.
- `channels/audin/client/audin_main.c`: AAC microphone data goes out one access unit (1024 frames)
  per Data PDU (raw units carry no length).

Tested: AudioToolbox round trip (`build/audio-tests/codec_test.c`: sines/sweep/speech-like/noise,
44.1/48 kHz, mono/stereo, ADTS, loss, corruption; also ASan/UBSan), local AAC shadow server
(`build/audio-tests/build-server.sh` + `extra/testbench-aac-server.patch`, test only), and the
real Windows 11 host: AAC 96 kbit/s negotiated and decoded. Staged build:
`build/xcframework-audio/FreeRDP.xcframework` (0001, 0003–0008).

## 0011-videotoolbox-colour-metadata.patch (client engine, on top of 0001 + 0004)

Colour description of H.264/HEVC streams and HDR / wide-gamut HEVC shown as accurate sRGB
(details, decision table, measurements, renderer spec: `docs/handoff/hdr.md` §3, §6).

- `libfreerdp/codec/h264_videotoolbox.m`: reads bit depth, range, primaries, transfer and matrix from the format description
  (SPS VUI) into `H264_CONTEXT.colour` and picks a path: every H.264 stream and every 8-bit SDR HEVC stream keeps the
  8-bit planes and FreeRDP's full-range BT.709 conversion (MS-RDPEGFX; the labels are not used: Windows mislabels HEVC 4:4:4);
  HEVC that says PQ / HLG, or 10-bit BT.2020 / P3, is decoded to 10-bit `x420`/`x444` (falls back to 8-bit if unavailable).
- `libfreerdp/codec/h264_colour.{c,h}` (new): CPU conversion of those pictures (Y'CbCr → EOTF → gamut to BT.709 → tone map,
  reference white 203 nits, knee 0.9, peak 1000 nits → sRGB, 4×4 ordered dither; tables + `dispatch_apply_f`); the HDR-plane
  output (PQ BT.2020 RGB10A2 + the SDR value per pixel) for an EDR presentation path.
- `libfreerdp/codec/h264_metal.{h,m}`: kernel `kHdr` (same arithmetic, own library without fast math; the integer kernels
  are untouched). `h264.c`: the HDR branch in `h26X_decompress` (only for those paths), options; `hevc.c`: wrappers.
- Public API (additive): `H264_CONTEXT_OPTION_COLOUR` / `_COLOUR_PATH` / `_HDR_OUTPUT` (+ `H264_COLOUR_*` macros,
  `H264_COLOUR_PATH`), `h264_context_convert_hdr`; `FREERDP_HEVC_CONTEXT_OPTION_COLOUR` / `_COLOUR_PATH` / `_HDR_OUTPUT`,
  `freerdp_hevc_context_convert_hdr`.

Verification (`build/hdr-tests/run-colour.sh`): SDR output bit-identical to the engine without 0011 (H.264 decbench streams
and 7 Windows-like HEVC variants, GPU and CPU path); HDR paths within 1 code of a float64 reference on both paths; ASan/UBSan
and `leaks` clean; real Windows host still AVC444v2 + hardware decode.


## 0014-progressive-rfx-tile-dispatch.patch (client engine, independent of the others)

Progressive / RemoteFX tile decode without WinPR's shared pool lock (same disease 0004 cured in yuv.c).
- `libfreerdp/codec/progressive.c`: tiles of a region run as one `dispatch_apply_f` batch on Apple
  (`progressive_run_tiles`; <= 4 tiles on the calling thread; WinPR pool elsewhere). A region that names
  the same surface tile twice runs in order (upstream raced on it).
- `libfreerdp/codec/rfx.c`: the parse loop only prepares tiles; `rfx_run_tiles` decodes them after it (Apple).
- `libfreerdp/codec/rfx_decode.c`: per-tile scratch buffers on the stack instead of the synchronised
  `BufferPool` (four lock round trips per tile — the next contention point).

Verification (docs/handoff/perf2.md §1): `scripts/bench/decbench/tilebench.c` — output bit-identical to the
unpatched engine (threaded and single-threaded) for Progressive and RFX, full-motion and small updates,
1080p/1440p/4K; ASan clean. Decode wall time per 1080p frame: Progressive 14.4 -> 4.5 ms, RFX 22.6 -> 5.4 ms.

## 0015-codec-decode-errors.patch (client engine, on top of 0001 + 0004 + 0011)

Video decode failures made visible (docs/handoff/codec-verification.md).
- `libfreerdp/gdi/gfx.c`, `include/freerdp/gdi/gdi.h`: every RDPGFX video command whose decode failed
  (AVC420, AVC444/v2, HEVC420/444, AV1, AV2 — the "ignoring update" paths) increments
  `rdpGdi.codecDecodeErrors` and records `lastDecodeErrorCodecId` (macro `FREERDP_GDI_HAVE_DECODE_ERRORS`).
  Behaviour otherwise unchanged. The facade (`naru_stats.c`) turns it into `naru_stats.codec_failures` /
  `codec_failures_run`, requests a refresh, and the window reconnects when a run does not end.
- `libfreerdp/codec/h264_videotoolbox.m`: `FREERDP_VT_DECODER=software|hardware` picks the VideoToolbox
  decoder specification (unset: NULL, Apple decides — unchanged). Test switch for the software path.

Verification: local HEVC server with client-side corruption (`NARU_TEST_CORRUPT_VIDEO`), real Windows host
(read-only), software path at 1080p/1440p/4112x2582; engine builds with and without AV1.

## 0016-av1-decoder.patch (client engine; inert unless built with WITH_GFX_AV1=ON)

`libfreerdp/codec/av1.c` (dav1d): 4 decoder threads on 8+ cores with `max_frame_delay` 1 (no added latency;
`FREERDP_AV1_THREADS` overrides), `frame_size_limit` = 2 x surface pixels (a sequence header claiming far more is
refused), `dav1d_flush()` after a failed temporal unit, no encoder YUV planes allocated in a decoder context
(41 MB per 4K surface). Verification (codec-verification.md, AV1): ASan/UBSan harness
`build/codec-tests/av1/` (quality 4:2:0/4:4:4 incl. odd sizes, 11000 fuzzed temporal units, oversize
sequence header), end-to-end against a local shadow server built with libaom, M1 Max decode times.

## 0017-avc444-pipelined-decode.patch (client engine, on top of 0001 + 0004 + 0011 + 0015)

4K decode cost. 60 Hz leaves 16.7 ms per frame; 4K AVC444v2 took 15-21 ms (p50) in the decoder thread.
- `h264_metal.m`: rectangles that overlap are found through a 64x64 cell index instead of comparing all pairs
  (2040 tiles at 4K: ~40 % of the decoder thread). Same batches, same output.
- `h264.c`, `h264_videotoolbox.m`: the second AVC444 view is submitted to VideoToolbox while the first is in work
  (`aheadData`), each into its own output. Not done when it carries parameter sets, needs another session or an
  IDR is due: those take the previous path. An unused ahead picture is waited for and dropped.

Verification (M1 Max): 54 decbench combinations (AVC420/444v1/444v2, 1080p/1440p/4K, 3 rectangle layouts, GPU/CPU)
bit-identical to the previous engine; truncated / corrupt first, second and both views under ASan+UBSan and TSan
clean, with the same failure and recovery counts as before. 4K AVC444v2 wall p50/p95 ms: full frame 15.1/21.1 ->
10.6/13.0, 64x64 tiles 20.6/21.7 -> 11.1/12.5.
