# Multi-monitor design (Naru): one RDP session across several Mac displays

STATUS (2026-12-17 ~10:00 KST): **"All displays" mode (`MonitorMode.all`) done** — model, MonitorPlan,
editor, controller; 52/52 unit tests, local end-to-end 29/29 offscreen (hidden windows), phase-2b
`windowed` regression 22/22. On-screen part added to `onscreen/run-all.sh` (`all-displays`, ≈ 5 s).
Read **§15**.

STATUS (2026-12-17 ~09:35 KST): **phase 2b (windows / renderer / input) implemented and verified
offscreen; on-screen items pending** (the Mac screen was locked from 09:13). Read **§14** first:
B1–B5 done, B6 partial (interpolation decided: off in multi-monitor; HDR per view not started),
B7 done offscreen + batch script `build/multimon-tests/onscreen/run-all.sh` for the on-screen part.
Engine fix (Suppress Output during reactivation) done (§14.5). H.264 envelope / native-resolution
policy done for single and multi (§14.4).

STATUS (2026-12-17 ~08:45 KST): **phase 2a (engine side) done** — C API, acceptance logic,
framebuffer contract, a multi-monitor test server, naru-probe options, local end-to-end
verification AND verification against a real Windows 11 host. Details: **§13** (read it before
§4/§6, which are the phase-1 design). **Phase 2b (windows/renderer/input) is the next step: §8**
is its exact ordered plan against the code as of 08:45.

STATUS (2026-12-17, phase 1 landed): geometry, per-monitor layout model, MonitorPlan,
display observer, settings-UI layout editor and notch verification are in the tree and build;
phase 2 (engine C API, windows, renderer/input) waits for the renderer/engine rework — exact
patch plan in §8. Nothing under `Sources/NaruEngine`, `MetalRenderer.swift`,
`MetalDesktopView.swift`, `SessionWindowController.swift`, `RDPSession.swift`, `patches/` or
`Frameworks/` was changed.

Artifacts (all in `build/multimon-tests/`):
| What | Path |
|---|---|
| Geometry module (pure Swift, no AppKit/FreeRDP) | `geom/Sources/NaruMultiMon/MultiMonitorLayout.swift` |
| Its tests (XCTest, `cd geom && swift test`) | `geom/Tests/NaruMultiMonTests/MultiMonitorLayoutTests.swift` |
| Display probe (prints NSScreen/CG facts) | `screens.swift` |
| Window prototype + capture checker | `prototype/proto.swift`, `prototype/check.swift`, `prototype/captures/` |
| C test client (FreeRDP + multi-monitor GCC + Display Control) | `server-test/mmclient.c` |
| Server-test logs, test-server hack | `server-test/logs/`, `server-test/shadow-disp-union.diff` |

## TL;DR

- **Model:** one RDP connection, one remote desktop spanning N remote monitors; N borderless
  Mac windows (one per chosen display), each drawing its monitor's sub-rectangle of the shared
  desktop. The existing `SessionWindowController` stays the owner of the session ("primary");
  the other displays get lightweight `MonitorWindow`s. Single-window mode is the N = 1 case and
  keeps today's code path.
- **Geometry** is a tested pure function (`MultiMonitorLayout.compute`): Mac points → RDP
  pixels per monitor (backing scale per display), adjacency-preserving placement for mixed
  scales, the notch band left out, all MS-RDPBCGR / MS-RDPEDISP limits enforced.
  36 tests (incl. 4000 random arrangements, MonitorPlan, model, observer) pass.
- **Engine:** two additive C calls (`naru_session_set_monitors` before connect,
  `naru_session_set_monitor_layout` live), a caps getter and one appended callback
  (`monitor_layout`). FreeRDP already does the protocol work; verified on the wire.
- **Layout changes at runtime work over Display Control** (3-monitor layouts with negative
  coordinates sent and parsed by the server, verified). Without Display Control: reconnect.
- **Fallback when the server keeps one monitor:** collapse to one window on the primary display
  and say so. Decide on the desktop size the server really sets, never on the Monitor Layout
  PDU (the FreeRDP server echoes the client's monitors even when it ignores them: verified).
- **Verified locally:** geometry; GCC monitor blocks + Display Control PDUs on the wire;
  a spanning framebuffer of 7680x4742 / 7952x2582 through gdi with dirty rects; per-display
  windows lining up pixel-exactly with the computed layout on the real displays; one display
  link per view running at 120 Hz on the built-in and 60 Hz on the external at the same time.
- **Not verified:** any Windows / xrdp / GNOME host (real multi-monitor sessions, per-monitor
  DPI, ResetGraphics monitor coordinates, Windows' answer to a mixed-scale layout), HDR,
  interpolation, hot-plug during a session.

---

## 1. Session model

**Decision:** keep `SessionWindowController` as the session owner ("primary controller") and add
secondary, lightweight `MonitorWindow`s that share its renderer. Do not first extract a
window-independent session object.

Why:
- The controller already owns everything that is per session and must stay single: `RDPSession`,
  state/overlay, credential and certificate sheets, reconnect, clipboard poll, HUD, adaptive
  Retina, Display Control timers, tabs and autosave. A secondary window needs none of it, only:
  a view, a source rect, input forwarding and its own display link.
- The renderer and view are being rewritten right now (GPU zero-copy path). Extracting a session
  object would touch the same lines. The primary/secondary split needs only a small, well-defined
  renderer interface (§5) that the rewrite can provide.
- N = 1 is exactly today's code: no secondary windows, the view's source rect is the whole
  desktop, aspect-fit mapping as now. Nothing changes for single-window users.

Shape:
- `SessionWindowController` gains `var monitorLayout: RemoteLayout?` and
  `var secondaryWindows: [MonitorWindowController]`. In multi-monitor mode its own window becomes
  the window of the remote primary monitor (style mask switched to borderless, frame = that
  monitor's source rect; on leaving, the titled style and the autosaved frame come back). A tabbed
  window is first detached from its tab group (`moveTabToNewWindow`).
- `MonitorWindowController` (new file, `Sources/NaruSession/MonitorWindowController.swift`): a
  borderless `NSWindow` subclass that can become key, one `MetalDesktopView` in "monitor mode"
  (`sourceRect` set, 1:1 mapping, no aspect-fit), forwarding input to the primary's
  `inputSession`, focus/key events to the primary (`DesktopViewHost`).
- Overlays (connecting/disconnected), sheets and the HUD stay on the primary window.
  Secondary windows show black plus the last frame while not connected.

## 2. User-facing modes, profile fields, runtime behaviour

### Profile model (landed: `Sources/NaruCore/ConnectionProfile.swift`)
An explicit per-profile layout, one entry per remote monitor (or per display for split ones):
```swift
public enum MonitorMode: String { case single, multi }      // DisplaySettings.monitorMode, default .single
public var monitors: [MonitorEntry] = []                    // DisplaySettings.monitors
public var useNotchArea: Bool = false                       // DisplaySettings.useNotchArea
public var usesMultipleMonitors: Bool                       // multi && followWindow && !monitors.isEmpty

public struct MonitorEntry: Codable, Hashable, Identifiable {
    public enum Form: String { case fullScreen, window }
    public var id: UUID
    public var displayUUID: String     // CGDisplayCreateUUIDFromDisplayID
    public var displayName: String     // shown while the display is absent
    public var form: Form              // borderless full display, or a titled resizable window
    public var columns: Int            // fullScreen: 1...3 side-by-side remote monitors on the display
    public var windowWidth/Height: Double?   // window: content size in points (nil = 2/3 of the display)
    public var isPrimary: Bool         // remote main monitor (taskbar)
}
```
Tolerant decoding (tested): missing keys → defaults (old profiles load as `.single`); an
unknown mode/form → `.single`/`.fullScreen`; `columns` clamped to 1...3; an unreadable entry is
dropped, not the profile (`FailableDecodable`).

**Which forms, and why**
| Form | Offered | Reason |
|---|---|---|
| Full display (borderless) | yes | the main multi-monitor case; pixel-exact per display |
| Window on a display (titled, resizable) | yes | windowed multi-monitor (requirement); resizing = that monitor's Display Control size |
| One display split into 2–3 side-by-side remote monitors | yes (full screen only) | sound for RDP: each column is an ordinary remote monitor (Windows snaps/maximises per monitor, taskbar per monitor) — useful for a 4K/ultrawide panel; equal columns keep geometry trivial and touching |
| Rows / unequal splits | no | rarely useful on 16:9 panels; bezel-less split already covered by columns |
| A remote monitor of a chosen size inside a full-screen display (letterboxed) | no | that is what the window form is for; letterboxing wastes pixels |
| Several windows on one display | model allows (two window entries), editor offers one per display | keeps the editor simple; MonitorPlan places such windows side by side |
| Full screen + window on the same display | no | the window would be hidden; MonitorPlan skips the later entry |
Default stays `.single` (today's single window/full screen).

**Windowed geometry (decision):** a windowed monitor's remote position comes from its
**display's place in the arrangement** (the window stands in for its display; its content size
is the monitor size), not from where the window currently sits. Reason: moving a window must not
re-lay-out the remote desktop on every drag (each relayout makes Windows move windows/icons);
the user thinks "this monitor lives on that display". Only a **resize** (debounced like today's
0.6 s) or moving the window **to another display** (after the drag ends) sends a new layout.
`MonitorPlan` passes the current window sizes in; tested: resizing one window changes only that
monitor's size.

**Fallback rules for absent/re-arranged displays** (`MonitorPlan.make`, tested; also shown in
the editor):
- full-screen entry, display absent → skipped until it is back (editor: “Not connected — skipped
  until it is back.”)
- window entry, display absent → the window opens on the Mac main display (“…the window opens on
  the main display.”)
- conflicting entries (2× full screen, or window + full screen on one display) → later one skipped
- primary absent / none / several → the entry on the Mac main display, else the first usable
- nothing usable → one window as today (`.nothingUsable`)
- re-arranged displays need nothing: the arrangement is read live, only UUIDs are stored.

### Settings UI (landed: `Sources/NaruLibraryUI/DisplayChooser.swift`, Display tab)
- “Use”: One window (as now) / Several remote monitors — disabled with an explanation under
  “Fixed size” (a saved layout is kept, marked unused), never silently overridden.
- Arrangement miniature of the **current** displays (live, see §11): each display shows its use
  (empty = not used, filled = full screen with column dividers, inner window = window), the remote
  main monitor carries a taskbar strip; clicking a display cycles full screen → window → not
  used. “Refresh Displays” button beside it.
- Per connected display: Not used / Full screen / Window; Full screen → “Remote monitors: One /
  2 side by side / 3 side by side”; Window → width × height in points (placeholder 2/3 of the
  display).
- Remembered but absent displays: separate dimmed rows with a “Not connected” badge and the
  fallback rule, “Forget” removes them; they are never drawn in the miniature; the primary picker
  says “— Not connected” for them.
- “Remote main monitor” picker; summary “Remote monitors: N. Not connected now: M.”
- “Use the area beside the camera notch” (own section, shown when a notched display is connected
  or the option is on; applies to single and multi full screen) — §10.
- Validation: multi with no display → “Choose at least one display, or use one window.”
- Screenshots looked at (light/dark × en/ko): `build/multimon-tests/editor-shots/`
  (`display-single-*`, `display-multi-{1,2,3}-*` = original 3-display desk injected as a fixture,
  `display-live-{1,2}-*` = the live hardware, `display-multi-fixed-*`).

### UI strings (landed, en / ko in Strings.swift / KoreanStrings.swift)
| Key | English | 한국어 |
|---|---|---|
| section.displays | Displays | 디스플레이 |
| field.displays | Use | 사용 방식 |
| displays.single / .multi | One window (as now) / Several remote monitors | 창 하나(현재와 같음) / 여러 원격 모니터 |
| displays.needsFollow(.Inactive) | Several remote monitors need “Follow the window size”. / The saved monitor layout is kept but not used: … | 여러 원격 모니터를 쓰려면 “윈도우 크기에 맞춤”이어야 합니다. / 저장된 모니터 배치는 보관되지만 사용되지 않습니다. … |
| display.use.off/full/window | Not used / Full screen / Window | 사용 안 함 / 전체 화면 / 창 |
| display.columns, .one, .n | Remote monitors / One / %d side by side | 원격 모니터 / 1개 / %d개 나란히 |
| display.windowSize | Window size | 창 크기 |
| displays.primary (+caption) | Remote main monitor — Gets the taskbar. Click a display in the picture… | 원격 주 모니터 — 작업 표시줄이 표시됩니다. … |
| display.absent.full / .window | Not connected — skipped until it is back. / … the window opens on the main display. | 연결되어 있지 않음 — 다시 연결될 때까지 건너뜁니다. / … 창이 주 디스플레이에 열립니다. |
| display.notConnected, display.forget | Not connected, Forget | 연결 안 됨, 지우기 |
| displays.refresh (+help) | Refresh Displays | 디스플레이 새로 고침 |
| displays.summary / summaryAbsent | Remote monitors: %d. / Not connected now: %d. | 원격 모니터: %d개. / 지금 연결되어 있지 않음: %d개. |
| displays.notch (+caption) | Use the area beside the camera notch — Full screen on the built-in display also uses the strips beside the camera, behind the hidden menu bar. A small part of the remote screen at the top centre is under the camera and cannot be seen. | 카메라 노치 옆 영역 사용 — 내장 디스플레이의 전체 화면이 카메라 양옆, 숨겨진 메뉴 막대 자리까지 사용합니다. 원격 화면의 위쪽 가운데 일부는 카메라에 가려 보이지 않습니다. |
| validation.displays | Choose at least one display, or use one window. | 디스플레이를 하나 이상 선택하거나 창 하나를 사용하십시오. |
Session-side strings (phase 2): Use All Displays / Use One Window (⌃⌥⌘D), Full Screen ↔ Windows
(⌃⌥⌘F in multi mode), notices for single-monitor servers / changed displays / reconnect needed
(texts in the previous revision of this table, unchanged).

### Entering/leaving at runtime; full screen ↔ windowed
- Multi-monitor on/off at runtime (⌃⌥⌘D) and **full screen ↔ windows** (⌃⌥⌘F, which in multi
  mode switches every entry's form for this session) without reconnecting: both only change the
  layout → one Display Control PDU (verified that live multi-monitor layouts are accepted, §6);
  without Display Control → reconnect offer. Mixed forms (one display full screen, another a
  window) are just entries with different forms.
- **Single-monitor full screen (recommendation, not changed):** with “Displays have separate
  Spaces” off (this Mac), native full screen blanks the other displays. Recommend the same
  borderless full-screen window for single-monitor sessions when
  `NSScreen.screensHaveSeparateSpaces == false` (keep native full screen when it is on, where it
  behaves well and gives a Space). It also makes the notch option (§10) work for single sessions.

### macOS window behaviour
- **Borderless windows, not native full screen.** Measured on this Mac:
  `NSScreen.screensHaveSeparateSpaces == false` ("Displays have separate Spaces" off). In that
  mode a native full-screen window blanks every other display, so native full screen cannot give
  N full-screen windows. Borderless windows at each display's frame work in both Spaces modes.
  `NSApp.presentationOptions = [.autoHideMenuBar, .autoHideDock]` while a session window is key;
  `[]` when not. (Verified: options take effect only while the app is active; in the first
  prototype run the app was not active and the menu bar of another app stayed on top of the
  external display's top 24 pt.)
- **Notch / menu bar on the built-in display:** the remote monitor on a notched panel is the area
  below the camera housing (`frame` minus `safeAreaInsets.top` = 38 pt here: 2056x1291 pt →
  4112x2582 px), the same area macOS full screen uses. The menu bar lives in that band, so it
  never covers the remote desktop. `useNotchArea` (off by default) uses the full 1329 pt.
- Spaces: with separate Spaces on, each window lives in the current Space of its display; a Space
  switch on one display hides only that monitor (the session keeps running; `occlusionState`
  per window, see below). Mission Control shows them as ordinary windows. Stage Manager: the
  windows set `collectionBehavior = [.fullScreenNone, .ignoresCycle]`; Stage Manager may still
  group them — not tested (Stage Manager off on the test Mac).
- Occlusion/minimise: suppress output only when **all** session windows are occluded or
  minimised (`naru_session_set_output_suppressed` is per session).

### Display changes during a session
`DisplayArrangementObserver` (landed, `MultiMonitor/DisplayArrangement.swift`): triggers are
`didChangeScreenParameters` + `CGDisplayRegisterReconfigurationCallback` begin/end; the shared
`SettledChangeDetector` (NaruModel) reads geometry at most every 0.3 s, holds reads between a
CG begin and end (max 5 s), ignores reads equal to the current arrangement (EDR/brightness
noise) and reports a new arrangement once it stayed unchanged for one interval; `refreshNow()`
for the manual “Refresh Displays” menu item. On a report the session recomputes the
`MonitorPlan` and sends the layout (Display Control) or offers a reconnect (§8, step P2-6).

## 3. Geometry

Source and tests: `build/multimon-tests/geom/` (copy the source into `Sources/NaruCore/` or a
new `Sources/NaruMultiMon/` target when implementing; it has no dependencies).

API:
```swift
MultiMonitorLayout.compute(displays: [LocalDisplay], options: LayoutOptions) -> RemoteLayout
RemoteLayout.monitors            // primary first; rect in remote coords (primary (0,0), y down)
RemoteLayout.bounds              // union; framebuffer pixel (0,0) == bounds.origin
RemoteLayout.framebufferRect(of:)                    // what a view samples
RemoteLayout.framebufferPoint(displayID:viewX:viewY:) // input: view point -> fb pixel (clamped)
RemoteLayout.localPoint(framebufferX:y:)             // inverse: which display shows a fb pixel
MonitorPlan.make(settings:displays:windowSizes:…)      // profile entries -> slots (+ fallbacks)
RemoteScale.desktopScale / deviceScale               // same rule as desiredDisplay()
```

Rules:
- **Per-monitor size:** `source points × factor`, factor = backing scale if Retina (and not
  demoted) else 1; width even; 200…8192 (a larger display is rendered at a lower density,
  warning `clampedSize`).
- **Per-monitor scale (decision):** DesktopScaleFactor follows each display: 200 % on 2x,
  100 % on 1x (DeviceScaleFactor 180/100, as `desiredDisplay()`), or `remoteScalePercent` for all
  when set. Reason: every monitor is then pixel-exact on its display and Windows text has the
  same physical size on both. Adaptive Retina demotes **all** monitors at once (it is a link
  decision); the area budget does the same (`retinaDisabledForArea`).
- **Placement:** primary at (0,0); the others are attached one by one to an already-placed
  display they share the longest edge with (macOS frames always touch). Main axis: touching.
  Cross axis: exact top/bottom/centre alignment is kept; otherwise the offset is converted with
  the anchor's pixels-per-point; always at least 1 px of shared edge. With uniform scale and no
  notch band this is exactly "flip y and multiply" (asserted in tests). Mixed scales cannot keep
  every contact in grids; overlaps are resolved by sliding along the anchor edge, then pushing
  out (warning `gap` if a monitor ends up touching nothing — never happened in 4000 random
  arrangements).
- **Notch band:** removed from the source rect; adjacency/alignment use full frames, so a notched
  built-in stays aligned with its neighbours (tops aligned stay aligned).
- **Rotation:** NSScreen frames are already rotated; orientation is sent as 0 (landscape) and the
  physical size is swapped to match. Reason: macOS rotates on scan-out; sending 90 with portrait
  dimensions would ask the server to rotate again. *Unverified against Windows.*
- **Physical size:** `CGDisplayScreenSize` (mm), height reduced by the notch band; 0 if outside
  10…10000 mm (the spec says such values are ignored).
- **Limits:** ≤ 16 monitors or the server's `MaxNumMonitors` (extra displays dropped, nearest to
  the primary kept); union ≤ 32766 px; total area ≤ `MaxNumMonitors·A·B` (caps).
- **Coordinates on the wire:** layouts are relative to the primary (may be negative); graphics and
  input are relative to the union's top-left (GFX `outputOriginX/Y` and pointer `xPos/yPos` are
  unsigned; FreeRDP X11 places its framebuffer at the union's top-left). Hence
  `framebuffer = remote − bounds.origin`.

Test results (`swift test` in build/multimon-tests/geom: 36 tests, 0 failures — geometry, MonitorPlan, model decoding, observer/detector):

Slots: `LocalDisplay` is a slot; split displays give one slot per column, windowed monitors a slot whose `contentWidth/Height` is the window size (anchored at its display; position irrelevant). Two slots may share a frame.

| Case | Result |
|---|---|
| Real 3-display arrangement (built-in XDR 2056x1329@2x main, 27USD35 and MSI 1920x1080@2x above it) | built-in `(0,0) 4112x2582`, 27USD35 `(0,-2160) 3840x2160`, MSI `(3840,-2160) 3840x2160`, union `(0,-2160) 7680x4742`; scale 200/180; 345x216 mm (notch removed) |
| same, `useNotchArea` | exactly the Cocoa arrangement ×2 (built-in 4112x2658) |
| same, Retina off | 2056x1291 + 1920x1080 ×2, scale 100 |
| same, MSI as primary | MSI `(0,0)`, 27USD35 `(-3840,0)`, built-in `(-3840,2160)` |
| subsets (2 externals; built-in + MSI touching over 136 pt) | contiguous, correct |
| left/right/above/below, uniform 2x | equals flip-and-multiply |
| negative origins, union and framebuffer origin | `(-2560,-1080) 4480x2520`, primary at fb `(2560,1080)` |
| L shape, uniform and mixed scale (2x corner + two 1x) | top/left alignment kept, no overlap |
| mixed 1x next to 2x: bottom/top/centre aligned, arbitrary offset, tall portrait 1x | as specified |
| 2x2 grid with mixed scales | no overlap, contiguous |
| portrait (rotation 90) | portrait size, orientation 0, mm swapped |
| notched MacBook next to external | remote tops aligned, notch band excluded |
| 18 displays / server max 3 | 16 kept (`droppedDisplays([17,18])`) / 3 nearest |
| area budget | Retina dropped for all, then `exceedsArea` |
| 5K at 2x | clamped to 8192x4608 |
| mirrored displays | collapse to one |
| input mapping round trip | view point → fb → display/point within 0.5 pt; clamping at edges; dead area → nil |
| 4000 random macOS-like arrangements (2–6 displays, 1x/2x, random primary) | all invariants hold; uniform ones equal flip-and-multiply; 0 gaps |

The second arrangement seen during the session (built-in + MSI at (-1920,249) to its left,
tops aligned) gives MSI `(-3840,0) 3840x2160`, built-in `(0,0) 4112x2582`, union
`(-3840,0) 7952x2582` — this is what the prototype ran on.

## 4. Engine / C facade

### What FreeRDP needs (read in `vendor/FreeRDP`, confirmed on the wire)
Before connect (protocol thread not started yet; only the UI thread touches settings):
- `freerdp_settings_set_monitor_def_array_sorted(settings, monitors, n)` — needs exactly one
  primary (or one at 0,0); sorts primary first; GCC writes `right/bottom` inclusive, rebased to
  the primary (`gcc.c` `gcc_write_client_monitor_data`).
- `FreeRDP_UseMultimon = n > 1`, `FreeRDP_SpanMonitors = FALSE`, **`FreeRDP_ForceMultimon =
  FALSE`** (forcing sends monitor blocks to servers without extended client data: "may break
  connectivity").
- `FreeRDP_HasMonitorAttributes = TRUE` → `TS_UD_CS_MONITOR_EX` (physical size, orientation,
  desktop/device scale per monitor).
- `FreeRDP_SupportMonitorLayoutPdu = n > 1` (FreeRDP X11: some 2008 servers freeze at logon if
  it is announced with fewer than 2 monitors).
- `FreeRDP_DesktopWidth/Height = union size` (what X11/SDL do; also what a server that ignores
  monitor data gets), `FreeRDP_DesktopScaleFactor/DeviceScaleFactor = primary's`.
- `+dynamic-resolution` as today (Display Control channel).
Live: `DispClientContext.SendMonitorLayout(disp, n, layouts)`.
- **FreeRDP bug (read in `channels/disp/client/disp_main.c:76–98`):** when `n >
  MaxNumMonitors`, the PDU header length is computed from the unclamped `n` and then fewer
  monitors are written → malformed PDU. The facade must clamp to the caps itself. The caps
  callback also provides `MaxMonitorAreaFactorA/B`, which `naru_disp_caps` currently drops.
- The disp client clamps each width/height to 200…8192 and evens the width.

### Proposed C API (append to `include/NaruRDP.h`; additive)
```c
#define NARU_MAX_MONITORS 16
#define NARU_MONITOR_PRIMARY 0x1u

typedef struct {
    int32_t left, top;        /* remote desktop coordinates; primary at (0,0); may be negative */
    uint32_t width, height;   /* pixels; width even; 200..8192 */
    uint32_t flags;           /* NARU_MONITOR_PRIMARY on exactly one */
    uint32_t physical_width_mm, physical_height_mm; /* 0 = unknown */
    uint32_t orientation;     /* 0, 90, 180, 270 (Naru sends 0) */
    uint32_t desktop_scale;   /* 100..500 */
    uint32_t device_scale;    /* 100, 140, 180 */
} naru_monitor;

/* Before naru_session_connect. count == 1 is the same as naru_session_set_display.
 * count >= 2 announces the layout in the connection data (TS_UD_CS_MONITOR/_EX) and sets the
 * initial desktop to the union. Returns false (and changes nothing) for an invalid layout:
 * not exactly one primary, primary not at (0,0), overlaps, sizes out of range, union > 32766,
 * count > NARU_MAX_MONITORS. */
bool naru_session_set_monitors(naru_session* session, const naru_monitor* monitors, uint32_t count);

/* Live layout change over Display Control (the whole layout, MS-RDPEDISP 2.2.2.2). Any thread;
 * same contract as naru_session_resize: false if not connected / no Display Control caps;
 * true = queued, only the latest queued layout is sent. The protocol thread clamps the count to
 * the server's MaxNumMonitors (works around the FreeRDP length bug) and refuses layouts above
 * the server's area budget. naru_session_resize() becomes the count == 1 case of this. */
bool naru_session_set_monitor_layout(naru_session* session, const naru_monitor* monitors, uint32_t count);

typedef struct {
    uint32_t max_monitors;        /* 0 until the Display Control caps arrived */
    uint32_t max_area_factor_a;
    uint32_t max_area_factor_b;   /* max total area = max_monitors * a * b */
} naru_display_caps;
bool naru_session_get_display_caps(naru_session* session, naru_display_caps* out);

/* naru_callbacks, appended after status_message (callers zero-initialise; NULL = not wanted):
 * the monitor layout the server is using, in remote desktop coordinates, plus the framebuffer
 * origin (= top-left of the union). Called on the protocol thread after connect, after every
 * DesktopResize / GFX ResetGraphics and on a server Monitor Layout PDU. Source, in order of
 * trust: GFX ResetGraphics monitorDefArray (if its union equals the desktop size), else the
 * Monitor Layout PDU (same check), else one monitor = the whole desktop. */
void (*monitor_layout)(void* user, const naru_monitor* monitors, uint32_t count,
                       int32_t origin_x, int32_t origin_y,
                       uint32_t desktop_width, uint32_t desktop_height);
```
Threading, in the style of engine.md: the main thread only records (`set_monitors` writes
settings before the thread exists; `set_monitor_layout` copies up to 16 layouts into the command
queue under `q->lock` and wakes it); the protocol thread applies in `naru_cmd_drain()` under
`disp_lock`. Implementation notes for `naru_session.c` / `naru_internal.h`:
- replace `DISPLAY_CONTROL_MONITOR_LAYOUT layout; bool layout_pending` with
  `DISPLAY_CONTROL_MONITOR_LAYOUT layouts[16]; uint32_t layout_count;`
- `naru_disp_caps`: also store `maxMonitorAreaFactorA/B`.
- wrap `update->RemoteMonitors` in PreConnect (it is NULL by default) and GFX `ResetGraphics`
  on channel connect (coordinate with `naru_stats_channel_connected`, which already wraps GFX
  callbacks — chain, do not replace).
- `naru_announce_desktop` stays; the monitor callback follows it.

### Framebuffer, dirty rects, limits (verified with the test server, §6)
- One gdi framebuffer of the union size; monitors that do not fill the union leave dead areas
  (current real arrangement: 7680x4742 = 36.4 Mpx for 27.2 Mpx of monitors; BGRX = 146 MB).
  gdi allocated 7680x4742 and 7952x2582 without trouble; dirty rects cover the whole union in
  framebuffer coordinates (`frame_updated` unchanged).
- Metal's texture limit on Apple GPUs is 16384 px per side: one union texture works up to that
  (≈ 4 × 3840 side by side). Larger unions, and the dead-area memory, argue for **per-monitor
  textures** in the GPU path (Windows sends one GFX surface per monitor, mapped to output at the
  monitor origin — `MapSurfaceToOutput`) — see §5.
- No 8192x8192 desktop limit exists for multi-monitor: 8192 is per monitor (MS-RDPEDISP); the
  union may reach 32766 (MS-RDPBCGR 2.2.1.3.6). `naru_session_set_display`'s 8192 clamp must not
  be applied to the union.

### Stats / HUD
- Append to `naru_stats`: `uint32_t monitor_count;` (server-confirmed) and
  `bool monitors_honoured;` (union matches what we asked). HUD rows: "Displays 3 · 7680×4742",
  per-view presented fps ("120 / 60 / 60"), per-view interpolation state.

## 5. Rendering and input

Renderer interface the rewrite should provide (whatever the internals):
- `draw(in layer: CAMetalLayer, source: PixelRect, …)` — sample a sub-rect of the desktop.
  Verified in the prototype: one shared texture, N `CAMetalLayer`s each with its own command
  buffer and source rect, nearest sampling 1:1, pixel-exact on the real displays.
- **In-flight tracking per view**: an upload must wait for every view whose frame samples the
  region (today: one counter for one view).
- **Dirty tracking per view**: `frame_updated` rects are framebuffer coordinates; each view
  intersects them with its `framebufferRect` and wakes its display link only if they meet.
- **One display link per view** (`NSView.displayLink`, `preferredFrameRateRange` = its screen's
  max) — verified: built-in 120.0 fps (8.33 ms) and MSI 60.0 fps (16.67 ms) presented at the same
  time from one shared texture, two consecutive runs.
- **GPU zero-copy path (dependency):** prefer per-surface / per-monitor textures over one union
  texture: no dead area, no 16384 limit, and each view samples only its own texture. With
  Windows' one-surface-per-monitor GFX output this maps 1:1; a surface spanning monitors
  (legacy, shadow server) needs the sub-rect path.
- **HDR (later):** colour handling is per view: each `CAMetalLayer` takes its own screen's
  colour space (prototype: `metalLayer.colorspace = window.screen.colorSpace.cgColorSpace`) and,
  for an EDR display, `wantsExtendedDynamicRangeContent` + `rgba16Float`, tone-mapped in that
  view's shader. An HDR and an SDR display in one session is then just two view configurations.
- **Interpolation (dependency):** per-view cadence. Interpolate only for views whose refresh is
  above the source rate (e.g. the 120 Hz built-in with a 60 fps source; the 60 Hz externals show
  source frames) and only regions with dirty rects (static monitors are copied). With
  per-monitor textures each view's interpolator works on its own monitor-sized frame pair (the
  VideoToolbox interpolator is sized per frame size; a 7680x4742 union would be wasteful).
- **Mouse:** each view maps its own points with `RemoteLayout.framebufferPoint(displayID:…)`
  (1:1, no aspect-fit; verified round trip). Moves are coalesced per **session** (one pending
  move, flushed by whichever view ticks first or before any button/wheel event), so a pointer
  crossing between windows never sends a stale move from the old window. Crossing needs nothing
  else: macOS delivers events to the window under the pointer.
- **Remote cursor:** the NSCursor is global; each view sets it in `cursorUpdate`/`mouseEntered`,
  scaled by its own points-per-remote-pixel (0.5 on 2x monitors, 1 on 1x). A server-side pointer
  move (`SetPosition`) is mapped with `localPoint(framebufferX:y:)` to a display and warped there.
- **Keyboard:** the key window is whichever session window was clicked; all route to the same
  `RDPSession`. Focus-lost (key release, LED sync) only when the app resigns or focus leaves all
  session windows (`windowDidResignKey` checks whether the new key window is a sibling).
  `SystemShortcutCapture` runs while any session window is key.
- **Clipboard:** one poll per session (primary controller), unchanged.
- **Relative mouse:** not implemented in Naru today; if added, pointer lock applies to the
  window under the pointer (`CGAssociateMouseAndMouseCursorPosition` is global).

## 6. Server reality and local verification

### Who honours multi-monitor (documentation, not tested here)
| Server | Multi-monitor | Live layout (Display Control) |
|---|---|---|
| Windows 10/11 Pro, Enterprise, Education; Windows Server (RDS) | yes, up to 16 (policy "Limit maximum number of monitors", default 16); Microsoft states 8K per display, 32K total | yes (Windows 8.1 / Server 2012 R2 and later) |
| Windows Home | not an RDP host at all | – |
| xrdp | yes (monitor data; Display Control multi-monitor in recent releases) | yes in recent releases |
| GNOME Remote Desktop | headless/remote-login sessions: virtual monitors per layout | yes |
| FreeRDP shadow (our test server) | **no**: uses only the primary monitor's size | primary only |
Per-monitor DPI in the session (different DesktopScaleFactor per monitor) is documented for
recent Windows; **untested here**.

### Fallback (decision)
After connect or a layout change, compare the server's desktop (desktop_resized + the
`monitor_layout` callback) with the requested union:
- equal (and ≥ 2 monitors reported) → multi-window mode;
- the server's desktop equals one monitor → **collapse to one window** on the primary's display,
  `notice.serverSingle`, keep the session (no reconnect). Reason: predictable; the alternative
  ("span": one giant monitor across all displays, FreeRDP `/span`) puts the taskbar and maximised
  windows across bezels and is a separate feature, not a fallback.
- anything else → treat as single, log the mismatch.
Do **not** use the server Monitor Layout PDU alone: measured below, a FreeRDP server echoes the
client's 2- and 3-monitor layout in that PDU while giving it a single 1920x1080 / 1600x900 desktop.

### Local tests
Own shadow servers on ports 34500 and 34501 (stopped afterwards; the shared ones on 3395x/34400
were not touched). Client: `server-test/mmclient.c`, plain FreeRDP from
`Frameworks/FreeRDP.xcframework` (a snapshot copy; not the facade, which other agents are
editing), setting exactly the settings proposed in §4.

**Run 1 — stock test server (`scripts/test-gfx-server.sh 34500`):** connect with 2 monitors,
then Display Control with 3 (incl. negative x), 3 (incl. negative y), 1.
- Server log: GCC flags include `RNS_UD_CS_SUPPORT_MONITOR_LAYOUT_PDU`; the server echoed a
  **2-monitor Monitor Layout PDU** (`(0,0)-(1919,1079)` primary, `(1920,0)-(3839,1079)`), but
  the desktop was **1920x1080** (DesktopResize right after connect; gdi first allocated the
  3840x1080 union, then shrank).
- `disp_recv_display_control_monitor_layout_pdu: NumMonitors=3` with all three monitors,
  `Left/Top (-1280,0)`, `(0,-1080)`, physical sizes — the PDU format is right.
- The server resized to the **primary only** each time (1280x720, 2560x1440, 1600x900), via GFX
  ResetGraphics with 1 monitor.
- Display Control caps from this server: MaxNumMonitors 16, A = B = 8192.
- Run 2: connect with the real 3-monitor layout (7680x4742 union): Monitor Layout PDU echoed
  3 monitors; desktop 1600x900 (the shared surface's current size); a live 3-monitor layout
  → 4112x2582 (primary). gdi allocated 7680x4742 for ~1 ms before the server's resize.

**Run 3 — the same server with a 30-line test hack (`server-test/shadow-disp-union.diff`,
built privately in my scratch dir) that sizes the desktop to the union of all monitors in a
Display Control layout, as a multi-monitor host would:**
- real 3-display layout → GFX ResetGraphics **7680x4742**, gdi 7680x4742 (stride 30720),
  surface mapped at (0,0), dirty rects spanning x 0..7680, y 0..4742;
- `1920x1080 primary + 1920x1080 at (-1920,0) + 1280x1024 at (0,1080)` → 3840x2104;
- built-in + MSI at (-3840,0) → 7952x2582.
- All decoded (Progressive; AVC was not negotiated by this client). The shadow server encoded
  these sizes at 2–6 fps (its encoder, single surface) — not a client limit, not representative
  of Windows' per-monitor surfaces.

**Not verifiable without a Windows (or xrdp/GNOME) host:** a real multi-monitor desktop;
the coordinates Windows puts in ResetGraphics `monitorDefArray` and `MapSurfaceToOutput` per
monitor (assumed: relative to the primary, framebuffer origin = union top-left); per-monitor
DesktopScaleFactor; what Windows does with a mixed-scale layout and with orientation 0 +
portrait size; behaviour with the monitor-count policy below N; connect-time vs live layout
equivalence; H.264 surfaces above 4096 px wide (4112x2582 Retina built-in) — single-window
Retina already sends that size today.

## 7. Window prototype (verified)

`build/multimon-tests/prototype/proto.swift` (+ `check.swift`): one synthetic desktop texture
of the union size (every pixel encodes its framebuffer coordinate; white grid every 256 px;
labels), one borderless window per display at the monitor's source rect, one `CAMetalLayer`
and display link per window, all sampling the shared texture; captures every display with
`screencapture -D n` after 1 s, measures presented rates, closes after 6 s, restores
presentation options. Runs were 6 s each; no window was left behind; no user window was moved.

Results on the arrangement at run time (built-in 2056x1329@2x 120 Hz + MSI 1920x1080@2x 60 Hz
at (-1920,249)):
- Layout: MSI `(-3840,0) 3840x2160` → fb `(0,0)`; built-in `(0,0) 4112x2582` → fb `(3840,0)`;
  union 7952x2582; texture built in 32 ms (82 MB).
- Windows: built-in window `(0,0,2056,1291)` (below the notch band, the menu bar stays in the
  band), MSI window `(-1920,249,1920,1080)`; both backing 2.0.
- **Edges/placement:** colour-independent check (white grid lines must appear exactly where the
  layout puts fb x,y ≡ 0 mod 256): built-in 223/223, MSI 154/154 grid lines exact. The encoded
  colour check passes with tolerance 20 (max error 17: the display colour pipeline shifts low
  levels; 1 outlier on the MSI is the mouse pointer).
- **Rates:** built-in 120.0 fps (median link interval 8.33 ms), MSI 60.0 fps (16.67 ms), at
  the same time, one shared texture (two runs, identical).
- Captures: `prototype/captures/display-1-builtin.png`, `display-5-msi.png` (downscaled).
- The three-display arrangement from the start of the task (27USD35 + MSI above the built-in)
  was gone by the time the prototype ran; it is covered by the geometry tests only.

## 8. Phase status and exact phase-2 patch plan

### Landed in phase 1 (builds: `swift build --target NaruSession --scratch-path .build-multimon`,
`swift build --target NaruLibraryUI --scratch-path .build-multimon-ui`; tests: 36 XCTests in
`build/multimon-tests/geom` — its sources are relative symlinks to the real files)
| File | What |
|---|---|
| `Sources/NaruCore/MultiMonitor/MultiMonitorLayout.swift` | geometry (slots: displays, columns, windows) |
| `Sources/NaruCore/MultiMonitor/MonitorPlan.swift` | profile entries + connected displays → slots, fallbacks |
| `Sources/NaruSession/MultiMonitor/DisplayArrangement.swift` | NSScreen → LocalDisplay; DisplayArrangementObserver |
| `Sources/NaruCore/SettledChangeDetector.swift` | settling detector + DisplayChangeTriggers (notification + CG callback) |
| `Sources/NaruCore/ConnectionProfile.swift` | `monitorMode`, `monitors: [MonitorEntry]`, `useNotchArea`, `MonitorEntry`, `FailableDecodable` |
| `Sources/NaruLibraryUI/DisplayChooser.swift` | layout editor, miniature, DisplayInventoryMonitor |
| `Sources/NaruLibraryUI/ProfileEditor.swift` | `DisplaysSection` in the Display tab; validation line |
| `Sources/NaruLibraryUI/Strings.swift`, `KoreanStrings.swift` | strings above |

### Phase 2a — engine: DONE (§13)

### Phase 2b — windows, renderer, input: ordered plan (against the code as of 08:45)
Building blocks that exist: `MonitorPlan.make` → `RemoteLayout` (geometry, slots, fallbacks),
`MonitorEngineBridge` (RemoteLayout → C; report → `ServerMonitorLayout`; `windowsTakesLive`),
`DisplayArrangementObserver`, the C API (§13), `ChromeAction.toggleDisplays` (⌃⌥⌘D, today a beep
in `SessionWindowController.perform`), borderless full screen (`setBorderlessFullScreen`,
`applyFullScreenFrame`, `applyPresentationOptions`, `screensChanged`/`applyDisplays`).
Test target: `build/multimon-tests/engine/mm-server.sh 34000` (multi) / `--single` (fallback);
`--check-at` in naru-probe shows what each region must contain.

B1 **RDPSession.swift**
- `start(display:…)` unchanged. Add `start(layout: RemoteLayout, …)`: same as `start(display:)`
  (it calls `naru_session_set_display` with the primary's values) then
  `MonitorEngineBridge.setInitialLayout(h, layout)` before `naru_session_connect`; non-OK status →
  log + continue single (never fail the connect).
- `naru_session_set_monitor_callback(h, …)` right after `naru_session_new`, same retained-self
  pattern as the other callbacks: build `ServerMonitorLayout(report)` on the engine thread, hop to
  main → new delegate method `rdpSession(_:monitorLayout: ServerMonitorLayout)` (default no-op in
  a protocol extension so other conformers compile).
- `func setMonitorLayout(_ l: RemoteLayout) -> naru_layout_status` (any thread) and
  `var displayCaps: naru_display_caps?` wrappers (bridge).
- `onFrame`: unchanged (rects are framebuffer coordinates); the fan-out happens in the renderer.

B2 **MetalRenderer.swift** (owner: renderer agent; smallest change that works)
- Phase A (works up to 16384 px wide boxes): keep the single `Desktop`; add
  `draw(in layer:, source: PixelRect?, synchronous:, target:, refresh:, viewID:)` — `source` nil
  = today's aspect-fit whole desktop; with a source the vertex/texcoords sample exactly that
  rect, 1:1, nearest (prototype `build/multimon-tests/prototype/proto.swift` has the shader math).
  `Slot.inFlight` becomes a count over all views (it already is an Int: increment per view's
  command buffer, decrement in each completion handler) — an upload waits for all of them.
- Per-view dirty wake: `upload(...)` records the rects; add `func dirtyIntersects(_ r: PixelRect,
  since seq: UInt64) -> Bool` (or a per-view sequence) so each `MetalDesktopView.tick` skips
  drawing when its rect saw no change.
- `pending` promotion already prevents showing an unpainted new desktop: expose
  `var presentedGeneration: UInt64` + a callback/notification when the pending desktop is promoted
  — the controller switches all views' sources at that moment (§13 "sequencing").
- Phase B (if the box > `device.maxTextureWidth` (16384) or memory matters): per-monitor slots —
  `Desktop` holds one slot pair per monitor fbRect; `upload` clips each rect to each monitor and
  copies into that monitor's texture; `draw(source:)` picks the monitor texture. Interpolation per
  monitor texture (interpolation.md) then needs no union-sized frames.

B3 **MetalDesktopView.swift**
- `var monitorSource: PixelRect?` (nil = today). With it: `fitRect()` returns the whole view
  (1:1, no letterbox), `draw` passes the source, `remotePoint(_:)` maps view points with the
  monitor's pixels-per-point and adds `source.origin` (= framebuffer coordinates; clamp inside the
  source). `updateFrameRateRange()` already uses the view's own screen (one display link per view).
- Mouse-move coalescing: today per view (`queueMove`/`flushMouseMove`); move it to a per-session
  `InputCoalescer` owned by the controller so crossing windows never sends a stale move from the
  old window (flush before any button/wheel).
- Cursor scale = this view's points-per-remote-pixel (`RemoteCursor`), set on `mouseEntered`.

B4 **MonitorWindowController.swift** (new, `Sources/NaruSession/`)
- One per non-primary slot: borderless window (`styleMask [.borderless]`, `collectionBehavior
  [.managed, .fullScreenNone]`, level normal, `hasShadow false`) at the slot's display frame (minus
  the notch band unless `useNotchArea`), or a titled resizable window for `.window` slots; one
  `MetalDesktopView` with `monitorSource`; `DesktopViewHost` forwarding to the primary controller
  (keys, focus, `isPointerOverChrome` false); titled windows report content-size changes
  (debounced 0.6 s, `windowDidEndLiveResize`) and display changes (`windowDidChangeScreen`) to the
  controller; never autosave frames.

B5 **SessionWindowController.swift** (owner of the session; chrome.md C1–C6 already landed there)
- State: `var plan: MonitorPlan.Result?`, `var remoteLayout: RemoteLayout?`, `var serverLayout:
  ServerMonitorLayout?`, `var monitorWindows: [MonitorWindowController]`, `var multiActive: Bool`.
- `connect()`: if `profile.display.usesMultipleMonitors` → plan from `NSScreen` via
  `DisplayArrangement` + `MonitorPlan.make(... maxMonitors: 16, maxTotalArea: nil)`; if the plan
  is usable → `s.start(layout:)`; else today's `start(display:)`.
- `rdpSession(_:monitorLayout:)`: store; if `verdict == .honoured` and the renderer promoted the
  matching desktop → `enterMulti()` (or re-apply rects); `.single`/`.mismatch` (and not awaiting)
  → `collapseToSingle(notice: .serverSingle)` (one window on the primary display, today's path);
  start a 2-s timer on every send: still `awaitingServer` → Windows ignored it → if
  `!MonitorEngineBridge.windowsTakesLive(sent)` offer/perform **reconnect with the layout**
  (`reconnect()` after setting a flag that makes `connect()` use `start(layout:)`).
- `enterMulti()`: own window → primary slot (reuse `setBorderlessFullScreen(true, screen:)` for a
  full-screen slot, which already detaches tabs and saves the frame; for a window slot set the
  content size), create `MonitorWindowController`s for the other slots, set every view's
  `monitorSource` = `serverLayout.framebufferRect(of: reported(for: slot))`; presentation options
  `[.hideDock, .hideMenuBar]` while any session window is key; key/occlusion aggregated over all
  windows (suppress output only when all are occluded/minimised).
- `leaveMulti()` (⌃⌥⌘D off, or collapse): close monitor windows, `monitorSource = nil`, own
  window back via `setBorderlessFullScreen(false)` or kept full screen per profile, then
  `setMonitorLayout(single desiredDisplay())` (Display Control, always honoured live) — or
  `naru_session_resize` (same thing).
- `.toggleDisplays` (⌃⌥⌘D): replace the beep: multi on → compute plan, if `windowsTakesLive` and
  `displayCaps` available → `setMonitorLayout`, windows follow the report; else reconnect with the
  layout (tell the user: "Reconnecting to use all displays"). Off → `leaveMulti()`.
- Display hot-plug: `DisplayArrangementObserver` (settled) → recompute plan → if changed:
  windows for gone slots close immediately (their region stays in the remote desktop until the
  server answers), then layout via Display Control or reconnect as above. `screensChanged()` /
  `FullScreenRecovery` stays for the single path.
- Adaptive Retina / caps area: recompute with `retinaDemoted` / `maxTotalArea` and resend.
- HUD rows: "Displays N · W×H · verdict", per-view fps.

B6 Interpolation per view, HDR per view (interpolation.md / hdr.md), after B1–B5.
B7 Tests: naru-probe `--check-at` scenarios against `mm-server.sh` for every B5 transition; on the
real host only short sessions ending with a single 1920×1080 layout (README rules).

## 9. Open points / caveats
- All Windows-side behaviour in §6 "Not verifiable".
- Stage Manager and "Displays have separate Spaces" on: reasoned, not tested (both off here).
- Hot-plug/re-arrangement during a live session: designed, not exercised.
- Mixed-scale placement keeps contact and order but not every alignment in grid arrangements
  (by construction; Windows itself needs touching monitors, which is guaranteed).
- `SessionWindowController.placeWindow` autosave must not save the borderless multi-monitor
  frames (disable autosave while in multi-monitor mode).
- During this work one extra, unintended 6-s prototype run happened (same windows, closed by
  itself); nothing was left on screen.

## 10. Notch area — verified on the built-in panel

Built-in Liquid Retina XDR (display 1): `frame` (0,0,2056,1329) pt, `visibleFrame` height 1290,
`safeAreaInsets.top` 38 pt, `auxiliaryTopLeftArea` (0,1291,918,38), `auxiliaryTopRightArea`
(1138,1291,918,38) → camera housing = the 220 × 38 pt (440 × 76 px) gap at x 918…1138 pt.
Full panel 4112 × 2658 px; below the housing 4112 × 2582 px.

Probe (`build/multimon-tests/prototype/notch/notch.swift`; one borderless window at
`screen.frame` on the built-in display only, ~1.5 s per variant, closed afterwards, pointer put
back):
| Variant | Window | Strips beside the housing | Mouse in the strip |
|---|---|---|---|
| A: `presentationOptions = [.hideDock, .hideMenuBar]`, level normal, app active | (0,0,2056,1329), not constrained | **ours** (window is topmost at the top-left, top-right and under-housing points; capture shows the window's red band across the full width) | **delivered**: `mouseMoved` at view (101, 11) pt (y from the top) → fb (202, 22) px |
| B: `[.autoHideDock, .autoHideMenuBar]` | app was deactivated by the system during this run — not conclusive; by design the menu bar slides in over the band whenever the pointer reaches the top edge, so autoHide is unsuitable for using the band |
| C: no options, level normal | frame accepted, but the menu bar covers the band (capture shows the menu bar) | none |
| D: no options, level `statusBar + 1` | covers the band | delivered — but such a window floats over every app; not acceptable |
Evidence: `prototype/notch/top-band-*.png` (top 260 px of each capture), `full-A-hideMenuBar.png`.
The capture includes pixels under the housing (they exist in the framebuffer; physically
hidden).

**Verdict:** using the band works with a borderless window at `screen.frame` plus
`[.hideDock, .hideMenuBar]` while the session is active, at normal window level. macOS does not
letterbox it (“Scale to fit below built-in camera” only concerns native full-screen apps).
Remote monitor 4112 × 2658 px instead of 4112 × 2582 (+76 rows). Cost: a 440 × 76 px rectangle
at the top centre of the remote monitor is invisible (in Windows: the middle of a maximised
window's title/tab bar; the taskbar is at the bottom), and the Mac menu bar is reachable only
by leaving the session (⌘-Tab / ⌃⌥⌘ shortcuts). When another app is active the system menu bar
returns over the band (variant C) — expected.
**Default off**, toggle “Use the area beside the camera notch” in the Display tab (landed),
applies to multi-monitor full screen and to single full screen once that uses the borderless
window (§2). **Live toggle: yes** — it only changes that monitor's height → one Display Control
layout (no reconnect); without Display Control it applies at the next connect. Geometry tested
(2582 ↔ 2658).

## 11. Display list freshness (stale display report)

**Cause of the stale “27USD35”:** not a refresh bug in the app path — the editor screenshots
and the geometry tests/prototype notes used a **fixture of the original 3-display desk**
(injected `DisplayInventory.override`, the arrangement measured at the start of the task) after
the 27USD35 had been unplugged; the miniature drew that fixture as if present. The earlier
editor code also read NSScreen once on appear and then only on raw notifications. Fixes:
- `DisplayInventoryMonitor` (LibraryUI, shared): live list re-read on `didChangeScreenParameters`
  + `CGDisplayRegisterReconfigurationCallback` begin/end through `SettledChangeDetector`
  (reads geometry only; EDR/brightness noise never re-renders), re-read on every appearance,
  and a **“Refresh Displays”** button next to the miniature. Source is `NSScreen.screens`
  (active displays; not `CGGetOnlineDisplayList`, which also lists mirrored/asleep displays).
- Remembered-but-absent displays are never drawn in the miniature; they are dimmed rows with a
  “Not connected” badge, their fallback rule and “Forget”; the primary picker marks them.
- Screenshots now include `display-live-*` from the real hardware: built-in + MSI drawn, the
  saved 27USD35 shown as “Not connected”. Fixture shots are named `display-multi-*` and are
  only a fixture.
- Session side: the same detector/triggers in `DisplayArrangementObserver` (+ `refreshNow()`).

Tests: `SettledDetectorTests` (hold during CG begin…end, max hold without an end flag, manual
refresh immediate), `ObserverTests` (4050 notifications in 1 s → 9 reads, no report; two-step
rearrangement → one report; flip-flop → none), unplug simulated by an injected list (+ manual
refresh catches a change with no notification at all); the LibraryUI monitor in the screenshot
harness: 200 notifications after an injected unplug → updated list after 3 reads, manual
refresh after an injected re-plug → 3 displays. Live read now: `["Built-in Retina Display",
"MSI MP273U"]`, equal to NSScreen. **Only simulated:** an actual plug/unplug event (the CG
callback is registered — read-only — but I did not and cannot change the hardware or the
arrangement).

## 12. Escape UI and borderless single full screen
See `docs/handoff/chrome.md`: connection bar (top-edge reveal, measured 0.48–0.50 s on the
built-in and the MSI), ⌃⌥⌘ shortcuts incl. new D / M / ⎋, hint, failure paths, and the
decision that single-monitor full screen (startFullScreen, ⌃⌥⌘F, green button) uses the same
borderless window as multi-monitor. Phase-2 hook-up steps C1–C6 there complement P2-5/P2-6.

## 13. Phase 2a — engine side, as implemented (2026-12-17)

### Files
| File | What |
|---|---|
| `Sources/NaruEngine/naru_monitors.c` (new) | the whole feature; pure part (validate / fit / evaluate) first, `#ifndef NARU_MONITORS_PURE_ONLY` engine part after |
| `Sources/NaruEngine/include/NaruRDP.h` | section `/* ---- monitors ---- */` (additive, before "misc") |
| `Sources/NaruEngine/naru_internal.h` | `naru_monitor_state` + `struct naru_session.mon` (appended) + hook prototypes |
| `Sources/NaruEngine/naru_session.c` | 9 one-line hooks, each commented `/* monitors */` (below) |
| `Sources/NaruCore/MultiMonitor/MonitorEngineBridge.swift` + `Sources/NaruSession/MultiMonitor/MonitorEngineBridge+Engine.swift` (C conversions) (new) | `EngineMonitor`, `ServerMonitorLayout`, `MonitorEngineBridge` (RemoteLayout → C, report → Swift, Windows live-layout heuristic) |
| `Tools/naru-probe/main.swift` | `--monitors`, `--layout-at`, `--png-at`, `--check-at`, `--mouse-at`, `--run-at`, `--flood-at`, monitor report lines, `--hammer-all` also hammers the monitor API |
| `patches/0007-disp-monitor-count.patch` | FreeRDP Display Control client header-length fix (staged: `build/xcframework-mm/FreeRDP.xcframework` = 0001,0003–0007; NOT in `Frameworks/`) |
| `patches/testbench/0003-shadow-multimon.patch` | multi-monitor shadow test server (private build `build/freerdp-testbench-mm`, source copy `build/freerdp-testbench-mm-src`) |
| `build/multimon-tests/engine/` | `test_monitors.c` + `run-tests.sh` (C unit tests, ASan+UBSan), `mm-server.sh` (test server launcher), `logs/`, `png/` |
| `build/multimon-tests/geom/Tests/NaruMultiMonTests/EngineBridgeTests.swift` | Swift tests of the bridge (geom package now 40 tests) |
| `Tools/winhost/share/screens.ps1`, `Tools/winhost/mm-*.png`, `Tools/winhost/logs/mm-w*.log` | real-host runs |

Hooks in `naru_session.c` (line numbers at 08:45): 89 `naru_announce_desktop` →
`naru_monitors_desktop_changed`; 315 `naru_disp_caps` → `naru_monitors_note_caps` (also stores
MaxMonitorAreaFactorA/B); 345 channel connected (else branch, after stats) →
`naru_monitors_channel_connected` (chain-wraps GFX ResetGraphics); 543 `naru_cmd_drain` →
`naru_monitors_drain`; 565 PreConnect → `naru_monitors_pre_connect` (installs
`update->RemoteMonitors`); 961/983/1168 init/destroy; 1223 `naru_session_resize` (with
`cmd.lock` held) → `naru_monitors_note_resize_locked` (a resize replaces a queued layout and
becomes the requested layout). `naru_session_resize` / `naru_session_set_display` behave exactly
as before.

### API (as implemented; differences from the §4 proposal and why)
```c
#define NARU_MAX_MONITORS 16
#define NARU_MONITOR_PRIMARY 0x1u
typedef struct { int32_t left, top; uint32_t width, height, flags, physical_width_mm,
                 physical_height_mm, orientation, desktop_scale, device_scale; } naru_monitor;
typedef enum { NARU_LAYOUT_OK, _INVALID_ARGS, _NO_PRIMARY, _PRIMARY_NOT_ORIGIN, _BAD_SIZE,
               _OVERLAP, _GAP, _TOO_LARGE, _BAD_SCALE, _WRONG_STATE, _UNSUPPORTED } naru_layout_status;
const char* naru_layout_status_string(naru_layout_status);
naru_layout_status naru_monitors_validate(const naru_monitor*, uint32_t count);          /* pure */
naru_layout_status naru_session_set_monitors(naru_session*, const naru_monitor*, uint32_t);   /* before connect */
naru_layout_status naru_session_set_monitor_layout(naru_session*, const naru_monitor*, uint32_t); /* live, any thread */
typedef struct { bool available; uint32_t max_monitors, max_area_factor_a, max_area_factor_b; } naru_display_caps;
bool naru_session_get_display_caps(naru_session*, naru_display_caps*);
naru_monitor_verdict naru_monitors_evaluate(req, n, desktop_w, desktop_h, reported, m);  /* pure */
bool naru_session_get_monitor_report(naru_session*, naru_monitor_report*);
void naru_session_set_monitor_callback(naru_session*, naru_monitor_report_fn, void* user);
```
- Status enum instead of `bool`: the UI needs the reason (overlap / gap / caps not yet there).
- **Callback via a setter, not a `naru_callbacks` field:** the struct is shared with other agents'
  work; a setter is additive and ABI-neutral. Called on the protocol thread or the GFX channel
  thread (same as `desktop_resized`); the report is a value, valid during the call.
- **Validation is strict** (FreeRDP's own `freerdp_settings_check_client_after_preconnect` would
  otherwise fail the connect, and the disp client silently evens/clamps sizes, which creates gaps):
  exactly one primary at (0,0); width even and 200…8192, height 200…8192; no overlap; one
  edge-connected group (corner contact does not count — FreeRDP's `align_rects` accepts corners,
  we do not); bounding box ≤ 32766; desktop_scale 100…500, device 100/140/180; orientation
  0/90/180/270; count 1…16.
- `set_monitors` (count ≥ 2): `freerdp_settings_set_monitor_def_array_sorted` (primary first,
  rebased; sets `MonitorLocalShiftX/Y` = primary's x/y = 0 — client-local only, core never reads
  it), `UseMultimon=TRUE` (required: `freerdp_settings_enforce_monitor_exists` otherwise replaces
  the array with one DesktopWidth monitor), `SpanMonitors=FALSE`, `ForceMultimon=FALSE` (monitor
  blocks only when the server sets EXTENDED_CLIENT_DATA_SUPPORTED), `HasMonitorAttributes=TRUE`
  (TS_UD_CS_MONITOR_EX: physical mm, orientation, desktop/device scale per monitor),
  `SupportMonitorLayoutPdu=TRUE`, `DesktopWidth/Height` = bounding box (no 8192 clamp; GCC core
  data field is UINT16, ≤ 32766 fits), session scale = primary's. count 1 = `set_display` +
  multimon off.
- Live: copied to `mon.pending` under `cmd.lock` (newest wins, also over a queued
  `naru_session_resize`), protocol thread sends in `naru_monitors_drain`: **at most one PDU per
  100 ms** (a burst ends with the newest; FreeRDP one-shot main-loop timer re-drains), then under
  `disp_lock` **`naru_monitors_fit`**: primary + monitors touching the kept ones while count ≤
  MaxNumMonitors and Σarea ≤ MaxNumMonitors·A·B (keeps the layout contiguous, never drops the
  primary — FreeRDP's own clamp would cut the tail incl. possibly the primary and write a bad
  header length). No caps (reconnecting): kept pending and sent when the new channel's caps arrive.
  After a successful send `context->settings` gets the sent layout (MonitorDefArray/UseMultimon or
  back to single), so an **auto-reconnect announces the current layout** (normal reconnects reuse
  `context->settings`, verified in `connection.c`; only the RDSTLS broker path restores
  originalSettings).
- Report (`naru_monitor_report`): real desktop size, `origin_x/y` (remote coords of fb (0,0)),
  monitors to show (primary first, rebased so the primary is at (0,0) whatever base the server
  used; scales copied from the sent monitor with the same rect), `source` (ResetGraphics list if
  its bounding box == desktop; else Monitor Layout PDU likewise; else the sent layout if its box ==
  desktop; else one monitor = desktop), `verdict`, `awaiting_server` (a layout went out, no
  desktop change yet), requested / sent (after fit) lists, raw ResetGraphics / PDU lists, counters
  (sent, coalesced, truncated).

### Acceptance logic (deliverable 2) — `naru_monitors_evaluate`, C, unit-tested
- no request or no desktop → PENDING; desktop == bounding box of the **sent** layout and the
  trusted server list (if any) has the same count → HONOURED (count 1: size equal); box equal but
  server lists a different count (e.g. one spanned monitor) → MISMATCH; desktop == the size of one
  sent monitor → SINGLE; else MISMATCH. A server list is passed only when its box == the desktop
  (the FreeRDP server echoes the client's list while keeping 1920×1080 — reproduced again, T5).
- `build/multimon-tests/engine/run-tests.sh`: 40 checks (validation incl. corner-only, two groups,
  16-monitor grid, 5×8192 row; fit incl. contiguity and area budget; verdicts incl. echo,
  spanned, unrelated size), 0 failures under ASan+UBSan.
- 2b must also apply a **timeout**: `awaiting_server` still true ~2 s after a send = the server
  ignored the layout (real Windows does that, below) → offer/perform a reconnect with
  `set_monitors`.

### Framebuffer contract for 2b (deliverable 3) — verified
- Still **one framebuffer** (gdi BGRX) of the bounding box, `desktop_resized` + `frame_updated`
  unchanged; dirty rects are framebuffer coordinates spanning all monitors (seen: 7680×4742 stride
  30720, 4944×3404, 4800×1080, 1920×3240 …). Dead areas (box minus monitors) are never painted by
  the server: show nothing there (no view samples them).
- Per monitor: `fbRect = (left - origin_x, top - origin_y, width, height)` from the newest report
  (`ServerMonitorLayout.framebufferRect(of:)`); primary = `monitors[0]`.
- Dirty-rect fan-out: intersect each `naru_rect` with each view's fbRect; wake only views that
  intersect.
- Pointer: view point → monitor-local pixel (1:1, `RemoteLayout.framebufferPoint(displayID:viewX:viewY:)`)
  → `naru_send_mouse_*` with **framebuffer coordinates** (remote − origin; unsigned on the wire).
  Verified end to end: pointer moves to fb (900,500), (3000,1500), (3000,300), (500,1800), (6000,1000)
  in several layouts came back from the server pattern exactly (`pointer check … OK`).
- **Layout change sequencing** (what the engine does, and what 2b should do): send → report with
  `awaiting_server` → server answers with DesktopResize/ResetGraphics → `desktop_resized` (new gdi
  buffer; old pointer invalid after this callback) → report (new origin/monitors). The renderer
  already keeps showing the previous desktop until the new one has content (`MetalRenderer.pending`
  promotion), so: keep every window showing the **old** desktop with the **old** fbRects until the
  renderer promotes the new desktop, then switch all views' source rects and window frames in the
  same main-thread turn. Never combine new rects with the old texture (that is what would show
  garbage/black). Windows sends **two** desktop changes per layout (DesktopResize, then
  ResetGraphics with the monitor list); the first may still lack the list (source `request` or
  `desktop`) — wait for the report whose `generation` is newest before re-laying out windows.
  Same-size layouts (primary swap with an equal box) produce no `desktop_resized` on the test
  server (only a repaint) — real Windows does send ResetGraphics for them (W2) — so also react to
  a report whose monitor list changed without a resize.
- Limits/cost (measured, debug build): naru-probe RSS 1.30 GB at 7680×4742 vs 106 MB at
  2048×768 (gdi 146 MB + GFX surface 146 MB + progressive tiles + the probe's own 146 MB copy).
  Today's renderer keeps 2 CVPixelBuffer slots of the whole desktop (+2 more while a resized desktop
  is pending) = up to 4×146 MB at the real 3-display box. Metal's 16384-px texture side is below
  the protocol's 32766: a union wider than 16384 (e.g. 5×3840) cannot be one texture → per-monitor
  textures (copy each monitor's fbRect from gdi into its own texture on upload) are the 2b answer
  for both memory (no dead area) and the limit.

### Local end-to-end verification (deliverable 4, test server)
Server: `build/multimon-tests/engine/mm-server.sh PORT [--single] [--max-monitors N]
[--area-factor A]` (progressive codec, 30 fps, TLS, user/password any e.g. bench/bench). Probe:
`.build-mm/debug/naru-probe --trust --user bench --password bench … -- /v:127.0.0.1:PORT /gfx
+dynamic-resolution -clipboard /audio-mode:none`. `--check-at` decodes the per-monitor colour,
white frame on the exact edges and code rows (index in the sent order, primary bit, count,
width/height, primary-relative left/top) for every reported monitor.
| Run | Result | Evidence |
|---|---|---|
| T2: connect 2 (3024×1964@200 % primary + 1920×1080@100 % at x −1920, different heights) → add 3rd above (y −1440) → swap primary → resize one (1600×900) → remove one → single | every step: verdict HONOURED, all monitors pass colour/edges/codes, 5 pointer checks OK | `logs/t2.log`, `png/t2-0-connect2.png` (4944×1964), `t2-1-add3.png`, `t2-2-swap-primary.png` (4944×3404), `t2-3-resize-one.png` (4624×3404), `t2-4-remove.png` (4624×1964) |
| T3: connect with the real 3-display arrangement (4112×2582 + 2×3840×2160 above) | 7680×4742, 3/3 correct, pointer (6000,1000) OK | `logs/t3.log`, `png/t3-connect3-real.png` |
| T4: server MaxNumMonitors 2, live 3-monitor layout | sent 2/3 (primary + touching left), server accepted, 2/2 correct | `logs/t4.log`, `png/t4-truncated.png` |
| T7: MaxNumMonitors 4, A=B=1300, 4×1920×1080 | cut to 3 by area budget, 3/3 correct | `logs/t7.log`, `png/t7-area-budget.png` |
| T5: stock-behaviour server (primary only) | server echoes 2 monitors in the Monitor Layout PDU, desktop 1920×1080 → verdict SINGLE (echo ignored); live 3-monitor layout ignored → stays SINGLE, `awaiting_server` | `logs/t5.log` |
| T6: 1000 layouts in a tight loop | 3 PDUs sent, 998 coalesced, final layout correct | `logs/t6.log` |
| TSan: 20 connect/disconnect cycles, `--hammer-all` (input, suppress, resize **and** set_monitor_layout / caps / report from a second thread) + timed layouts + 300-layout floods in flight | **0 ThreadSanitizer reports**, `naru.rdp` threads at exit 0; 16 cycles clean, 4 ended in a server-side drop (below) | `logs/tsan-cycles.log` |
Server-side drop seen under the hammer (not this feature's code): the FreeRDP shadow server
aborts a client that sends Suppress Output during a deactivation-reactivation
(`update_read_suppress_output: suppress output from client before activation, aborting`): the
engine's `naru_apply_suppress` may send while a DesktopResize reactivation is in progress — more
likely with multi-monitor because every layout is a reactivation. **For the engine owner:** don't
send Suppress Output between Deactivate All and the next Confirm Active.

### Real Windows 11 host (build 26300, `Tools/winhost`, 08:27–08:33, read-only except one run)
Caps from Windows: **MaxNumMonitors 16, MaxMonitorAreaFactorA 8192, B 8192**.
| Case | Windows | Time to answer |
|---|---|---|
| connect with 2 (2560×1600 @200 % primary + 1920×1080 @100 % at x −1920) | honoured: desktop 4480×1600; Monitor Layout PDU + ResetGraphics list both monitors primary-relative (negative x kept); **per-monitor DPI applied: 192 dpi (200 %) and 96 dpi (100 %)**, bounds (0,0 2560×1600) and (−1920,0 1920×1080) as read by a per-monitor-DPI-aware PowerShell (`screens.ps1`) in the session | at connect |
| connect with 3 in an L (left + above) | honoured: 3840×2160, all three listed | at connect |
| live 1 → 2 (left), 2 → 3 (row of 1920/1280/1600 with different heights, 200 % on one), → 1, → 3, swap primary (same box) | all honoured; swap produced a ResetGraphics with the new order | 0.08–0.5 s |
| live: monitor above / below primary (2 monitors), 2560×1600@200 % + one above | honoured | 0.08–0.36 s |
| live: 3840×2160 single; 2×2560×1440 row; 3×2560×1440 row (7680×1440); 2×3840×2160 row (7680×2160) | honoured | 0.07–0.5 s |
| live: **3+ monitors not in one row/column** — L (left + above), (right + below), 2×2 grid | **silently ignored** (no DesktopResize, no ResetGraphics; `awaiting_server` stays) — reproducible in 3 sessions; the same L at connect time is honoured | never |
| live → single 1920×1080 at the end of every session | honoured | 0.08–0.4 s |
Consequences: (1) connect-time and live layouts are not equivalent on Windows; the real
3-display arrangement of the test Mac (built-in below two externals) is exactly the ignored kind
— 2b must send such layouts at connect (`set_monitors`) and, at runtime, reconnect instead of
Display Control when `MonitorEngineBridge.windowsTakesLive` is false or `awaiting_server` times
out. (2) Per-monitor scale works on Windows 11 (pixel-exact 2× and 1× monitors in one session).
(3) The ResetGraphics list is primary-relative on Windows too; the facade's rebase handles any base.
Not seen: a Windows MaxNumMonitors below 16 (policy not changed — rule 3), more than 3 monitors
live except the ignored grid, portrait orientation, H.264 above 4096 px per monitor beyond the
3840 used.
**Incident note (input on the live desktop):** the one session with `--run-at` (Win+R + typed
PowerShell, `mm-w1`) produced the screens file for 2 of 5 runs; 3 runs left no file and no
screenshot of where those keystrokes went (the user was actively typing in their own app at the
time). No later session sent any input. Do not use `--run-at` on the live host while the user is
at the machine; use `remote.sh` with a screenshot between steps if a dump is needed again.

### Not verified
Windows Server / RDS, xrdp, GNOME RD; a host that limits MaxNumMonitors (only the test server's
override); auto-reconnect actually re-announcing a changed layout (code path read, not forced);
portrait/rotated monitors; ASan run of the whole probe (only the C unit tests run under ASan);
`patches/0007` under real traffic (our facade never sends more than MaxNumMonitors, so the bug
cannot trigger through Naru; the staged engine was built, not run).

## 14. Phase 2b — windows, renderer, input (2026-12-17, as implemented)

### 14.1 Status per B-item
| Item | State | Where |
|---|---|---|
| B1 RDPSession | **done** — `start(display:layout:…)` (set_monitors before connect; refused → logged, connects single), monitor callback → `rdpSession(_:monitorLayout:)` (default no-op), `setMonitorLayout`, `displayCaps`, `monitorReport()` | `RDPSession.swift` |
| B2 renderer | **done** — per-view source by *key*; each `Desktop` carries its own key→fbRect map (from the planned layout whose bounding box equals the allocated desktop; corrected by the server report via `applyServerMonitors`), so a view always samples a desktop with that desktop's rectangles: a layout change shows in every view exactly when its desktop is promoted. Per-monitor textures ("regions") when the box > 16384 px, dead area > 25 %, or `NARU_PER_MONITOR_TEXTURES=1`; one texture otherwise (single window: unchanged path). Promotion: every mapped monitor ≥ 90 % painted (dead area ignored) or 1 s after a partial paint. In-flight counted per slot over all views. | `MetalRenderer.swift` |
| B2 dirty wake | **done** — `FrameSignal.Tap` per view (dirty / paused / force / region); `upload` wakes only views whose region meets a dirty rect; promotion = `forceRedrawAll`. The global `forceRedraw` flag is gone (per tap). | `Support.swift` |
| B3 view | **done** — `monitorKey` / `wholeIfMissing`, input view→fb through the shown source (1:1 + monitor origin; negative remote origins handled by the fb origin), shared `PointerCoalescer` (moves coalesced per session), shared `KeyboardTranslator`, `multiMonitorInput` (moves tracked while not key, first click goes through), `focusGained(sync:)` | `MetalDesktopView.swift` |
| B4 monitor windows | **done** — `MonitorWindowController` (borderless full screen at the monitor's area / titled window of the monitor's size; close = disconnect the session) | `MonitorWindowController.swift` (new) |
| B5 controller | **done** — start / ⌃⌥⌘D / ⌃⌥⌘F (all monitors windowed ↔ full screen) / notch / window resize (0.6 s debounce) / window moved to another display / hot-plug (observer) / adaptive Retina → `relayout` → Display Control, or a quiet reconnect when Windows would ignore it (`windowsTakesLive` false, 2.5 s no-answer timeout, no Display Control) or the H.264 envelope is crossed; collapse to one window on SINGLE/MISMATCH (settled 1 s) with a notice; truncated layouts close extra windows; overlays on every window (one model, fade together); focus moves between session windows without key release / focus-in; presentation options and occlusion aggregated over all windows; HUD rows "Per window fps/Hz", "Monitors", "Layout", "Desktop" | `SessionWindowController.swift` (extension at the end) |
| B6 interpolation | **decided: off while several monitors are shown** (`MetalRenderer.setMultiMonitor`): the interpolator takes one frame stream of the desktop's size; a 2–3 monitor desktop (up to 7680×4742) is far beyond its per-frame budget, and per-monitor interpolators need one VT session per size (+~120 MB each). HUD says "off (several monitors)". Per-view interpolation = future work. HDR per view: not started. | |
| B7 tests | **done offscreen**; on-screen part pending (§14.6) | harness `build/multimon-tests/onscreen/` |

### 14.2 Decisions
- **Closing any window of a session disconnects it** (monitor windows' close button included): a remote monitor without a window would leave windows / the taskbar where nobody sees them.
- **⌃⌥⌘M in multi-monitor** hides the app (borderless windows cannot be miniaturised); the Dock icon or ⌘Tab brings all windows back.
- **⌃⌥⌘F / green button / bar / overlay "Leave Full Screen" in multi-monitor**: every monitor becomes a window on the same display (session override; again = the profile's forms).
- **Display appears**: used only if the profile has an entry for it (a remembered display comes back automatically). There is no "all displays" mode in the model — see request in the final report. **Display gone**: full-screen entry → its monitor is removed live; window entry → its window moves to the main display (MonitorPlan rule); fewer than 2 usable → one window + notice.
- New monitor windows during a live change appear only when the desktop with their monitor is on screen (2.5 s fallback), so no black / old-layout window is ever shown. At connect they appear at once with the connecting card.
- Keys for views are stable per profile entry + column, so a re-plan keeps windows.

### 14.3 H.264 limit for multi-monitor: per monitor
Windows encodes one GFX surface per monitor. Evidence: real-host 2a logs `mm-w1`/`mm-w2` — a session that connected at 1920×1080 took live layouts with desktops 4800×1080, 4160×1600 and (2a table) 7680×2160 (all monitors inside 4096 / 36 864 MB) and kept running; the only failure ever seen is one monitor of 4112×2582 (chrome.md). So the envelope is checked per monitor (`SessionWindowController.fitsCodec(RemoteLayout)`, `LayoutOptions.codecLimits` for `.preferH264`).

### 14.4 Native resolution vs H.264 (coordinator requirement, `profile.display.largeDesktopPolicy`)
Code: `SessionWindowController` — `desiredDisplay()` caps only under `.preferH264`; `applyResize()` (single) and `sendOrReconnect()` (multi) call `modeSwitchNeeded(inside:)`; `switchDisplayMode()` does the quiet reconnect; `h264Session` is set at connect (and after an auto-reconnect) from the connect-time size/layout (+ profile codec allows H.264). Rules: H.264 session + wanted outside → reconnect now (min 3 s between switches); non-H.264 + wanted inside → reconnect once the size has been stable ≥ 1 s; both outside / both inside → live resize. Quiet reconnect: new engine session in the same window(s), no overlay, no phase change, last frame kept by the renderer until the new desktop is painted, notice "Switching display mode…" (3 s); not counted as unstable (a new engine session; the window's unstable logic counts only auto-reconnects). HUD graphics row gets "— H.264 unavailable at this size (above 4096×2304)" while `!h264Session`. Verified locally (harness `h264`): 640×420 window → 4112-px-wide window = 1 quiet reconnect, desktop 4112×544 uncapped, phase stayed "connected", overlay hidden; back to small → 1 reconnect 1.0 s later; multi full screen 4112×2582+3840×2160 connects uncapped (non-H.264 session), ⌃⌥⌘F to windows → one reconnect after 1 s (H.264 again), back to full screen → one reconnect. **Real host not verified by me** (see report).

### 14.5 Engine fix: nothing goes out during deactivation–reactivation
`naru_session.c`: `naru_cmd_drain` returns early (queue kept, event reset) while `!freerdp_is_active_state` — input, Display Control, monitor layouts, suppress; `naru_monitors_drain` likewise (also from its retry timer). Suppress Output additionally paced: sent only when the wish has been stable 250 ms and the desktop unchanged for 1 s, and not while a layout we sent is unanswered (< 2 s) (`naru_monitors_reactivation_expected`, `naru_monitors_note_single_sent`); a one-shot FreeRDP timer re-applies it. Why the pacing: the gate alone still lost 9/24 cycles to the race where the server's Deactivate All is in flight while the client is still active (server-initiated resizes right after connect).
TSan stress (`build/multimon-tests/phase2b/stress-loop.sh`, 24 cycles, hammer-all + layouts + 300-layout flood): **24 cycles: 0 ThreadSanitizer reports, 0 "suppress output … before activation, aborting" (before: 9 of 24 with the gate only; 2a: 4 of 20), `naru.rdp` threads 0 after every cycle**; 3 cycles ended early because the test server crashed (below) — `stress-loop.log`. The FreeRDP shadow test server itself segfaults in `rfx_encode_rgb` under this load (crash reports 09:05, 09:19) — a test-server bug; the loop restarts it.

### 14.6 Verification
Offscreen (screen locked; harness draws hidden windows with `MetalDesktopView.drawWhenHiddenForTests`, reads back the drawable via `MetalRenderer.drawableHook`):
| Run | Result |
|---|---|
| windowed (built-in 600×360 pt + 27USD35 600×360 pt, built-in primary): connect, pixel checks (drawable == monitor size, 4-px white frame exactly at the view edges, colour inside, code rows = planned monitor), pointer move + click on both windows (fb coords exact, server echo matches), resize monitor window (live), ⌃⌥⌘D off/on, simulated unplug + re-plug | 22/22 PASS |
| same with `NARU_PER_MONITOR_TEXTURES=1` (2 textures) | 22/22 PASS |
| same with the external display as primary | 21/22 (one test-expectation artefact) |
| full screen both displays, notch off: 4112×2582 + 3840×2160 (desktop 4112×4742) | 4/4 PASS; notch on 4112×2658: 4/4 PASS; notch toggle live, ⌃⌥⌘F windows ↔ full screen, ⌃⌥⌘D from full screen: PASS (one harness check fixed afterwards, not re-run: the auto-mode classifier refused further full-screen runs) |
| single-desktop server (`scripts/test-gfx-server.sh`) | collapse to one window in 0.9 s + notice, then resized to the window |
| flap relay (3 s cuts) | overlay up/down identical on both windows in 120 samples |
| h264 (single window) | 5/5 PASS (§14.4) |
| 30 open/close cycles of a 2-monitor session | live engines 0 after each, threads flat (25), `leaks` 415 leaks / 19 856 B after 3 and after 30 cycles (= the known AppKit baseline), footprint 118.7 → 120.9 MB |
| geometry package | 40/40 XCTest |
**Pending on-screen** (run `build/multimon-tests/onscreen/run-all.sh` when unlocked, ≤ 3 min): per-view presented fps at 120 Hz vs 60 Hz (offscreen links are throttled to ~4 fps while locked; an earlier unlocked run gave 60.7 / 57.3 fps from a 60-fps-limited server), real visibility/occlusion, presentation options, the connection bar per display (C4), the two full-screen runs.

### 14.7 Files changed in 2b
`Sources/NaruSession/`: `MetalRenderer.swift`, `MetalDesktopView.swift`, `Support.swift`, `RDPSession.swift`, `SessionWindowController.swift`, `MonitorWindowController.swift` (new), `SessionMenu.swift` (front session incl. monitor windows), `Strings.swift`, `MultiMonitor/MultiMonitorLayout.swift` (codecLimits), `MultiMonitor/MonitorPlan.swift` (codecLimits), `MultiMonitor/DisplayArrangement.swift` (test override); `Resources/ko.lproj/Localizable.strings`; `Sources/NaruEngine/naru_session.c`, `naru_monitors.c`, `naru_internal.h`. Interpolation: only the §7k HUD call site.

## 15. "All displays" mode (`MonitorMode.all`, 2026-12-17, as implemented)

**Behaviour.** Profile → Display → "Use": One window / Several remote monitors / **All displays** ("모든 디스플레이").
Every connected display = one borderless full-screen remote monitor (columns 1). Primary (taskbar) = the display
the session window is on when the layout is entered (start or ⌃⌥⌘D), else the built-in panel (`CGDisplayIsBuiltin`),
else the Mac main display, else the first. `useNotchArea` applies. The profile's `monitors` entries are kept but
ignored (switching back to "Several" restores them). Needs "Follow the window size" like `.multi`
(`usesMultipleMonitors` = followWindow && (multi && entries ≠ ∅ || all)).
- **Hot-plug**: a display that appears is added (the existing relayout path: Display Control when Windows takes it
  live, else the quiet display-mode reconnect); one that goes is removed; < 2 left → one full-screen window + the
  "displays changed" notice; when a second comes back, the layout is entered again automatically (`displaysChanged`
  while `multiWanted`). In `.multi` nothing changed: a display without an entry is never used (unit-tested).
- ⌃⌥⌘D one window ↔ all displays; ⌃⌥⌘F all windows (2/3 of each display) ↔ full screen; a window moved to another
  display is not re-bound in this mode (each display has its own monitor).
- View keys stay stable across re-plans: synthesized entries get a fixed id per display
  (`MonitorPlan.stableID(forDisplay:)` = the CoreGraphics display UUID; FNV hash for "display-N").

**Code.** `NaruModel/ConnectionProfile.swift` (`MonitorMode.all`, `usesMultipleMonitors`; unknown values still decode
to `.single`). `MultiMonitor/MonitorPlan.swift` (`make(…, primaryDisplayUUID:, allDisplaysForm:)` → synthesizes
entries with `allDisplayEntries` and runs the `.multi` rules on them). `MultiMonitor/MultiMonitorLayout.swift`
(`LocalDisplay.isBuiltIn`, default false) + `DisplayArrangement.swift` (sets it). `SessionWindowController.swift`
(`allPrimaryUUID` noted in `startMulti` / `enterMultiFromSingle`; `computePlan` passes it and `formOverride`;
`toggleMultiFullScreen` / `windowMovedDisplay` handle `.all`). `NaruLibraryUI/DisplayChooser.swift` (picker entry;
read-only miniature with every display filled, "Remote monitors: N" + Refresh Displays, caption; notch toggle as
before), `Strings.swift` / `KoreanStrings.swift` (`displays.all`, `displays.all.caption`).

**Tests.**
- `geom/Tests/NaruMultiMonTests/AllDisplaysTests.swift` (+10; package now 52/52 incl. 2 audio-argument tests):
  1 / 2 / 3 displays, primary from the window's display / built-in when unknown / main when there is no built-in,
  notch on/off, hot-plug sequence 1→2→3→2→1→2 (every display and nothing else, primary stays, entry ids stable),
  primary display unplugged and back, profile entries ignored, `.multi` does not auto-add, windows override,
  stable ids, model decode (`all` round-trips, old `multi` unaffected, unknown → `.single`).
  Run: `cd build/multimon-tests/geom && swift test --scratch-path ../../../.build-mm-geom`.
- End-to-end, local multi-monitor test server, hidden windows (`DRAW_HIDDEN=1 MMTest all PORT`; screen locked;
  log `phase2b/logs-all/all-offscreen.log`): **29/29** — 3 real displays (built-in 4112×2582 + 27USD35 + MSI,
  desktop 7680×4742) honoured, every view pixel-exact (size, frame, colour, code rows), primary on the built-in;
  simulated unplug → one window full screen + notice; re-plug → added automatically, pixel-exact; a fourth
  (virtual) display → 4 monitors honoured (8960×4742; a non-row layout → display-mode reconnect, as designed), its
  view skipped in readback (a simulated display has no screen, so no display link); removed again → window closed;
  ⌃⌥⌘D off/on, pixel-exact; ⌃⌥⌘F windows (5120×3212) and back; live engines 0 after close.
  Same build, `MMTest windowed`: 22/22 (no regression).
  Harness note: the code-row comparison ignores the test server's monitor-count byte, which the shadow test bench
  keeps from an earlier 4-monitor connection after a reconnect with 3 (index / primary / size / position compared).
- On screen (pending, screen locked): `onscreen/run-all.sh` now ends with `all-displays` (≈ 5 s, both/all displays
  full screen, dimmed).

**Not verified**: real hot-plug (cable), a real Windows host in this mode, the editor screenshot (screen locked).


## 16. On-glass and real-host results (orchestrator, 2026-12-17)
Local on-screen batch: all scenarios pass (HANDOFF §0f; `windowed-swap` needed a test fix). Real Windows,
full screen on 2 and 3 displays: HANDOFF §0g (`Tools/winhost/onscreen-multimon.sh`, MMTest `realhost`).
Not covered: moving content on the 60 Hz externals (needs input to move a window there), portrait, real unplug.
