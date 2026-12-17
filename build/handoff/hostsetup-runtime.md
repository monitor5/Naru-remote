# Host setup runtime (session side of "원격 PC 최적화" / "H.265(HEVC) 설정")

Status (2026-12-17 21:05): **done, tested without the real host.** Real-host trial: step list in §7.
Spec: `design-host-setup.md` §2–§6.1, `design-rdp-optimizer.md` §2/§4. The model/UI half (catalog,
scripts, `HostTuning.Flow`, SwiftUI views, settings) is the optimizer agent's: `optimizer.md`.

## 1. What is built (files)
`Sources/NaruSession/HostSetup/`
- `Core/` (pure, no AppKit windows/engine; symlinked as its own module into `build/hostsetup-tests`)
  - `RunLineScript.swift` — the exact key sequence (§2), timings (`RunnerConfig`), 259-char / control-char check.
  - `RunDialogInjector.swift` — automatic path (method A) with the gates, abort rules and the **injection latch**.
  - `MarkerWatcher.swift` — closed loop: kqueue vnode source on the folder + 0.25 s poll + deadline; a marker
    counts once its size is stable for 0.2 s (found by test: Windows creates, then writes).
  - `HostSetupShare.swift` — per-session folder `<base>/<session-uuid>/` (0700), emptied per flow, deleted at
    session end, stale folders of dead sessions removed; plain file names only.
  - `PasteboardLender.swift` — manual path (method B): saves the pasteboard, lends the line, restores it when the
    marker arrives / flow ends — unless the user copied something meanwhile.
  - `HostTuningRuntime.swift` — executes every `HostTuning.Flow.Effect` (removeFiles, placeFiles, run, showManual,
    askUserToConfirmUAC, waitForMarker(+payload), stopWaiting, requestReconnect, saveRecord, saveFacts, showResult,
    finished) and feeds back `.markerSeen/.timeout/.runFailed/.reconnected/.cancel`. Effects after a `.run` wait for
    the typing; a failed/aborted run drops the rest of the batch and sends `.runFailed(reason)` (the flow re-plans to
    the manual path).
  - `HostSetupExecutor.swift`, `HostSetupClock.swift` — effect executor used by the e2e client; clock abstraction.
- `HostSetupController.swift` — one per session window: `HostInputTarget` (RDPSession input), runtime host,
  flow panel (child `NSPanel` of the primary session window — not a sheet, so the remote screen stays clickable for
  the UAC prompt; windowed / borderless full screen / multi-monitor: primary window), input lock (local event
  monitor swallowing keys/clicks aimed at the session windows and the panel + a "Sending a command…" card on every
  session window; Esc stops the typing), drive share/unshare, first-frame tracking, fps sampler (1 s; stops after
  60 s unless a flow runs), passive diagnosis (~10 s after connect, once, `notifyOnConnect`), quiet reconnect +
  verification observation, optimizer effective settings at connect (`autoAdjust`).
- `HostSetupRunnerBridge.swift` — `SessionHub.shared.hostTuning` (`isConnected(profileID:)`, `start(kind:profileID:)`).
- `RDPSession+HostSetup.swift` — facade wrappers + `SessionObservation(stats:)`.
- `HostSetupStrings.swift` — en/ko strings of the shield, notices, prompt-check alert, HUD row.

Edits elsewhere (small, marked "host setup"): `NaruRDP.h` (new section), `naru_session.c` (5 hook lines),
`RDPSession.swift` (3 settings at connect), `SessionWindowController.swift` (`hostSetup`, state hook, two menu
actions, `hostSetupReconnect()`, `postHostSetupNotice`, teardown, optimizer effective profile at init + HUD row,
`idleTimersForTest`; plus the perf/codec requests in §8), `SessionChrome/ChromeCore.swift` + `ChromeStrings.swift`
(actions `.remotePCOptimization`, `.hevcSetup` in the "…" menu), `SessionMenu.swift` (Session menu),
`Strings.swift` + `Resources/ko.lproj/Localizable.strings` (codec-recovery notice).

## 2. Event sequence and timings (automatic path)
Gates before the first key: connected; ≥ 3.0 s since the current connection's first decoded frame (waits up to
10 s, else refuses); server accepts Unicode input; session window or the flow panel is the key window of the
active app; latch open; line ≤ 259 UTF-16 units, no control characters.
1. release the user's held keys (translator state of every view)
2. `LWin↓` 40 ms `R↓` 40 ms `R↑` 40 ms `LWin↑` (scancodes 0x15B, 0x13)
3. wait 1.5 s (Run dialog opens with the previous command selected → the first character replaces it)
4. each UTF-16 unit as Unicode ↓↑, 12 ms apart (surrogates: high↓ high↑ low↓ low↑)
5. commit point (last check), then `Enter↓↑` — or `LCtrl↓ LShift↓ Enter↓ Enter↑ LShift↑ LCtrl↑` (40 ms gaps) for
   elevated lines; once committed the Enter chord always completes (no stuck modifiers)
6. elevated: **latch closes** — nothing at all is typed (any later `.run` is refused → manual path) until a marker of
   the flow arrives, or the user confirms in the "Was the Windows permission prompt answered?" alert shown when a new
   flow starts with the latch still closed. The latch is per session (survives a closed flow).
Abort before commit (Esc, focus lost, disconnect, reconnect): keys this injection holds are released; if Win+R went
out and the connection is the same, `Esc↓↑` closes the Run dialog (the half line is never run); on
disconnect/reconnect nothing more is sent (the engine also clears queued input). Then `.runFailed` → manual path.
Marker timeouts: from the flow (read 45 s, consent 120 s, apply 30 s, manual 900 s).

Facts for the UI text (model agent wrote the strings): the Run dialog appears on the user's remote desktop for a
moment; if another remote window grabs the focus the line could land there — that is why lines are short, fixed,
shown beforehand, and why the manual path always exists. The app never reads the remote screen.

## 3. Facade additions (`naru_drives.c`, `NaruRDP.h` "drives during a session")
- `naru_session_share_folder(s, name, path, timeout_ms)`, `naru_session_unshare_folder(s, name, timeout_ms)`,
  `naru_session_shared_folder_state(s, name)`, `naru_session_device_channel_ready(s)`, `naru_session_unicode_input(s)`.
- The UI thread only records wishes; the **protocol thread** applies them in the input drain (active state), so
  nothing races with rdpdr freeing/recreating its device manager on reconnect. 1 s settle after an rdpdr (re)connect.
  A shared folder is re-announced automatically after an auto-reconnect. State keyed by session, freed in
  `naru_session_free`.
- Hooks in `naru_session.c`: include, ChannelConnected, ChannelDisconnected, `naru_drives_drain` after
  `naru_monitors_drain`, `naru_drives_session_free`.
- At connect (`RDPSession.start`): `FreeRDP_DeviceRedirection=TRUE` (rdpdr loaded without drives — FreeRDP already
  loads it with its defaults; this guarantees it), `FreeRDP_UnicodeInput=TRUE` (only advertises; the translator
  still decides what it sends), `FreeRDP_IgnoreInvalidDevices=TRUE` — **upstream bug found by test**: an IRP for a
  drive that was just removed (Windows closing a handle) fails the rdpdr channel and drops the whole connection
  (auto-reconnect). With the setting the client answers STATUS_UNSUCCESSFUL and stays up. This also protects the
  redirection agent's external-drive hot-plug. No engine patch needed.
- Decision: the setup drive is **added on demand** (only while a flow panel is open), never at connect.

## 4. Connection to the optimizer agent's API
Connected: `HostTuning.Flow` / `HostTuningFlowModel` (runtime sets `execute`, controller sets `close`),
`HostTuningUI.makeView` (panel content), `SessionHub.shared.hostTuning`, `HostTuning.shareName` ("Naru-Setup"),
`HostTuningStore` (records/facts/observations), `HostTuning.diagnose`, `SessionObservation`, reconnect verification
(`.reconnected(obs)` once the new connection decoded ≥10 frames and shows a codec, or 10 s), `NaruOptimizer.effective`
+ `applying` at window creation when `autoAdjust` (context: HostCodecMemory HEVC, stored facts' hardware class, stored
observation, main screen size); adjusted fields shown as HUD row "Naru adjusted".
Not connected / notes: passive diagnosis text is mine (generic, plus a specific HEVC line) because the finding
strings live in NaruLibraryUI — a `HostTuningUI.findingText` hook would let the session show their wording.
Practice mode is a hidden default: `defaults write <bundle id> NaruHostTuningPractice -bool YES`.

## 5. Tests (no real host; local servers on 3531x–3535x only)
`build/hostsetup-tests/run-all.sh [--asan] [--onscreen]`
- Unit (`swift test`, virtual clock + real folders): **32/32** — exact sequences and timings, settle gate, focus
  loss (mid-line, with Win held), Esc, reconnect, disconnect, no Unicode, line limits, surrogates, every key down has
  an up; marker watcher (vnode, poll, pre-existing, settle, timeout, cancel); share folder lifecycle; clipboard
  lend/restore incl. "user copied meanwhile"; **full flows with the real `HostTuning.Flow` against the optimizer
  agent's SimHost over the real share folder**: practice apply → verify → undo (3 typed lines, no elevation), HEVC
  elevated (latch closed until the started marker, verified after simulated reconnect: caps 11.2 + HEVC → confirmed),
  UAC declined (nothing typed after the elevated line, read-back goes manual, clipboard lent then restored),
  no-Unicode server (straight to manual).
- E2E (`tests/e2e.py`, real facade `hs-client` ↔ `server/hs-server`, a copy of the redirection drive server that
  logs every KEY/UNICODE event; Python plays Windows by writing markers through rdpdr IRPs): **49/49**, and **49/49
  with an ASan build** (facade C incl. `naru_drives.c` instrumented; the static FreeRDP is not): no drive at connect;
  share/unshare; 25× add/remove; remove with a file open (+ the upstream variant that drops the connection,
  documented); session end while shared (state freed); auto-reconnect while shared (re-announced, writable);
  read line (exact keys, text, ≥1.5 s Run-dialog wait, marker + payload through the channel); elevated line
  (Ctrl+Shift+Enter, latch: next line refused, 0 events, re-opened by the marker); focus loss after 5 chars
  (Win+R, 5 chars, Esc, no Enter); Esc; never-arriving marker; server without Unicode (no input at all).
  Test server fix: drive-server.c double-freed device data on a second connection (fixed in the copy only; the
  original `build/redir-tests/server/drive-server.c` still has it).
- On-screen (`onscreen/`, small dimmed windows, app never activated): **timers 8/8** (mm-server), **panel 9/9**
  (hs-server: menu action → panel + Naru-Setup announced; no focus → refused, manual path, nothing typed; closed →
  drive removed).

## 6. Known risks
- Real Windows not tried: whether `\\tsclient\Naru-Setup` (name in DeviceData; DOS name is truncated to
  "Naru-Set") resolves; whether an elevated cmd sees `\\tsclient`; the network-location `.cmd` warning; UAC prompt
  position vs. the panel (moved to the top-right during consent).
- Remote focus is global: if a remote window steals focus between Win+R and Enter the line goes there (mitigated by
  short fixed lines, Esc, manual path; cannot be detected without reading the screen).
- The input lock is app-level (local event monitor); system shortcuts (⌘Tab) still work — focus loss then aborts.
- Passive diagnosis needs frames + 10 s; observation `fpsWhileMoving` = max fps seen (not motion-gated).

## 7. Real-host step list (orchestrator; each write step needs the user's approval)
A. Read-only (no approval beyond the usual session rules): connect Naru.app, wait 5 s, Session ▸ Remote PC
   Optimization…, "Start" (automatic). Expect: Run dialog flashes, `q.json`/`q.done` in the session folder under
   `~/Library/Application Support/Naru/HostSetup/<id>/`, review step with this PC's values. Then verify optimizer.md §8 A.
B. Practice mode (approval: writes only `HKCU\Software\NaruSetupTest`, no UAC):
   `defaults write <bundle id> NaruHostTuningPractice -bool YES`, run an apply of one item, then Undo; check the key is
   gone. Remove the default afterwards.
C. One real reversible item (approval, UAC pressed by the user): optimizer.md §8 C (`SelectTransport = 2`), then Undo.
   Watch: markers arrive from the elevated process; the latch (no keys after Ctrl+Shift+Enter until `apply.started`).

## 8. Also done in this session (coordinator requests)
- Idle wake-ups (perf2.md Requests): link-grade and adaptive-Retina timers stop while every session window is
  occluded/minimised and restart when visible (adaptive Retina resumes; counters restart); the 0.4 s clipboard poll
  also stops on app deactivation (it already stopped on resign-key; becoming key checks `changeCount` once and
  restarts it). Measured on screen (live timer state): visible 1.0 wake-ups/s (+2.5/s clipboard only while the
  session window is key), minimised/covered **1.0 → 0**. Engine stats (protocol thread, 2/s) unchanged.
- Codec recovery reconnect has its own notice: "Picture stalled — reconnecting…" / "화면이 멈춰 다시 연결하는 중…"
  (`switchDisplayMode(notice:symbol:)`).
- Pre-existing, not mine: `build/multimon-tests/chrome` no longer builds (`KeyboardTables` not in that package).

## 9. Real-host run, 2026-12-17 21:00 (orchestrator, headless `naru-remote` + `/drive:Naru-Setup`, one session)
Steps A and B of §7 done with the model's generated files typed through Win+R (unicode events), screen checked after
each Win+R. **Not through Naru.app's own flow UI** — that and step C are still open (below).
- `\\tsclient\Naru-Setup` resolves (the long share name works in the UNC path); `type … | powershell -Command -` runs
  the read script with no parse error (`q.out` empty); `q.json`+`q.done` after **6 s**.
- A `.cmd` started from `\\tsclient` by `cmd /c` shows **no security warning**; `apply.started/log/done` arrive < 1 s.
- Practice apply (2 values under `HKCU\Software\NaruSetupTest`) → exit codes 0, verified by the practice read; undo →
  all deletes 0, `practiceRoot` false afterwards. Nothing left on the host.
- Model on the real facts: class a, no block reasons, hw encoder "AMDh264Encoder", graphics 0xB0200, all 7 recommended
  items "applied", imageQuality optional (the user's 4) — as optimizer.md §8 A5 expected.
- **Two bugs found and fixed** (tests 32/32, golden updated): (1) the event query took the newest 6 of ids 162+170
  together, so six connection events (162) pushed the hardware-encoder event (170) out → host looked like "no hardware
  encoder"; now 3 per id. (2) `SOFTWARE\Microsoft\Enrollments` has placeholder providers "Deploy Authority" / "Cloud
  Authority" / "Local Authority" on this unmanaged PC → it was classified MDM-managed (writing blocked); excluded.
- Side effect to know: the typed line stays in the Run dialog's history (RunMRU, per user) and is preselected next time.
- **Step C not done**: the UAC prompt shows inside the RDP session, so the user can only press "Yes" in a visible
  Naru.app window, not in a headless test session; and the app's flow offers nothing to write on this PC (everything is
  applied). Files for it are generated by `RealHostPlanTests` (`NARU_PLAN_OUT=dir swift test --filter RealHostPlanTests`
  in build/optimizer-tests → `c-apply`, `c-undo`: `SelectTransport=2` and its delete). Needs a way to run that plan from
  the app (hidden self-test item) with the user at the window.
- Step C hook added (21:08): hidden default `NaruHostTuningSelfTest` (`HostTuning.selfTestWritesAbsentDefault`, read when
  a flow opens) makes an absent `SelectTransport` count as not set, so the flow offers exactly that one write (=2) on a
  PC where everything is applied; test `SelfTestSwitchTests`. **The default is currently ON for `app.naru.Naru`** for
  the user's step C run — remove with `defaults delete app.naru.Naru NaruHostTuningSelfTest` afterwards.
