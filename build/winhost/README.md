# Real Windows test host (added 2026-12-17 08:05 KST by the user)

A real Windows 11 machine ("dause-pc") reachable only over the user's Tailscale network, offered
by the user so Naru can finally be checked against real Windows. Connection details are in
`winhost.env` (same folder). **Never print the password** in chat, reports, notes or logs
(mask it; `probe.sh` already does).

## It is the user's live desktop — rules
1. **One session at a time.** Windows client editions have one interactive session per user; a
   second login steals the first. Always go through `build/winhost/probe.sh <label> …` (it takes
   the `LOCK` directory) or, for GUI/app tests, take the lock yourself the same way
   (`mkdir build/winhost/LOCK`, write `holder`, remove it in a trap; stale after 5 min).
   Keep sessions short (seconds, not minutes) and release the lock immediately.
2. **UPDATE 08:45 — agents: NO input on this host at all. Read-only sessions only.** One agent's
   scripted Win+R + typed command ran 5 times and only 2 produced output; where the other
   keystrokes went is unknown (a later screenshot showed the user's apps unchanged). Scripted
   "Win+R, wait, type" is a race on a live desktop. If your test needs something done on
   Windows (a window opened, motion, a command run, the clipboard set), write the exact request
   in your notes/report — the orchestrator does it step by step with a screenshot check between
   opening the Run dialog and typing. The original rule below now applies to the orchestrator
   only.
   **Read-only by default: send no keyboard or mouse input.** The desktop has the user's own
   apps and chats open. If a test truly needs input, only do this: press Win+R, type a command
   that opens a window of your own (`notepad`, `explorer C:\NaruTest`, `mspaint`), work only
   inside that window, and close it when done (Alt+F4, "Don't save"). Never type into, click in,
   move or close a window you did not open. Never use the user's files; create/modify/delete only
   under `C:\NaruTest\` and the redirected Mac folder `build/winhost/share/`.
3. No settings changes on the Windows machine (registry, group policy, power, display, audio
   devices, sign-out, shutdown, restart, installing software). If a test needs one (e.g. the
   `DWMFRAMEINTERVAL` 60 fps tweak, the HEVC policy, USB redirection policy), write down exactly
   what is needed and why — the orchestrator asks the user.
4. Clipboard: with `+clipboard` Windows immediately asks for the Mac clipboard's text. Connect
   with `-clipboard` unless the clipboard is what you are testing, and then restore the Mac
   clipboard afterwards.
5. Don't screenshot more than you need, and don't paste screen contents (the user's chats,
   files, names) into reports — describe what matters for the test.

## Already verified by the orchestrator (naru-probe, merged engine 0001+0003–0006)
- NLA (CredSSP) + TLS 1.3 login in ~0.13 s; self-signed cert prompt path works (trust once).
- RDPGFX caps 10.7 (0xa0701), H.264 **AVC444v2**, VideoToolbox hardware decode; picture and
  Korean text correct (`first.png`).
- `HEVC:on` requested → server stays on AVC444v2 (no HEVC offered by this host; negotiation
  not harmed).
- Dynamic resolution via Display Control: 1920×1080 → 2560×1600 applied in ~54 ms; initial
  3024×1964 accepted.
- `/multitransport:udp`: UDP tunnel up (RDP-UDP2, version 0x0101), graphics really arrive over
  UDP (udp-in ≫ tcp-in), no connect delay. `tcp-only` also fine.
- rdpdr (drive `NaruTest` → `build/winhost/share/`), cliprdr (caps: long names, file stream,
  huge files; server requested CF_UNICODETEXT right away), rdpsnd (dynamic channel) all reach
  the ready state. Not yet checked from the Windows side (Explorer listing, actual paste, sound).
- Idle desktop ≈ 4–10 fps of small updates; frame pacing under motion NOT measured (nothing was
  animating and no input was sent).
Logs: `build/winhost/logs/*.log` (password masked).

## Findings from the interactive session (orchestrator, 08:15–08:18 KST)
- **Frame rate: this host is NOT limited to 30 fps.** `DWMFRAMEINTERVAL` is already `0xf` (15)
  in `HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations` (read with
  `reg query`, nothing was changed), Windows build 10.0.26300. A self-closing scrolling console
  (Windows Terminal, ~1100×620 px of moving text) delivered **82–92 GFX frames/s, avg 84.5**,
  AVC444v2 at 1920×1080 over UDP; the headless client decoded all of them (`fps` in
  `logs/remote.log`). So no registry change / reboot is needed, and real 60+ fps content is
  available for pacing and 120 Hz tests.
- Keyboard to real Windows works: scancode chords (Win+R, Enter, Esc) and Unicode text
  (224 characters incl. quotes and backslashes). **Unicode input needs `/kbd:unicode:on`** —
  the command-line parser switches `FreeRDP_UnicodeInput` off otherwise and
  `naru_send_unicode` is then dropped silently ("Unicode input not supported by server").
  The app only emits that option when "use Mac input method" is on.
- **Drive redirection works end to end**: a command on Windows wrote
  `\\tsclient\NaruTest\dwm.txt` and the file appeared in `build/winhost/share/`.
- Side effect to keep in mind: sessions that change the remote resolution make Windows
  re-layout the user's open windows. Prefer 1920×1080 unless the size is what you test.

## H.264 size limit on real Windows (orchestrator, 08:53–08:57 KST; logs `logs/h264-*.log`)
| test | result |
|---|---|
| connect 4096×2304 (36,864 MB) | AVC444v2, hw decode |
| connect 4096×2320 (37,120 MB) | connects, ClearCodec (no H.264) |
| connect 4112×2240 (width > 4096, 35,980 MB) | connects, Progressive (no H.264) |
| connect 4112×2582, AVC on / AVC off / AVC420 only | connects, ClearCodec in all three |
| live resize 1920×1080 (AVC) → 4112×2582 | **session killed: ERRINFO_GRAPHICS_SUBSYSTEM_FAILED** |
| live resize 4112×2582 → 3856×2422 | works, stays ClearCodec (no switch back to H.264) |
| live resize 4112×2582 → 4200×2600 | works, ClearCodec |
| 4112×2582 ClearCodec, scrolling console (UDP) | 64 fps, client 12–27 % of one core, ≈2–3 Mbit/s |
So Windows picks H.264 per connection from the connect-time size (width ≤ 4096 and ≤ 36,864
macroblocks); a live resize of an H.264 session beyond that envelope crashes the server's
graphics pipeline. Native resolution beyond the envelope therefore needs a reconnect at the new
size, not a live resize. Profile setting: `display.largeDesktopPolicy` (default native).

## Driving the host interactively (tool)
`build/winhost/remote.sh start [extra FreeRDP options]` (background; takes the LOCK and keeps
it fresh) → `build/winhost/remote.sh cmd "key win+r" "wait 1" "type notepad" "key enter"
"png /abs/path.png" "fps 8" "stats" "quit"` → `build/winhost/remote.sh log`. Source:
`Sources/naru-remote/main.swift` (built with `swift build --product naru-remote
--scratch-path .build-remote`). A motion source that cleans up after itself:
`cmd /c "for /l %i in (1,1,400000) do @echo NARU-FPS-TEST %i %i %i %i %i %i %i %i %i %i"`
(≈35 s of fast scrolling, the window closes itself). Always `quit` promptly.

## Usage
```
build/winhost/probe.sh <label> [naru-probe options] -- [FreeRDP options]
# e.g.
build/winhost/probe.sh mytest --seconds 6 --log 3 --size 1920x1080 --png build/winhost/x.png -- \
  "/gfx:AVC444:on,AVC420:on,HEVC:on,progressive:on,RFX:on" /network:auto /multitransport:udp \
  +dynamic-resolution -clipboard /audio-mode:none
NARU_PROBE=<path to a probe built against a staged engine> build/winhost/probe.sh …
```

## Multi-monitor full screen on this host (2026-12-17, with the user's go-ahead)
`onscreen-multimon.sh` (no input; re-layouts the user's windows; restores 1920×1080). Table and numbers:
`build/handoff/HANDOFF.md` §0g. Short: layouts of 2 and 3 monitors are honoured; at native resolution the session
is ClearCodec (built-in panel above 4096×2304), ~40 updates/s; with "Prefer H.264" it is AVC444v2 over UDP at
66–78 fps. Ask the user again before another multi-monitor run.

## HEVC enabled on this host (2026-12-17 19:47 KST, by the orchestrator with the user's approval "허용한다")
Two registry values were added (both were absent before); no reboot, no service restart — the next new connection picked them up:
```
reg add "HKLM\System\CurrentControlSet\Control\Terminal Server" /v AllowReverseConnectGraphicsCaps /t REG_DWORD /d 1 /f
reg add "HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services" /v HEVCModePreferred /t REG_DWORD /d 1 /f
```
To undo (elevated): `reg delete "<same key>" /v AllowReverseConnectGraphicsCaps /f` and `reg delete "<same key>" /v HEVCModePreferred /f`.
They are STILL SET, and the user decided to keep them (2026-12-17, answer to "그대로 둘까요?": "그대로 둔다"). Do not remove them unless the user asks.
Host facts read at the same time (`share/hevc-pre.txt`, cp949): Windows 11 Pro 26300.10251, AMD Radeon 780M (RdpCoreTS event 170: hardware encoder `AMDh264Encoder`), the account is an administrator with UAC consent prompts (no password prompt), policies already present: `AVC444ModePreferred=1`, `AVCHardwareEncodePreferred=1`, `bEnumerateHWBeforeSW=1`.

Measured with `probe.sh` + `stats-summary.py` (scrolling console, UDP, logs `logs/hevc-*.log`):

| run | caps | size | codec | fps | Mbit/s | decode |
|---|---|---|---|---|---|---|
| before, HEVC not advertised | 0xa0701 | 1920×1080 | AVC444v2 | 71.8 | 0.92 | 3.98 ms |
| after, HEVC advertised | 0xb0200 (11.2) | 1920×1080 | HEVC 4:2:0 hw | 75.0–79.0 | 1.24–1.27 | 3.6–4.1 ms |
| after, `HEVC:off` | 0xb0200 | 1920×1080 | AVC444v2 | 72.8 | 0.86 | 3.93 ms |
| after | 0xb0200 | **4112×2582** | **HEVC 4:2:0 hw** | 63.7 | 1.05 | 6.6 ms |
| after, 42 s | 0xb0200 | 4112×2582 | HEVC 4:2:0 hw (every second) | 64.0 | 0.50 | 5.8 ms |
| after, live resize 1920×1080 → 4112×2582 | 0xb0200 | → 4112×2582 in 86 ms | HEVC 4:2:0 hw, session kept | 62.9 | 0.52 | 5.9 ms |

So: HEVC removes the 4096×2304 wall on this host (it was ClearCodec there before), and the live resize that used to end an H.264 session with ERRINFO_GRAPHICS_SUBSYSTEM_FAILED now works. At 1080p HEVC used ~40 % MORE bits than AVC444v2 on this text content at about the same fps, and it is 4:2:0. With `HEVC:off` the server still sends AVC444v2, so the client can choose per connection. Not measured: multi-monitor with HEVC (needs the user's go-ahead), coloured-text sharpness, behaviour of other RDP clients against this host with the two values set.
How the commands were run: Win+R → `cmd /c type \\tsclient\NaruTest\X.ps1 | powershell -NoProfile -Command - > \\tsclient\NaruTest\X.txt 2>&1` for read-only checks (script and result travel over the redirected drive, no execution-policy change), and the two `reg add` in one `cmd /c … & …` line started with Ctrl+Shift+Enter, then "예" on the UAC consent prompt.
