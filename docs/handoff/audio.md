# Compressed audio (AAC via AudioToolbox) — workstream note

STATUS: done (2026-12-17 08:50 KST). Engine patch written and staged, tested locally and against the
real Windows 11 host. `Frameworks/` and `Sources/` NOT touched (orchestrator swaps/applies).

## Deliverables
| What | Where |
|---|---|
| Engine patch | `patches/0008-audiotoolbox-aac.patch` (README section added). 0007 was taken by disp-monitor-count. |
| Staged engine (0001, 0003–0008) | `build/xcframework-audio/FreeRDP.xcframework` (built with the unmodified `scripts/build-freerdp.sh`, build dir `build/freerdp-audio`) |
| HUD "Audio" row (optional) | engine: `build/audio-tests/stats/0009-audio-format-event.patch` (new PubSub event `AudioFormatChanged`, raised by rdpsnd and audin; defines `FREERDP_HAVE_AUDIO_FORMAT_EVENT`). facade: `build/audio-tests/stats/naru-facade-audio-stats.diff` (against `Sources/NaruEngine`, guarded by that macro so it also builds on engines without 0009). Tested: HUD string `AAC 96 kbit/s 44.1 kHz stereo`, switches to `AAC 64 kbit/s …` on a bit-rate change, `PCM 48.0 kHz stereo` on a PCM server. |
| Test bench | `build/audio-tests/` — see "Reproduce" |

## What real Windows does (measured on the user's Windows 11 host, build 10.0.26300)
- rdpsnd runs as DVC `AUDIO_PLAYBACK_DVC` (also opens `AUDIO_PLAYBACK_LOSSY_DVC`; FreeRDP has no
  listener for it, so AAC stays on the reliable DVC — fine, just not UDP-lossy).
- Server format list (version 8), in this order: **8 × AAC 0xA106, 2 ch, 44100 Hz, nAvgBytesPerSec
  24000/20000/16000/12000/8000/6000/4000/2000 (192…16 kbit/s), nBlockAlign 4, 16 bit, cbSize 0 (no
  extra data)**, then PCM 44.1 k stereo, MS-ADPCM/IMA-ADPCM (various), A-law 22.05 k, GSM 6.10.
- With our default options (quality mode HIGH, as FreeRDP sends) Windows picked **format 3 = AAC
  12000 B/s (96 kbit/s)** — consistent with MS-RDPEA App. A <5> ("AAC only if the client lists AAC
  with nAvgBytesPerSec 12000").
- Framing: **one raw AAC-LC access unit per wave** (wave = 280–315 bytes, decodes to exactly 1024
  frames), no ADTS, no ASC → the ASC is built from rate/channels. Measured wire rate 97.7 kbit/s
  (14177 B / 50 waves of 23.2 ms) vs PCM 1411 kbit/s (`format:1` run: 32 KiB waves of 186 ms).
- Wave-confirm latency (mac backend) on the real host: AAC 100–132 ms; PCM 100→201 ms (Windows sends
  PCM in 186 ms waves, AAC in 23 ms waves).
- Microphone (audin) list on Windows: not dumped here — the mac audin backend asks for microphone
  permission when it loads, which the rules forbid. FreeRDP's own table "Formats sent by windows 10
  server" lists AAC 2 ch 44.1 kHz at 24000/20000/16000/12000 B/s.
- Logs: `build/audio-tests/logs/win-aac-0*.{log,out}`, `Tools/winhost/logs/audio-01-formats.log`.

## Design decisions
- Format order: unchanged (client returns the server's formats in the server's order; Windows /
  the server chooses, quality-mode PDU is its input). No reordering in the client.
- Same-stream switch: formats differing only in nAvgBytesPerSec keep device + decoder (Windows
  moves between its 8 AAC bit rates). Verified with the test server switching 3→7 every 20 batches:
  1 device open for the whole session.
- Lost/corrupt unit → converter reset + 1024 frames of silence (keeps sample clock/A-V sync).
- Decoder has no priming trim: the 2112-frame encoder delay is the server's; decode is immediate
  (1 unit in → 1024 frames out, first unit included), 6–11 µs per unit.
- Encoder (for audin and FreeRDP servers): bit rate clamped to the encoder's applicable range
  (AAC-LC 44.1 k stereo: Apple's minimum is ~64 kbit/s; Windows' 16 kbit/s entry gets ~61 kbit/s).
- Concatenated raw units in one wave cannot be split (no length field): only the first decodes.
  Windows does not do this; FreeRDP's own rdpsnd *server* does (50 ms waves) → the test server patch
  sends 1024-frame waves. audin client sends 1024-frame chunks for AAC for the same reason.

## Results (local, build/audio-tests)
- `codec_test` (AudioToolbox enc → dec through the public freerdp_dsp_* API): ALL PASS. 44.1/48 kHz,
  mono/stereo at 96 kbit/s: sines SNR 36–47 dB, sweep 34–44 dB, speech-like 25–32 dB, pink noise
  8–14 dB (expected for 96 kbit/s); delay = 2112 frames exactly (all non-periodic signals agree);
  channel order correct; no clicks (max-step ratio ≤ 1.06); sample count exact (units × 1024);
  ADTS path identical; 5 % loss and 1/25 corrupt units handled (count kept). UBSan/ASan engine: clean
  (one UB was in the test itself, fixed). `leaks`: 0.
- E2E, local AAC shadow server → relay → naru-probe (staged engine, null sink): AAC negotiated
  (`Opening device with format WAVE_FORMAT_AAC_MS 44100 Hz 2 ch 12000 byte/s [backend PCM]`),
  0 bad waves; 2-min drift: client decode slope 44102.4 Hz vs server post slope 44099.9 Hz (0.006 %,
  i.e. clock noise; no loss/dup); auto-reconnect (relay cuts TCP every 8 s): 3 reconnects, device
  reopened and sound continued each time; ASan probe+engine with reconnects and switching: clean;
  `leaks --atExit` over 10 connect/disconnect cycles with AAC: 0 leaks.
- Regression: PCM-only server → PCM path; `/sound:sys:mac,format:1` against the Windows-like list →
  PCM 44.1 k; `/audio-mode:server` → FreeRDP loads the `fake` backend (upstream behaviour, accepts
  any format, decodes nothing). Same on the real host for `format:1`.
- Local muted-device latency (FreeRDP shadow server, not paced like Windows): AAC ~290 ms vs PCM
  ~200 ms queue — server-side burstiness of the test server; the real host gave 100–132 ms.

## Options for the profile → arguments code
- "Compressed when available, PCM otherwise": **no change** — `/sound:sys:mac /audio-mode:redirect`
  and `/microphone:sys:mac` already negotiate AAC with this engine.
- Worth one knob ("Audio quality: Automatic / Uncompressed (LAN)"): Uncompressed =
  `/sound:sys:mac,format:1` (and `/microphone:sys:mac,format:1`). A quality-mode knob
  (`/sound:…,quality:dynamic|medium|high`) is not needed: Windows already picks AAC on HIGH.

## Not verified
- Microphone AAC against Windows (permission prompt rule) — only codec-level tests + chunking logic.
- Windows' bit-rate switching in practice (never saw it switch; emulated locally).
- Windows Server / AVD / older Windows 10 builds; HE-AAC (rejected by design); >2 channels.
- `AUDIO_PLAYBACK_LOSSY_DVC` (UDP) audio: FreeRDP has no client for it.
- Real-device smoke tests on the host: two Windows sounds (~1.9 s tada, ~1 s ding) played through
  the Mac speakers with the output volume lowered to 5 % and restored to 42 %.

## Reproduce
- `build/audio-tests/build-tests.sh [xcframework] && build/audio-tests/bin/codec_test`
- `build/audio-tests/build-server.sh` (AAC test server, port 34021) ; `build/audio-tests/local-e2e.sh`
  (env: LABEL, SECONDS_, FORMATS=windows|pcm, INDEX=3, SWITCH=N, KILL_EVERY=s, SINK=null|mac,
  SOUND_OPTS, PROBE, PROBE_OPTS); relay port 34022.
- Debug engine (0008 + stats/0009 + `extra/debug-waves.patch`: NARUDBG format/wave logs,
  `NARUDBG_NULLSINK=1`): `EXTRA_PATCHES=…:… FREERDP_OUT=build/xcframework-audio-dbg/… FREERDP_BUILD_DIR=build/freerdp-audio-dbg build/audio-tests/build-engine.sh`;
  clients: `[FACADE_DIR=…] [PRODUCT=naru-remote] build/audio-tests/build-probe.sh <xc> build/audio-tests/probe-dbg`.
- Real host: `LABEL=x build/audio-tests/win-e2e.sh tada.wav` (takes the winhost LOCK, lowers the Mac
  volume, Win+R → self-closing hidden PowerShell plays a system sound, 60 s watchdog).

## Uncompressed audio option (2026-12-17, done)
Profile → Devices & Audio → "Uncompressed audio" / "무압축 오디오" (`RedirectionSettings.uncompressedAudio`, default off,
tolerant decoding: missing or unreadable → off). On: `/sound:sys:mac,format:1` (output "Play on this Mac") and
`/microphone:sys:mac,format:1` (microphone on); off: the plain forms as before. The toggle is disabled when neither
applies. Unit-checked in `build/multimon-tests/geom/Tests/NaruMultiMonTests/AllDisplaysTests.swift` (`AudioArgumentsTests`).
Not run against a server in this step (syntax as verified above).

