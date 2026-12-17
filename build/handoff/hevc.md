# Handoff: HEVC decode (VideoToolbox) + staged engine

`R` = project root (path has a space: always quote). Space-free symlinks used by the build dirs and
scripts: `/private/tmp/claude-501/s/773180564591/scratchpad/R` and
`/private/tmp/claude-501/s/040464070820/scratchpad/R` (scratch may be cleaned: `ln -sfn "$R" <dir>/R`).

## Status

| Item | State |
|---|---|
| `patches/0001-videotoolbox-hevc-decode.patch` | DONE, applies cleanly to a pristine 3.34.2 export (`git apply --check`), = `git -C vendor/FreeRDP-hevc diff` |
| Real HEVC streams through FreeRDP's HEVC entry points | DONE (VTCompressionSession encoder harness, numbers below) |
| Upstream `TestFreeRDPCodecH264` incl. HEVC tests | DONE: rc 0 patched (HEVC tests run), rc 0 baseline (HEVC tests skip) |
| H.264 regression | DONE: decoded output bit-identical baseline vs patched |
| ASan/UBSan (edge cases, fuzz, odd sizes), leaks | DONE, clean |
| HEVC capability advertisement | Mechanism complete (runtime scaler, no FreeRDP patch); app must still request HEVC (see below) |
| End-to-end over RDPGFX against a server | DONE locally: staged engine + naru-probe vs a patched shadow server that encodes HEVC (test-only encoder) |
| `scripts/build-freerdp.sh` | DONE (patched copy, fail-loud, `FREERDP_OUT` / `FREERDP_BUILD_DIR`) |
| Staged engine `build/xcframework-next/FreeRDP.xcframework` | DONE + verified (see "Engine staging") |
| Live `Frameworks/FreeRDP.xcframework` | untouched (03:48 build) |

## The patch

`patches/0001-videotoolbox-hevc-decode.patch` (description in `patches/README.md`). Files:
`libfreerdp/codec/h264_videotoolbox.m` (+~440) and `libfreerdp/codec/hevc.c` (+3: a decoder context
falls back to 4:2:0-only if 4:4:4 init fails, so a Mac without 4:4:4 decode still gets HEVC 4:2:0).
Working copy: `vendor/FreeRDP-hevc` (git diff == patch). Pristine-apply check:
`build/hevc-work/fresh-src` (export + `git apply`) built as `build/hevc-work/fresh-build`; the staged
engine build repeats this (log `build/hevc-work/next-build.log`).

## Verification (M1 Max, macOS 27.0.1, hardware decoder; all from the patched pristine-applied build)

Harness: `build/hevc-work/harness/harness.c` (built with `mk.sh <builddir> <srcdir> <out>`; logs next
to it). Frames are synthetic BGRX (gradient + 12 flat colour patches + a band of 1-px red/blue
columns and glyphs), converted to BT.709 full-range Y'CbCr, encoded with VTCompressionSession
(HEVC Main / undocumented `HEVC_Main444_AutoLevel` / H.264 High) to Annex B, decoded with exactly the
call sequence of `gdi_SurfaceCommand_HEVC` (`freerdp_hevc_context_new(FALSE)`, HW_ACCEL, reset,
PROFILE 0/1 + reset, `freerdp_hevc_decompress`, BGRX32), compared with the source. "Windows style"
4:4:4 = video-range flag + full-range samples + SPS matrix_coefficients patched to 0 + AUD NAL
prefix, as Windows sends it.

- Quality matrix (`run-hevc.log`, rc 0, 0 failures): 4:2:0 full / 4:2:0 vflag+AUD / 4:4:4 full /
  4:4:4 Windows-style / H.264, each at 640x360, 1366x768, 1920x1080, 3840x2160 (10 or 30 frames =
  first IDR + P frames). Min PSNR on natural content 47.37-49.42 dB; all 12 colour patches within
  2 levels in every frame; 4:4:4 keeps the 1-px chroma band (PSNR 43.9 dB; 4:2:0 cannot, ~10.5 dB,
  expected). Decode time (hw): 1080p HEVC420 1.8 ms/frame, 4K HEVC420 4.8 ms, 4K HEVC444 8.2 ms.
- Mid-stream changes in ONE context (`edge-asan.log`): 640x360 4:2:0 -> 1366x768 4:2:0 -> 1920x1080
  4:4:4 Windows-style -> 640x360 4:2:0: all frames decode, patches exact. (Last segment's 36.3 dB is
  the test pattern at t0=30 - identical in a fresh 640x360 context - not decoder state.) A 4:4:4
  stream in a PROFILE 0 context decodes correctly (chroma taken from the SPS).
- Odd surface sizes (`odd-asan.log`, harness mode `odd`): 4:2:0 cannot code odd picture sizes
  (H.264/HEVC crop unit is 2 luma samples, VideoToolbox's encoder rounds 641 down to 640), so the
  realistic case is a padded picture with an odd surface/rect. Surface 641x359 (coded 642x360 and
  656x368), 1365x767 (1366x768 / 1376x768), 33x17 (48x32), 4:2:0, 4:4:4 and H.264: all pass,
  PSNR 40.2-48.7 dB, patches exact. Giving the decoder an odd rect larger than the coded picture is
  rejected (`isRectValid`, rc -1015) exactly as unpatched H.264 does it.
- Garbage / truncated input under ASan+UBSan (`edge-asan.log`, `fuzz-asan.summary.txt`): P frame
  first, parameter sets + P, parameter sets alone (rc 1, no picture), truncated key frame (rc -1),
  following P (rc -1, waits for IRAP), recovery at next key frame, 6 junk buffers, two pictures in
  one buffer (rc -1); fuzz 3000 mutated AUs each for 4:2:0 and Windows-4:4:4 (204/268 accepted,
  rest rejected) with a clean key frame decoded correctly after each of 60 checkpoints. No ASan/UBSan
  report. Multi-slice (4 slices) 1080p P frames decode. `leaks --atExit` over 50 create/decode/free
  cycles: 0 leaks.
- Upstream tests (`upstream-*.H264.log`): `TestFreeRDPCodec TestFreeRDPCodecH264` rc 0 on both;
  baseline prints "no HEVC decoder available, skipping" for testDecodeHEVC/HEVC444, patched runs
  them (incl. the 16x16 lossless 4:4:4 matrix-0 stream) and passes.
- H.264 regression: 4 streams (AVC420 640x360 + 1080p, AVC444v1, AVC444v2; 12 frames each) decoded by
  baseline and patched builds: per-frame output hashes identical (`h264dec-*.txt`). The older
  `TestFreeRDPCodecH264` hex-dump differences between the two logs are encoder (VideoToolbox H.264
  encoder) run-to-run noise, not decoder output.

## HEVC capability advertisement - how it hooks in

- Not a FreeRDP patch. FreeRDP exports `freerdp_set_image_scaling_function()` (color.c); once a
  function is registered `freerdp_image_scaling_supported()` is TRUE and rdpgfx offers the 10.7+/11.x
  capsets. `Sources/NaruRDP/naru_image_scale.c` implements the scaler (same-size = FreeRDP's own
  copy; else vImage Lanczos via `naru_vimage.c`, kept apart because Accelerate's headers clash with
  WinPR's) and `naru_register_image_scaler()` is called from `naru_global_init()` in naru_session.c
  (already wired, before any session). Unit test `harness/scaler_test.c`: 0 failures under ASan.
  Complete; no `patches/0003` needed.
- Still required for HEVC to be OFFERED: `FreeRDP_GfxCodecHEVC` (default FALSE). FreeRDP's option is
  `/gfx:...,HEVC:on` (sets HEVC + HEVC444) or `HEVC:i420` / `HEVC:i444` (needs WITH_GFX_AZURE, which
  both the live and staged engines have). **`Sources/NaruModel/ConnectionArguments.swift` does not
  emit it** (codec `.auto` -> `/gfx:AVC444:on,AVC420:on,progressive:on,RFX:on`). I did not change it
  (app policy, outside my files): add `,HEVC:on` to the `.auto` string once the staged engine is
  live. With the current live engine the flag is harmless (rdpgfx logs "decoder does not support it.
  Disabling."). The channel then sets `RDPGFX_CAPS_FLAG_HEVC_ENABLE` in capsets >= 11.2 and
  `HEVC_I444` in 11.5 when `freerdp_codec_supported()` (= the patch's probe) says yes.

## End-to-end (RDPGFX HEVC over a real connection, localhost)

No in-tree HEVC encoder exists without FFmpeg, so I added a **test-only** VideoToolbox HEVC Main
4:2:0 encoder: `patches/testbench/0002-videotoolbox-hevc-encoder.patch` (on top of 0001; +34/-10 in
h264_videotoolbox.m: HEVC codec type/profile, HEVC parameter sets in the output, 2x2 chroma average
of the 4:4:4 planes `freerdp_hevc_compress` hands over; `Naru-Scope: test-server`, never in the engine).
Server = shadow server from pristine 3.34.2 + 0001 + testbench/0001 (minus its h264_videotoolbox.m
hunk, which conflicts) + 0002 + testbench/0002, built `WITH_GFX_AZURE=ON` (same options as
test-gfx-server.sh otherwise). Source/build were in my scratch
(`/private/tmp/claude-501/s/040464070820/scratchpad/srv-src`, `srv-build`); to rebuild: export the tag,
`git apply` those patches (`--exclude=libfreerdp/codec/h264_videotoolbox.m` for testbench/0001),
cmake as in test-gfx-server.sh with `-DWITH_GFX_AZURE=ON`, run
`freerdp-shadow-cli /port:34101 /bind-address:127.0.0.1 -auth /sec:tls /gfx-hevc:i420`
(env `SHADOW_PATTERN_SIZE=1280x720 SHADOW_PATTERN_FPS=30`, `HOME`=a scratch dir). Stopped after the run.

Client = naru-probe built against the staged framework:
`naru-probe --trust --seconds 7 --resize 1365x767 --log 3 --png out.png -- /v:127.0.0.1:34101 /sec:tls /dynamic-resolution "/gfx:AVC420:off,AVC444:off,HEVC:on"`
(shadow only uses HEVC when the client disables AVC, `shadow_client_hevc_enabled`).
Result (`harness/e2e-hevc.log`, `e2e-hevc-1365x767.png`): client logs "HEVC confirmed by server",
confirmed capset `0xb0500` (11.5) - i.e. **the client advertised HEVC in an 11.x capset** (scaler
registered by naru_global_init, decoder probe passed); stats `codec=HEVC 4:2:0 dec=hw`, 113 frames in
3.7 s (30 fps), decode 1.3 ms/frame; mid-session Display Control resize 1280x720 -> 1364x766 (server
evened 1365x767), decoding continued; the 7 colour patches of the final frame are within 3 levels
(`harness/pngpatch.py`). HEVC 4:4:4 over the wire was not run (test encoder is 4:2:0 only; 4:4:4
decode is covered by the harness and upstream test).

## Engine staging

### build-freerdp.sh changes
- Never touches `vendor/FreeRDP`: exports tag `3.34.2` with `git archive` into `<build>-src`
  (temp dir, then `rsync -c` so unchanged files keep mtimes), applies `patches/000*.patch` in order,
  `git apply --check` first, exits 1 with "patch X does not apply" on failure.
- Skips patches containing a line `Naru-Scope: test-server` (added to 0002's preamble: it only
  touches server/Sample, and the engine is built WITH_SERVER=OFF).
- Env overrides: `FREERDP_OUT` (xcframework path), `FREERDP_BUILD_DIR` (cmake dir; `-src`,
  `-install`, `-stage` derived from it). Defaults unchanged in effect (Frameworks/FreeRDP.xcframework,
  build/freerdp, build/freerdp-install; staging moved from build/xcframework-stage to
  build/freerdp-stage). A build dir configured from another source dir has its CMakeCache dropped
  (the existing build/freerdp was configured from vendor/FreeRDP and will reconfigure once).
- `ROOT` uses `pwd -P`, so invoking the script through a symlinked path reuses the same build dir
  (otherwise the CMakeCache path check forces a full rebuild). Re-run with nothing changed: 0
  compiles, ~6 s. A patch that does not apply: tested with a corrupted copy in a throw-away root ->
  "error: patch 0003-broken.patch does not apply to FreeRDP 3.34.2", exit 1, nothing built.
- cmake options unchanged. UDP: `build/handoff/udp-stats.md` concludes the client engine needs only
  `WITH_RDPEUDP=ON` (already the default); the 3 s stall it found is fixed by the client emitting
  `/multitransport:tcp-only` or `+multitransport`, not by a build option. `WITH_RDPEUDP_SERVER`
  stays OFF.

### Staged result
`build/xcframework-next/FreeRDP.xcframework` (built by
`FREERDP_OUT=build/xcframework-next/FreeRDP.xcframework FREERDP_BUILD_DIR=build/freerdp-next scripts/build-freerdp.sh`,
logs `build/hevc-work/next-build-run1.log` (full) / `-run2.log` (no-op rerun), rc 0). 17.6 MB
archive (live: 18.8 MB), sha256 prefix 39c3b691f1849ec3, built 05:04.

Verified:
- No Homebrew path: `strings -a libFreeRDPAll.a | grep -c /opt/homebrew` = 0 (live: 11, incl.
  `MODULESDIR "/opt/homebrew/Cellar/openssl@3/3.6.5/lib/ossl-modules"`).
- MD4/RC4 at run time (`harness/cryptotest.c`, linked against the staged archive): legacy provider
  loads, `EVP_MD_fetch("MD4")` -> a448017a...729d ("abc", correct), RC4 ("Key"/"Plaintext") ->
  bbf316e8d940af0ad3 (correct), and WinPR's `winpr_Digest(MD4)` / `winpr_RC4` likewise - **also
  with `OPENSSL_MODULES=/nonexistent`**. The live framework FAILS that control (legacy provider not
  found, MD4/RC4 fetch fail): it only works today because Homebrew's legacy.dylib exists here.
  The staged engine additionally has `WITH_INTERNAL_MD4/RC4=ON` in WinPR (live: OFF).
- NLA/NTLM login with the staged engine: throwaway package copy
  (`/private/tmp/claude-501/s/040464070820/scratchpad/pkg-next`, Frameworks/ = staged copy) built
  `naru-probe`; `--user bench --password bench -- /v:127.0.0.1:33953 /sec:nla /multitransport:tcp-only`
  -> connected, `sec=NLA (CredSSP) + TLS`, 173 frames in 5.7 s, H.264 AVC444v2 hw decode
  (`harness/nla-next.log`). Wrong password -> `ERRCONNECT_LOGON_FAILURE` (negative control).
- HEVC present: `_freerdp_hevc_context_new`, `_freerdp_hevc_decompress`,
  `_freerdp_set_image_scaling_function`, `_EVP_md4`, `_EVP_rc4`, `_ossl_legacy_provider_init`
  defined; VideoToolbox HEVC strings present.
- Headers: `diff -r` against live differs only in `freerdp/build-config.h`, `winpr/build-config.h`
  (install prefix paths), `freerdp/buildflags.h` / `winpr/buildflags.h` (config strings) and
  `winpr/config.h`: `WITH_INTERNAL_MD4/RC4` now defined, `WITH_VERBOSE_WINPR_ASSERT` OFF (live was
  ON, the script asks for OFF; live predates that option). No API header differs.

Residual: OpenSSL's compiled-in `MODULESDIR` is `/tmp/naru-deps.XXXX/root/build/deps/lib/ossl-modules`
(the temp symlink build-deps.sh uses; gone after the build) and `OPENSSLDIR` is `/etc/ssl`. Nothing
needs a module (legacy is built in, `no-module`), so this is cosmetic; it would only matter if
someone sets up provider loading by config. Not fixed (build-deps.sh is not mine).

### Swap instructions (for you; I did not touch Frameworks/)
1. Make sure no build is linking (other agents).
2. `cd "$R" && mv Frameworks/FreeRDP.xcframework build/FreeRDP.xcframework.prev-0348 && cp -R build/xcframework-next/FreeRDP.xcframework Frameworks/`
3. `swift package clean` (or delete `.build`) - SwiftPM caches the binary target; then `swift build`.
4. Optional: add `,HEVC:on` to the `.auto` gfx string in `Sources/NaruModel/ConnectionArguments.swift`.
5. Rollback: swap the directories back.
Future rebuilds of the live one: plain `scripts/build-freerdp.sh` (it now patches a copy).

## Not verified / known gaps
- No real Windows server. Windows sends HEVC over RDPGFX only for the Azure/AVD-style 11.x
  extension (Windows 11 24H2+/AVD hosts with HEVC hardware encode and the GPU/HEVC policy enabled,
  per the upstream comments and FreeRDP's WITH_GFX_AZURE label); not testable here.
- Behaviour on a Mac without 4:4:4 HEVC decode (Intel / older): only reasoned (hevc.c fallback).
- 10-bit: one run only (`harness quality 5 1920 1080 10`, HEVC Main10 from an 8-bit source):
  decodes (VideoToolbox down-converts to the requested 8-bit format), PSNR 46.99, patches exact.
- Windows-specific stream shapes beyond what the harness emulates (AUD, matrix 0, video-range flag
  with full-range samples, multi-slice) are untested against real Windows output.
