# Part B: other redirections, verified against the staged engine (xcframework-redir)

How it was tested: `b/avserver.c` is a copy of drive-server with three additions: the FreeRDP
server rdpsnd (static), audin and rdpecam-enumerator (DVC, opened after activation once drdynvc is
READY), and `ioctlx` (raw IRP_MJ_DEVICE_CONTROL). It also prints the client's info flags. Build it with
`b/build.sh`. Scripts in `b/` use `tests/rd.py`:
- `audio_test.py`, `audio_reconnect.py`, `audiomodes.py`: rdpsnd;
- `mic_cam_test.py`: audin and rdpecam;
- `devtiming.py`: printer / smart card connect timing;
- `scard_test.py`: SCARD IOCTLs.

`tccstatus.m` reads the AVCaptureDevice authorisation status without prompting. `cupsdests.c` is a
read-only CUPS destination dump. Client: naru-probe from `$S/pkg`. Ports 34620-34638. Logs:
`$S/logs/{audio1,audio2,audio-reconnect,mode-*,mic3,cam1,timing-*,scard}/`.

Audio playback in every run was digital silence (amplitude 0, ≤ 300 ms per call). Microphone
samples were only counted, never stored. No print job was sent. No system dialog appeared or was
touched. No device, volume or system setting was changed.

## 1. Audio output (rdpsnd, `/sound:sys:mac /audio-mode:redirect`)

**Works.**

**Codecs in our build.** `build/freerdp-redir/CMakeCache.txt` has `WITH_FFMPEG`, `WITH_FAAD2`,
`WITH_FDK_AAC`, `WITH_OPUS`, `WITH_GSM`, `WITH_LAME`, `WITH_SOXR` and `WITH_DSP_EXPERIMENTAL` all
OFF, and `WITH_MACAUDIO` ON. `freerdp_dsp_supports_format()` therefore accepts only PCM, and the mac
backend accepts only PCM 16-bit stereo; other PCM formats go through the DSP.

**Negotiation.** The server offered a Windows-like list: AAC, Opus, MS-ADPCM, IMA-ADPCM, A-law, GSM,
then five PCM formats. The client answered with the PCM formats only (`logs/audio2/server.log`):
```
SND-ACTIVATED clientVersion=8 num_client_formats=5 volume=0x00000000 flags=0x3 quality=2
SND-CLIENT-FORMAT 0 PCM/2ch/48000 | 1 PCM/2ch/44100 | 2 PCM/1ch/44100 | 3 PCM/2ch/22050 | 4 PCM/2ch/44100/8bit
```
Consequence: Windows streams uncompressed PCM (44.1 kHz stereo is about 1.4 Mbit/s). That is fine
on a LAN but heavy on WAN or VPN, and Windows has no compressed option to fall back to.
Recommendation (not done): add a decoder. Options are FDK-AAC or Opus as static libraries, or an
AudioToolbox AAC decode path in `libfreerdp/codec/dsp.c`.

**Playback.** Client log, `rdpsnd.client:DEBUG`:
```
Opening device with format WAVE_FORMAT_PCM [backend WAVE_FORMAT_PCM]
Wave2PDU: cBlockNo: 1 wFormatNo: 0 [WAVE_FORMAT_PCM] ... Wave: cBlockNo: 1 wTimeStamp: 46182, size: 8820
```
Every block got its two Wave Confirms: the upstream design sends an immediate network-latency
confirm, then a render confirm. There were 36 confirms for 18 blocks.

The render confirm is `wTimeStamp + (time to play) + backend latency`. The backend latency starts at
100 ms and then becomes the value measured by AVAudioPlayerNode's completion handler. The deltas
went from 100 ms to 165 ms and 152 ms in later blocks. This proves that AVAudioEngine really
consumed the buffers:
```
block 2 wave-ts 1286 render-ts 1386 delta 100 ms   (initial value)
block 7 wave-ts 2792 render-ts 2957 delta 165 ms   (measured by the completion handler)
block 13 wave-ts 4294 render-ts 4446 delta 152 ms
```
There were no ERROR or WARN lines from rdpsnd, and the client stayed connected.

**Reconnect.** `audio_reconnect.py` ran three fresh sessions against the same server. Each one
re-activated and played: 8, 16, then 24 confirms, with activations 1, 2, 3.

Auto-reconnect inside one process was not exercised. From the code, the channel's disconnect event
closes the device, and the reconnect renegotiates from the Server Audio Formats PDU.

**Latency options.** Naru emits no latency option. `/sound:sys:mac,latency:N,quality:dynamic|medium|high`
exist; the default quality mode is HIGH (2), which makes Windows prefer high-rate PCM. The mac
backend stores `latency` but ignores it. Pacing comes from the measured render latency in the
confirms.

**Bugs found (not fixed; proposed diff in `b/proposed/rdpsnd_mac.diff`, compiles with
`clang -fsyntax-only`, untested at run time):**

1. **No GetVolume in the mac backend.** The client announces `TSSNDCAPS_VOLUME` with
   `dwVolume = 0`, as the evidence above shows. Every other FreeRDP backend reports a real volume.
   - *Check on real Windows:* the level of the "Remote Audio" endpoint right after connecting. If
     Windows initialises it from `dwVolume`, redirected sound starts muted.
   - *Proposed fix:* GetVolume returns 0xFFFFFFFF.
2. **The output device is chosen once.** `rdpsnd_mac_open` reads
   `kAudioHardwarePropertyDefaultOutputDevice` and pins `kAudioOutputUnitProperty_CurrentDevice`.
   - When AirPods connect mid-session, sound stays on the old device until the server closes the
     stream or changes format.
   - When the pinned device disappears, AVAudioEngine stops or throws. The catch closes the device,
     but rdpsnd_main still thinks it is open, so `rdpsnd_mac_play` returns 0 and **all sound is
     dropped until the server reopens the stream** (upstream comment: "dropping sound until the
     device is closed").
   - *Proposed fix:* a CoreAudio listener on the default output device sets a flag, and the next
     wave closes and reopens on the new default. The same reopen also recovers after the exception
     case.
   - *Must be checked by hand:* AirPods connect and disconnect, and switching outputs in Control
     Center during playback.

**Naru audio options and what the server sees** (`audiomodes.py`; the server prints the client info
flags):

| Naru option | args | Server sees | rdpsnd channel |
|---|---|---|---|
| local | `/sound:sys:mac /audio-mode:redirect` | AudioPlayback=1, RemoteConsoleAudio=0 | mac backend, PCM-only formats |
| remote | `/audio-mode:server` | AudioPlayback=0 (INFO_NOAUDIOPLAYBACK), RemoteConsoleAudio=1 | "sys:fake" rdpsnd is still loaded (FreeRDP adds it whenever rdpdr is loaded) and accepts all 11 formats |
| off | `/audio-mode:none` | INFO_NOAUDIOPLAYBACK | same fake channel |

*Check on real Windows:* "remote" sends INFO_NOAUDIOPLAYBACK together with
INFO_REMOTECONSOLEAUDIO; this is FreeRDP's normal behaviour for `/audio-mode:server`. Confirm that
sound actually plays on the server. If Windows treats NOAUDIOPLAYBACK as "mute everywhere", the
client must not set it in this mode.

## 2. Microphone (audin, `/microphone:sys:mac`)

**Works when TCC allows it.** `tccstatus`: `microphone: authorized`. That is the responsible
process's grant in this environment, not Naru.app's. Server log `logs/mic3/server.log`:
```
DRDYNVC-READY / AUDIN open=1 / AUDIN-VERSION 2
AUDIN-CLIENT-FORMATS count=4: PCM/2ch/44100, PCM/2ch/22050, PCM/1ch/44100, PCM/1ch/22050
AUDIN-FORMAT-CHANGE 0 / AUDIN-OPEN-REPLY result=0x00000000
AUDIN-STATS packets=771 bytes=1360044      (~176 kB/s = 44.1 kHz stereo s16; data discarded)
```
- Only PCM is offered, so uplink is about 1.4 Mbit/s.
- The session stayed up and the client did not crash.

**Without permission (from the code, not run: TCC state could not be changed).**
`audin_mac.m` checks `AVCaptureDevice authorizationStatus` when the channel is loaded:
- Denied or restricted: a warning is logged, and `FormatSupported` / `Open` return FALSE or
  ERROR_INTERNAL_ERROR. The client answers with an empty format list and the server just gets no
  microphone. This fails soft: no crash and no session drop.
- **Bug (UX):** in the NotDetermined state, `requestAccessForMediaType` is asynchronous and is
  started only when the channel loads, which is connect time.
  - The format exchange normally happens before the user answers the prompt, so the first session
    after granting still has no microphone; it needs a reconnect.
  - `isAuthorized` is also written from the completion-handler thread without synchronisation.
  - **Request (session layer):** if `redirection.microphone` or `redirection.camera` is on, call
    `AVCaptureDevice.requestAccess(for: .audio / .video)` before connecting and wait for the answer.
    The prompt then appears at a sensible time, and the channel sees `.authorized`.
  - If the answer is denied, show "Microphone/camera access is off for Naru — System Settings ›
    Privacy & Security" and still connect.

## 3. Camera (rdpecam, `/dvc:rdpecam`)

**The channel loads and negotiates.** `logs/cam1/server.log`:
```
CAM init=0 open=0
CAM-SELECT-VERSION-REQUEST version=2
```
No DeviceAdded came back, because the probe is a bare CLI without an Info.plist. Client log:
```
[ERROR][rdpecam-avfoundation.client] cam_avfoundation_request_access: Camera access requires NSCameraUsageDescription in the application's Info.plist
```
Enumeration is refused; there is no prompt, no crash, and the session stays up. `tccstatus`:
`camera: not-determined`.

In Naru.app (Info.plist has NSCameraUsageDescription, and the entitlement
`com.apple.security.device.camera` exists), the first enumeration triggers the TCC prompt
asynchronously at connect time.
- Devices are still enumerated.
- Frames are withheld until consent.
- Stream start checks access again (line 601) and fails if access was denied.

**Needs the user / real Windows:**
- grant the camera in Naru.app;
- on Windows 11 or a server with camera redirection, check that the device appears in Settings ›
  Camera and a test app gets video (NV12).

## 4. Printers (`/printer`, CUPS)

**Enumeration works** (smoke test plus `devtiming.py`): 7 printers announced in about 0.1 s after
connect, with no stall:
```
ANNOUNCE printer id=2 dos=PRN1 flags=0x2(DEFAULT) driver=Microsoft Print to PDF name=Canon_MX490_series
... HP_LaserJet_M14_M17_2 (7 total)
```
**Driver choice** (`printer_cups.c:328`): "Microsoft Print to PDF" on macOS 14+ (kern.osrelease ≥ 23),
otherwise "MS Publisher Imagesetter" (PostScript). With the PDF driver, Windows renders to PDF and
`cupsStartDocument(..., CUPS_FORMAT_AUTO)` lets macOS CUPS print the PDF natively. The driver is
present on every Windows 10/11 / Server 2016+ host.

**Default selection:** `dest->is_default`, otherwise the first printer. Here `lpstat -d` reports
"no system default destination" (the macOS default is "Last Printer Used"), so the alphabetically
first queue, Canon_MX490_series, was marked default. That is not necessarily the user's choice.
Suggestion: read the last-used printer, or leave it to the user.

**Discovered (not installed) printers are redirected too.** `cupsdests`:
```
Canon_MX490_series_MacBook_Pro_4_  discovered=1  info=Canon MX490 series @ MacBook Pro (4)
```
Bonjour-shared printers of other Macs show up in Windows as redirected printers.
- mstsc only redirects installed printers.
- Suggestion: skip `printer-type & CUPS_PRINTER_DISCOVERED` in `printer_cups_enum_printers`.
- Windows shows the queue names with underscores (`Canon_MX490_series`), not printer-info
  ("Canon MX490 series").
- Not patched.

**Print job: not verified.** No CUPS queue here writes to a file. The queues are usb/ippusb/dnssd,
so a job would print on real paper, and creating a queue would change system configuration.

*Real Windows test:* print a test page to "<printer> (redirected N)".
- Check that the job appears in the macOS queue as "<app> Print YYYY-MM-DD ... - Job N" and prints
  correctly: page size, duplex, Korean text in the PDF.
- Then cancel a job and print two jobs at once. The CUPS backend refuses a second concurrent job
  per printer ("printjob already existing, abort!").

## 5. Smart cards (`/smartcard`, PCSC; no reader attached)

**The channel loads and does not stall connect** (`devtiming.py`, 3 runs each):

| Arguments | Client connected | First device announce |
|---|---|---|
| none | 0.024 s | – |
| `/smartcard` | 0.024–0.071 s | 0.10–0.15 s |
| `/printer /smartcard` | 0.023 s | 0.10 s |

The SCARD device is announced early, before logon, as designed.

**SCARD IOCTLs answer promptly** (`scard_test.py`, NDR built by hand):
```
EstablishContext (0x00090014): status=0 ms=18.7 ReturnCode=0x00000000 context=0100000000000000
ListReadersW     (0x0009002C): status=0 ms=0.5  ReturnCode=0x00000000 (empty reader list, cBytes=2)
ReleaseContext   (0x00090018): status=0 ms=0.6  ReturnCode=0x00000000
```
**Real Windows test:**
- with a reader and card, check certutil -scinfo / smart card logon;
- check that the PnP notification works when a reader is plugged in mid-session (GetStatusChange
  on `\\?PnP?\Notification`, not exercised here).

## Summary of requests / proposals (nothing applied)

1. **Engine (proposed, untested at run time; would be a new patch):** `b/proposed/rdpsnd_mac.diff`.
   It adds GetVolume (full scale) and follows the default output device, reopening on change or
   after an AVAudioEngine failure.
2. **Session layer:** request microphone / camera TCC access before connecting when those options
   are on, and show a clear message if access is denied.
3. **Engine (suggestion):** printers: skip Bonjour-discovered CUPS destinations, and consider the
   last-used printer as the default.
4. **Build (suggestion):** add a compressed audio decoder (Opus or AAC), because today only PCM is
   negotiated for both output and input.
5. **Real Windows checks:**
   - initial Remote Audio volume (dwVolume=0);
   - `/audio-mode:server` with INFO_NOAUDIOPLAYBACK + INFO_REMOTECONSOLEAUDIO;
   - AirPods and output switching;
   - microphone in Teams or Voice Recorder;
   - camera;
   - an actual print job;
   - smart card logon and reader hot-plug.
