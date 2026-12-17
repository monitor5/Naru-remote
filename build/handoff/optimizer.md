# Remote PC optimizer (HostTuning) — model, catalog, generators, flow, settings UI

Owner: optimizer agent (2026-12-17). Session-side transport (share folder, Win+R injection, marker
watching, overlay, in-session sheet) is the runtime agent's (`hostsetup-runtime.md`). Status: **model, tests and
UI done** (21:10); waiting for the runtime side to wire the sheet and for checks on the real host (§8).

## API (contract with the runtime agent — read first)

All in `NaruModel`, files under `Sources/NaruModel/HostTuning/`. Namespace `HostTuning` (enum).

- `HostTuning.shareName = "Naru-Setup"` — drive name the runtime shares (`\\tsclient\Naru-Setup`).
- `HostTuning.catalog: [HostTuning.Item]`, `HostTuning.displayOnly: [HostTuning.DisplayValue]`.
- `HostTuning.readScript(practice: Bool, share: String = shareName) -> String` — file `q.ps1`. Writes `q.json`
  (UTF-8, no BOM) then empty `q.done` into the share. Read-only.
- `HostTuning.readRunLine(share: String) -> RunLine` (`.text` ≤ 259 chars, `.elevated == false`).
- `HostTuning.parseFacts(_ json: Data) throws -> Facts`.
- `HostTuning.classify(_ facts: Facts) -> HostClass` (`.a … .f`), `HostTuning.recommendations(facts:observation:goal:) -> [Recommendation]`.
- `HostTuning.applyPlan(changes: [Change], share: String, practice: Bool) -> ApplyPlan`
  (`files: [String: Data]`, `runLines: [RunLine]` primary = one elevated `cmd /c \\tsclient\<share>\apply.cmd`,
  `directLines: [RunLine]` fallback, `commandText: String` to show).
- `HostTuning.Record`, `HostTuning.undoChanges(for: Record) -> [Change]`, `HostTuningStore` (JSON per host in app support).
- `HostTuning.SessionObservation` (plain struct the runtime fills), `HostTuning.diagnose(observation:) -> [Finding]`.
- `HostTuning.Flow` — `mutating func handle(_ event: Event) -> [Effect]`, `state`.
  Events: `.start`, `.userChose(Choice)`, `.factsArrived(Data)`, `.markerSeen(name, payload: Data?)`,
  `.timeout(name)`, `.runFailed(reason)`, `.reconnected(SessionObservation)`, `.cancel`.
  Effects: `.removeFiles([String])`, `.placeFiles([String: Data])`, `.run(RunLine)`, `.showManual(RunLine)`,
  `.waitForMarker(name:seconds:payload:)` (when the marker file appears, read the `payload` file if non-nil and send
  `.markerSeen(name, payload: data)`; on deadline send `.timeout(name)`), `.askUserToConfirmUAC`,
  `.requestReconnect`, `.saveRecord(Record)`, `.saveFacts(Facts)`, `.showResult(Result)`, `.finished`.
- `SessionHub.shared.hostTuning: HostTuningRunner?` (protocol in NaruModel) — `isConnected(profileID:)`,
  `start(kind:profileID:)`. Implemented by the session layer.
- `OptimizationGoal`, `OptimizationSettings` (`ConnectionProfile.optimization`), `NaruOptimizer.effective(...)`.
- **Sheet**: `HostTuningFlowModel` (NaruModel, `ObservableObject`: `flow`, `send(_:)`, `choose(_:)`, set `execute`
  (runs effects), `close`, optional `copy`) and `HostTuningUI.makeView(model) -> NSView` (installed by
  `LibraryController.install()` via `HostTuningViews.install()`; NaruSession calls it, does not import NaruLibraryUI).

Exact signatures: see the source; this list is kept in step with it.

### Status 20:40 — the API above COMPILES (`swift build --target NaruModel`). Notes for the runtime agent
- Files: `Sources/NaruModel/HostTuning/{HostTuningCore,HostTuningCatalog,HostTuningFacts,HostTuningScripts,
  HostTuningRecommend,HostTuningRecord,HostTuningFlow,HostTuningRunner,NaruOptimizer}.swift`.
- `readRunLine(share:)` returns a `RunLine` (`.text`, `.elevated`, `.marker`), not a String.
  Text: `cmd /c type \\tsclient\<share>\q.ps1 | powershell -NoProfile -Command - > \\tsclient\<share>\q.out 2>&1`.
- Flow: `var flow = HostTuning.Flow(kind:hostKey:share:practice:goal:observation:records:)`;
  `flow.handle(.start)` → step `.explain`; then `.userChose(.startAutomatic | .startManual)`.
  Read `flow.step`, `flow.facts`, `flow.visibleRecommendations`, `flow.selection`, `flow.plan`, `flow.result`,
  `flow.manualLine`, `flow.conflicts`, `flow.blockReasons` for the views.
- Effects to execute, in order: `.removeFiles`, `.placeFiles`, `.run(line)` (type into Win+R; Enter, or
  Ctrl+Shift+Enter if `line.elevated`), `.showManual(line)` (don't type; show + copy), `.askUserToConfirmUAC`
  (stop injecting, show "press Yes on the remote screen"), `.waitForMarker(name:seconds:payload:)` (one wait at a
  time; a new one replaces the old), `.stopWaiting`, `.saveRecord(r)` → `HostTuningStore.shared.save(record:)`,
  `.saveFacts(f)` → `HostTuningStore.shared.saveFacts(f, hostKey:)`, `.requestReconnect`, `.showResult`, `.finished`.
- Report `.runFailed(reason)` if typing is impossible (no focus, …): the flow switches to the manual path.
- Host key: `HostTuning.hostKey(host:port:)` (= `HostCodecMemory.hostKey`).
- `SessionHub.shared.hostTuning: HostTuningRunner?` — protocol `isConnected(profileID:)`, `start(kind:profileID:)`
  (`@MainActor`). Please set it from the session layer.
- Practice mode: pass `practice: true` to the Flow; all catalog paths go to `HKCU\Software\NaruSetupTest\<alias>`,
  run lines are not elevated (no UAC).

## Progress (newest last)
- M1 (20:45): model + catalog + generators + parser + rules + record/undo + store + passive diagnosis + flow +
  NaruOptimizer, `ConnectionProfile.optimization`, `SessionHub.hostTuning`. Tests `build/optimizer-tests`
  (`swift test`): 32/32 pass, incl. simulated-host flow tests. Next: settings UI + flow views + strings + screenshots.
- M2 (21:10): settings section + flow sheet (SwiftUI), 158 strings en+ko, offscreen screenshots in 4 variants,
  whole package `swift build` passes, tests 32/32.

## 1. What was built

| Piece | File |
|---|---|
| Types: `ValueRef`, `ValueState`, `Change`, `RunLine`, `ApplyPlan` | `Sources/NaruModel/HostTuning/HostTuningCore.swift` |
| Catalog (8 writable items, 8 display-only values, extra reads) with sources | `HostTuningCatalog.swift` |
| `Facts`, tolerant `parseFacts`, `classify` / `hardwareClass` / `blockReasons` | `HostTuningFacts.swift` |
| `readScript`, `readRunLine`, `applyPlan` (apply.cmd + direct lines), `parseApplyLog` | `HostTuningScripts.swift` |
| `SessionObservation`, `diagnose`, `recommendations` (rules §5.3 + battery) | `HostTuningRecommend.swift` |
| `Record`, `makeRecord`, `verify`, `undoChanges`, `undoPlan` (conflicts), `HostTuningStore` | `HostTuningRecord.swift` |
| `Flow` state machine | `HostTuningFlow.swift` |
| `HostTuningFlowModel`, `HostTuningUI.makeView` | `HostTuningFlowModel.swift` |
| `HostTuningRunner` protocol (+ `SessionHub.hostTuning` property) | `HostTuningRunner.swift`, `SessionHub.swift` (+2 lines) |
| `OptimizationGoal`, `OptimizationSettings`, `NaruOptimizer` | `NaruOptimizer.swift`; `ConnectionProfile.swift` (+4 lines: `optimization`) |
| Settings section "Remote PC Optimization" (Performance tab; UDP toggle moved here with its caveat) | `Sources/NaruLibraryUI/HostTuning/RemotePCOptimizationSection.swift`, `ProfileEditor.swift` (section inserted, old UDP toggle removed) |
| Flow sheet views | `HostTuningFlowView.swift` |
| Strings en / ko | `HostTuningStrings.swift`, `HostTuningKorean.swift`; `Strings.swift` `tr` also consults `HostTuningKorean.table` |
| Factory install | `LibraryController.install()` (+1 line) |

## 2. Catalog — confirmed semantics (primary sources, checked 2026-12-17)

Raw research notes (quotes, all URLs): `/private/tmp/claude-501/s/040464070820/scratchpad/optimizer/policy-research.md`
(scratch; the essentials are here). admx.help was down; the ADMX was read from Microsoft Learn's Policy CSP
ADMX_TerminalServer page and verbatim TerminalServer.admx/.adml copies on GitHub. All values REG_DWORD under
`HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services` unless noted.

### Writable items (`HostTuning.catalog`)

| ID | Value(s) → data | Meaning (source) | Takes effect | Notes |
|---|---|---|---|---|
| `hwgpu` | `bEnumerateHWBeforeSW` → 1 | "Use hardware graphics adapters for all RDS sessions": 1 = hardware renderer, 0 = Basic Render Driver; **absent on a client SKU = hardware** (ADMX) | restart (AVD GPU doc) | absent on Client edition counts as "in use" |
| `hwenc` | `AVCHardwareEncodePreferred` → 1 | Current ADMX on/off: 1 = hardware, falls back to software on error; absent = always software. Old 1607 ADMX: 1 = "Always attempt" (2/3 = vGPU variants) — 1 is right for both | restart (AVD) | |
| `avc444` | `AVC444ModePreferred` → 1 | "Prioritize H.264/AVC 444": used when both sides support it (RDP 10) | restart (AVD) | 0/absent meaning not stated by ADMX |
| `fps60` | `HKLM\SYSTEM\…\Terminal Server\WinStations\DWMFRAMEINTERVAL` → 15 | 60 fps maximum (KB 2885213); otherwise capped at 30 | **restart** (KB) | a cap, not a guarantee |
| `hevc` | `HKLM\System\…\Terminal Server\AllowReverseConnectGraphicsCaps` → 1 and `HEVCModePreferred` → 1 | **Undocumented** (FreeRDP #13833 + our measurement): server picks 11.x caps and HEVC | new connection (measured) | experimental; build ≥ 26100; #13833: on Server 2022 / 23H2 `HEVCModePreferred=1` dropped the session at the first frame → `notApplicable(buildTooOld)` below 26100. Microsoft's own `HEVCHardwareEncodePreferred` is AVD-only, reported no effect on 26H2 → display-only |
| `udp` | `SelectTransport` → 2 | "Select RDP transport protocols": 1 = TCP only, 2 = UDP or TCP (default); absent = RDP chooses (current ADMX offers only 1/2) | not stated | recommended only when the PC says "TCP only" (1); absent/0/2 = satisfied |
| `compression` | `MaxCompressionLevel` → 3 | "Configure compression for RemoteFX data": 0 none, 1 MPPC (less memory), 2 NCRUSH (balanced), 3 XCRUSH (less bandwidth); absent = server default | not stated | optional; recommended only for goal smooth/low-spec on a slow link; n/a on class D |
| `imageQuality` | `ImageQuality` → 2 | "Configure image quality for RemoteFX Adaptive Graphics": **1 Lossless, 2 High, 3 Medium, 4 Low**; absent = Medium. AVD's 4:4:4 recipe = AVC444 + High | restart (AVD 4:4:4 doc) | optional; recommended for goal sharp. The user's PC has **4 (Low)** |

### Display-only (`HostTuning.displayOnly`) — read and shown with the reason, never written

| Value | Meaning | Why not written |
|---|---|---|
| `GraphicsProfile` | 1 server scalability, 2 system chooses, 3 minimum bandwidth; absent = adapts | meaning confirmed, effect on H.264 sessions undocumented; default already adapts (user's PC: 3) |
| `VisualExperiencePolicy` | 1 rich multimedia, 2 text ("Optimize visual experience for RDS sessions") | Windows 7 / 2008 R2-only policy (ADML: "deprecated Win8+") |
| `VGOptimization_CaptureFrameRate`, `VGOptimization_CompressionRatio` | 1 highest, 2 medium, 3 lowest ("Optimize visual experience when using RemoteFX") | Windows 7 / 2008 R2 only |
| `fEnableVirtualizedGraphics` | "Configure RemoteFX" (7/2008R2) or "Enable RemoteFX encoding for clients designed for 2008 R2 SP1" (legacy RDP 7.1 codec) | legacy; RemoteFX vGPU removed 2021 (KB4570006). User's PC has 1 and still gets AVC444v2 (measured) |
| `fEnableWddmDriver` | 1 WDDM, 0 XDDM | ADMX "supported on" Windows 10 1903–2004 only; XDDM removed in 21H1; restart needed. Never write 0. User's PC has 0 |
| `HEVCHardwareEncodePreferred` | AVD template only | no effect on plain Windows 11 (#13833) |
| `…\Terminal Services\Client\fClientDisableUDP` | 1 = TCP only for Windows' **own client** | irrelevant for connections to the PC |

Extra reads (facts): `fDenyTSConnections`, `RDP-Tcp\PortNumber`, UAC `EnableLUA` / `ConsentPromptBehaviorAdmin` /
`PromptOnSecureDesktop`, firewall rules `RemoteDesktop-UserMode-In-UDP` / `-TCP` (read only, via `Get-NetFirewallRule`;
rule name from community sources, not Microsoft — verify on the host). Firewall changes stay out of scope; the sheet
shows "Off — UDP is blocked (Naru does not change the firewall)" if the rule is disabled.

Event evidence: RdpCoreTS/Operational 170 = "AVC hardware encoder enabled" (Microsoft AVD doc), 162 = graphics
version / profile ("Initial profile 2048" = AVC444 per the 2016 RDS blog). Read via `Get-WinEvent` `.Properties`
(locale independent); the property ORDER is a guess (see §8).

## 3. Generated commands (golden files `build/optimizer-tests/Tests/HostTuningTests/Golden/`)

- Read (Win+R, not elevated, 109 chars): `cmd /c type \\tsclient\Naru-Setup\q.ps1 | powershell -NoProfile -Command - > \\tsclient\Naru-Setup\q.out 2>&1`
  — the measured method (no script file executed → execution policy irrelevant).
- `q.ps1` rules (tests enforce): ASCII only (stdin is read in the OEM code page); **every statement on one line**
  (stdin mode runs line by line; balanced braces/quotes per line); read-only registry access via
  `RegistryKey.OpenBaseKey(..., Registry64).OpenSubKey(path)` (no write APIs, no `Set-`/`New-`/`Remove-`, no `reg add`);
  each part wrapped in `T 'name' { … }` so one failure only adds to `errors`; output `ConvertTo-Json -InputObject $R
  -Depth 6 -Compress` → `[IO.File]::WriteAllText(..., New-Object System.Text.UTF8Encoding($false))`, then `q.done`.
  PowerShell 5.1 only syntax. Admin detection: `whoami /groups /fo csv` contains S-1-5-32-544 (works for split tokens,
  where `IsInRole(Administrator)` is False — as in `hevc-pre.txt`).
- Write: `apply.cmd` (CRLF) = `@echo off`, `set "S=\\tsclient\Naru-Setup"`, `>"%S%\apply.started" echo started`,
  per change `reg add|delete … >nul 2>&1` + `>>"%S%\apply.log" echo add %errorlevel% <id>`, `>"%S%\apply.done" echo done`.
  Run line: `cmd /c \\tsclient\Naru-Setup\apply.cmd` with Ctrl+Shift+Enter (elevated) — practice mode: Enter.
- Fallback `directLines`: `cmd /c reg add … & reg add …` split ≤ 259 chars (+ `& echo.>\\tsclient\…\directN.done`
  when it fits). For HEVC the two values fit in one 251-char line — exactly what was run by hand on 2026-12-17.
- Practice mode: `HKLM\<policy key>` → `HKCU\Software\NaruSetupTest\Policy`, Terminal Server →
  `…\TerminalServer`, WinStations → `…\WinStations`. Undo deletes `HKCU\Software\NaruSetupTest` if Naru created it.

## 4. Rules

Classes (§5.3): F = Home (`EditionID` starts with "Core"); E = any block reason (domain-joined, Entra/enterprise-
joined, MDM provider other than `WMI_Bridge_Server`/`Local*`, not an Administrators member); A = event 170 seen;
B = real GPU (remote-display / basic / virtual adapters filtered by name); C = no GPU and ≥ 8 cores and > 8 GB;
D = otherwise (≤ 4 cores, ≤ 8 GB, or unknown — the cautious case).

Per item: unreadable value → n/a; already satisfied → applied (or **pendingRestart** if a restart item was written
by Naru after `LastBootUpTime`). Otherwise: hwgpu/hwenc recommended with a GPU, n/a without; avc444 recommended
(A/B), optional on C, battery, goal smooth/low-spec, n/a on D; fps60 recommended on A, optional on B (encoder
unconfirmed), C, battery, low-spec, n/a on D; hevc n/a below 26100 or without GPU, **recommended only on A with a
desktop above the H.264 envelope** (and goal ≠ sharp), else optional; udp recommended (only reached when TCP-only);
compression/imageQuality as in §2. Battery = `Win32_Battery.BatteryStatus == 1` (discharging).

Passive diagnosis (`diagnose`, statistics only, wording "Possibly:/Likely:"): large desktop without a video codec →
`noHEVCForLargeDesktop` (hevc); caps 10.x + AVC420 → `avc444Off`; moving fps 24–32.5 → `fpsCappedAt30`; < 20 fps with
fast decode and low RTT → `softwareEncoding`; RTT ≥ 100 / reconnects ≥ 2 / < 2 Mbit/s → `poorLink` (goal smooth);
TCP with RTT ≥ 60 → `udpMayHelp`; informational `softwareDecode`, `hevcActive`.

Naru side (`NaruOptimizer`): applied only when `optimization.autoAdjust` and goal ≠ custom (default goal balanced,
notify on, auto-adjust off). Balanced follows the host: class D → low-spec, RTT ≥ 100 or reconnects ≥ 2 → smooth.
| goal | codec | large desktop | effects | interpolation |
|---|---|---|---|---|
| sharp | avc444 (hevc if large and host sends HEVC) | native | all on | off |
| balanced | avc444 (hevc if large and host sends HEVC) | native if HEVC else preferH264 | wallpaper on, menu anims off | off |
| smooth | hevc if host sends it else avc420 | as balanced | wallpaper/menu anims off | auto |
| lowSpec | avc420 | preferH264 | wallpaper/themes/menu anims/window drag off | auto |
UDP is never changed by a goal (explicit toggle, default off, caveat shown). Compression: FreeRDP's default (on,
level RDP 6.1) for every goal — the server's `MaxCompressionLevel` picks; no `/compression*` arguments are emitted.
"Use These Settings Above" writes a preset into the profile once (user-triggered).

## 5. Safety principles → where enforced
1. reads/writes separate: read script has no write API (test); writes only after `.confirm`. 2. UAC: flow emits
`.askUserToConfirmUAC` and only waits for markers; nothing answers the prompt. 3. previous values first:
`.saveRecord` precedes `.run` (test checks the registry was untouched at save time). 4. reg.exe only (test on
apply.cmd lines). 5. shown = executed: confirm step shows `plan.commandText` (+ Win+R line) built from the same plan.
6. managed PCs: block reasons → every item `.blocked`, `reviewChanges` ignored (test). 7. experimental label for `hevc`.
8. no credentials: non-admin → blocked. 9. no restarts: restart items reported as "after restart" / `pendingRestart`.

## 6. Tests — `cd build/optimizer-tests && swift test` → 32/32 pass
Package with `Sources/NaruModel` → relative symlink. Fixtures A (the user's PC, hand-converted from `hevc-pre.txt` +
DWMFRAMEINTERVAL=15; CPU name and RAM are invented — not in the source), B (laptop, NVIDIA, on battery, 26100),
C (VM, 16 cores, 22631, TCP-only policy), D (4 cores / 8 GB), E (domain + MDM), F (Home).
Covered: goldens (q.ps1, practice q.ps1, read line, apply-hevc.cmd and lines), 259-char limit for every line incl.
all-items/undo plans, ASCII/one-line/read-only script checks, apply.cmd line whitelist, parser tolerance (BOM,
unwrapped arrays, numbers as text, negative DWORD, errors → unreadable), Codable round trips, classes A–F,
recommendation table incl. "user's PC = all applied", pendingRestart, diagnosis, presets, profile decoding without
`optimization`, store round trip. **Simulated host** (`SimHost.swift`): registry + share + an executor that parses our
own generated `reg`/`.cmd`/read-script text; flows: practice full loop (read → apply → verify → undo → registry back
to the original, test key removed, HKLM untouched), HEVC setup with reconnect success / failure → undo, marker never
arrives → manual path, corrupt q.json, cannot type → manual, UAC declined → applyNotConfirmed → retry, elevated cmd
cannot reach the share → direct lines, partial apply (exit code 1) → undo only what was written, value changed by
someone else before undo → conflict left alone / forced, nothing to undo, blocked host never elevates, cancel,
stale `q.done` ignored.

## 7. Screenshots (offscreen, temp store, no window shown)
Harness: `/private/tmp/claude-501/s/040464070820/scratchpad/optimizer/shots` (`swift build`, then
`.build/debug/TuningShots out light|dark [-AppleLanguages "(ko)"]`); 17 views × 4 variants in `out/`, all looked at.
Copies: `build/handoff/shots/optimizer-*.png` (section connected/not connected, explain, manual, review A, blocked,
confirm, press-Yes, not confirmed, reconnect offer, HEVC not used, restart result, undo with conflict).
Known: the review list is long (scrolls inside the 620×560 sheet); default-button highlight does not show offscreen.

## 8. What the orchestrator must verify on the real host (in this order; each write step needs the user's OK)
**A. Read-only (no approval needed beyond the usual input rules):**
1. Put `q.ps1` (from `HostTuning.readScript(practice: false)`, or the golden file) into the shared folder and run the
   read line by Win+R. Expect `q.json` + `q.done` within ~10–20 s; `q.out` empty or only harmless output.
2. Check in `q.json`: `os.build = "26300"`, `ubr = 10251`; `computer.partOfDomain = false`; `join` keys present
   (dsregcmd output parsed — if `join` is `{}`, dsregcmd's labels differ: note it); `mdm.providers` (expect `[]` or
   only local ones — **if a provider shows up on this personal PC, add it to the exclusion in `Facts.mdmManaged`**);
   `user.adminMember = true`, `user.elevated = false`; `gpus` incl. "AMD Radeon 780M Graphics"; `battery`;
   `lastBoot` parseable.
3. **events**: property order of 170 and 162 (fixture assumes 170 = ["1","AMDh264Encoder","DAUSE-PC"],
   162 = ["657153","2","1","2048","DAUSE-PC"]). If different, adjust `Facts.hardwareEncoderName` / `lastGraphicsVersion`
   and fixture A. If `events` is missing and `errors` mentions access, the log is not readable without admin
   (wevtutil worked on 2026-12-17, so expected to work).
4. **firewall**: whether `Get-NetFirewallRule` works non-elevated and the rule names exist.
5. `values`: DWORDs as numbers, the HEVC pair now present (=1), `kind` strings "DWord". Feed the file to
   `HostTuning.parseFacts` → `recommendations(goal: .balanced)` must give hwgpu/hwenc/avc444/fps60/hevc/udp/compression
   = applied, imageQuality optional (the user's ImageQuality=4).
6. Check that `type … | powershell -Command -` accepted every one-line statement (no parse errors in `q.out`).
**B. Practice mode (user approval: it writes under HKCU\Software\NaruSetupTest only, no UAC):**
7. Run a practice Flow (`practice: true`, kind `.applyRecommended`), select an item, apply: `apply.cmd` runs
   non-elevated; expect `apply.started`, `apply.log` with exit codes 0, `apply.done`, verify read matches.
   Check whether the `.cmd` on `\\tsclient` triggers an "Open File – Security Warning" (design question 3).
8. Undo → `HKCU\Software\NaruSetupTest` gone (`reg query` it), record marked undone.
**C. One real reversible item (explicit user approval, elevated, UAC by the user):**
9. Every recommended item is already applied on this PC, and `imageQuality` would change the user's deliberate 4,
   so it is not a good test. Best candidate: **write `SelectTransport = 2`** (currently absent;
   2 is the documented default behaviour, so no functional change; the flow treats "absent" as already satisfied, so
   build it with `HostTuning.applyPlan(changes: [Change(item: .udp, ref: <policy>\\SelectTransport, from: .absent,
   to: .dword(2))], share:, practice: false)` and a `makeRecord`) via the normal elevated path: confirms that an
   elevated cmd reaches `\\tsclient` (apply.started/apply.done arrive) and that UAC flow works; then Undo (deletes it).
   If the markers do not arrive but the value is written → elevated processes cannot see the share: then the
   fallback is direct lines + read-back (already implemented).

## 9. Open questions / requests
- Runtime agent: execute effects as listed in the API section; on connect fill `SessionObservation` and call
  `HostTuning.diagnose` when `profile.optimization.notifyOnConnect`; connect with
  `NaruOptimizer.applying(NaruOptimizer.effective(profile:context:), to: profile)` (context: `HostCodecMemory.shared
  .sendsHEVC`, stored facts' `hardwareClass`, the requested desktop size, stored observation) and show
  `effective.adjusted` in the connection info; save observations with `HostTuningStore.shared.saveObservation`.
- Session menu entries "Remote PC Optimization…" / "H.265 (HEVC) Setup…" → `start(kind:)` (runtime agent's files).
- Restart timing for hwgpu/hwenc/avc444: Microsoft says restart (AVD); not measured on a client PC (the HEVC pair
  needed none). If measured as "new connection", change `takesEffect` in the catalog.
- `imageQuality=4` on the user's PC (Low) while getting AVC444v2: effect of ImageQuality on AVC sessions unmeasured.
- MDM exclusion list and event property order: see §8 A.
- `L10n.fieldUDP`/`fieldUDPCaption` are now unused (the toggle moved to the optimizer section); left in place.
