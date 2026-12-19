# Session chrome: escaping a borderless full-screen session

## PHASE 2 (window track, 2026-12-17 ~08:45) — STATUS: connected and verified (local + real Windows)
W = `/private/tmp/claude-501/s/773180564591/scratchpad/window-work` (harness `W/harness`,
`WindowTest all|gesture|hang|signout|shots|flap|real <port> <tag>`, logs `W/*.log`, shots `W/shots/`).

**Code (all builds clean, `swift build --scratch-path .build-window`):**
- C1 `KeyboardTypes.escapeHatchKeys` += D, M, Esc (asserted == `ChromeAction.escapeHatchKeyCodes`).
- C2 `SessionWindowController`: `chrome`; `perform(_ ChromeAction)` = single entry for bar, bar
  "…" menu, title-bar "⋯" menu (rebuilt from `ChromeAction.barButtons + moreMenuSections`, same
  availability/check-mark rules `ConnectionBarModel.isAvailable/isOn`) and ⌃⌥⌘ keys.
  `setBorderlessFullScreen` (styleMask `[.borderless,.miniaturizable]`, `[.managed,.fullScreenNone]`,
  level normal, autosave name suspended, tab group left/rejoined), `applyFullScreenFrame`
  (notch on = `screen.frame`, off = below `safeAreaInsets.top`), presentation options on
  key/resign/miniaturize, `screensChanged`/`applyDisplays` → `FullScreenRecovery`; green button via
  `SessionWindow.toggleFullScreen` override (+`canBecomeKey`); `start()` = borderless first, then
  preflight, then connect (the old `waitingForFullScreen` path is gone).
  ⌃⌥⌘M in full screen: **a borderless window cannot miniaturise (measured no-op)** → leaves full
  screen, minimises, re-enters on deminiaturise.
  ⌃⌥⌘D: multi-monitor windows don't exist yet → beep + notice (single profile).
  ⌃⌥⌘⎋: capture suspended until a click in the session (local mouseDown monitor) or re-key.
  Remote sign-out (ERRINFO 0x2, 0xC) closes the window; 0x5/0x1/errors keep the overlay.
  Link grade for the bar dot every 2 s.
- C3 `MetalDesktopView` (shared, marked `[chrome C3]`): protocol requirement
  `isPointerOverChrome(_:)`; `mouseMoved` drops moves over the bar (arrow cursor), button-down and
  scrollWheel over the bar dropped (ups/drags always go); `cursorUpdate`.
- C6 overlay "Leave Full Screen" (connecting / reconnecting / disconnected, full screen only).
- Pre-connect: missing shared folders → notice (non-blocking), folders read off-main ≤10 s,
  mic/camera `AVCaptureDevice.requestAccess` (skipped without usage string), denied → notice.
- **Codec size cap (real Windows finding) — superseded 09:35 by `largeDesktopPolicy` (multimon.md §14.4: `.nativeResolution` default = no cap, quiet reconnect across the envelope; `.preferH264` = this cap):** resizing to 4112×2582 (built-in panel at 2x)
  mid-session made Windows end the session with ERRINFO_GRAPHICS_SUBSYSTEM_FAILED (2 of 2 runs;
  auto-reconnect then came back on ClearCodec). `desiredDisplay` (follow-window only) now keeps
  the desktop within H.264 limits (width ≤ 4096, ⌈w/16⌉⌈h/16⌉ ≤ 36 864): full screen 3856×2422,
  notch on 3800×2457 → no failure, AVC444v2 kept. Picture is scaled ~0.94 on the built-in panel.
- "Trust once" now covers the window's auto-reconnects (same fingerprint → no second sheet).
- **Anti-flash (reconnect storms):** overlay changes cross-fade 0.18 s, card content updates in
  place, hidden only after the first new frame is presented; after an auto-reconnect it stays
  2.5 s more, and with ≥2 reconnects in 30 s it stays until 10 s of stable connection. Title, tab
  title and bar phase follow the *presented* phase. `unstable` disconnect → "The connection keeps
  dropping" (en/ko). Engine storm status is translated (en/ko).
- Strings: `Strings.swift` + `Resources/ko.lproj/Localizable.strings` (13 new keys, en/ko complete).

**Measured (real session window, built-in display):**
| Check | Result |
|---|---|
| ⌃⌥⌘F / green button (real click) / bar button / overlay button | all enter/leave the same borderless FS; frame restored exactly |
| Remote size follows (local GFX server) | windowed 2560×1544 → FS 4112×2582 (0.6 s) → notch on 4112×2658 (1.0 s) → off → leave 2560×1544 (pre-cap numbers) |
| Real Windows (after cap) | 2560×1544 → 3856×2422 (0.38 s) → notch on 3800×2457 (0.68 s) → off (0.69 s) → leave (0.36 s); cert + NLA credential sheets shown and answered by test hook, connected 4.5 s |
| Reveal at top centre (dwell) | 0.498 s, 0.490 s (2 runs) |
| 0.3 s graze / 1.5 s in top-right corner | no reveal |
| Pointer moves over bar / elsewhere sent to engine (counting hook in RDPSession.mouseMove) | 0 / 20 |
| Hide delay | not re-measured in the real window (harness artefact; component harness: 0.72 s) |
| ⌃⌥⌘ I D Esc L F F M R W while connecting to 10.255.255.1 in FS | each performed (HUD, notice, release, library hook, leave/enter, minimise, reconnect, close) |
| ⌃⌥⌘M in FS | minimised, Dock/menu bar back, returns to FS on restore |
| Display gone (simulated) | leaves FS, titled window on remaining display |
| Flap relay 1.5 s / 0.3 s, server kill+restart, dead address — window luma every 100 ms for 25 s | after the first connect: one steady "reconnecting" state, luma 46.1–48.5 (max step 2.4) / 46.1–48.5 / 45.0–46.2 (1.2); dead address 17.3–22.8; title changes 4/3/4/2, bar phase changes 3/2/3/1 (whole runs incl. final disconnect) |

**Open finding for the renderer owner (sent to orchestrator):** before the first remote update
(first connect ~0.7 s; after a reconnect's desktop resize ~0.2 s via `pendingMaxAge` promotion)
the window shows the freshly allocated gdi buffer, which is bright (luma ~123 vs ~46). This is a
real white flash not fixable from the overlay. Fix belongs in MetalRenderer.setFramebuffer/draw.

**C4 done by the multi-monitor 2b agent** (multimon.md §14; bar attached to every full-screen monitor window, on-screen check pending). **Not done / not verified:**, C5 (app "Session" menu in
Sources/Naru, bar-position setting in LibraryUI) — not my files; external-display runs (user asked
for built-in only); real swipe/Mission Control gestures, Stage Manager, VoiceOver, real unplug;
mic/camera denied path (this process is authorised); USB "in use by macOS" banner (needs a C
event); pointer/bar test on real Windows (no input to the user's desktop allowed).
On-screen testing still needed: none required for these items; optional: hide-delay re-measure
(one ~5 s run), external display FS (one run).

| File | What |
|---|---|
| `ChromeCore.swift` | `ChromeAction` (+ ⌃⌥⌘ keys), `EdgeRevealDetector` (top-edge reveal), `LinkGrade`, `FullScreenRecovery` — pure, unit-tested |
| `ChromeStrings.swift` | `ChromeL10n` (en + ko built in), `ChromePreferences` (bar position, pin, hint count) |
| `ConnectionBar.swift` | `ConnectionBarModel`, `ConnectionBarView`, `FullScreenHintView`, `NonFocusingHostingView` |
| `SessionChromeController.swift` | per-session controller: overlays on each full-screen window, pointer tracking, reveal/hide, hint |
Harness + tests + screenshots: `build/multimon-tests/chrome/` (`swift test`: 10 tests pass;
`ChromeHarness shots|behaviour`; `shots/`).

## 1. The escape paths

| Path | Works when | Notes |
|---|---|---|
| **Connection bar** (top centre, auto-hiding) | the app is active and the bar position is "top" | push the pointer against the top edge of any display that has a session window; buttons: leave full screen, minimise, displays (multi-monitor profiles), library, connection info, disconnect, "…" (reconnect, Ctrl+Alt+Del, notch area, send Mac shortcuts, release keyboard, hide bar), pin |
| Bar held open | while connecting / reconnecting / disconnected | so Cancel/Disconnect/Leave full screen are always one click away in failure states |
| **⌃⌥⌘ shortcuts** | always (main thread, before any engine call; never swallowed by the event tap) | F leave/enter full screen · M minimise · D one window ↔ monitor layout · L library · I info · W disconnect · R reconnect · **⎋ release keyboard** (stop sending ⌘Tab etc. to the session until it is clicked) |
| ⌘⌥Esc Force Quit | always | never swallowed (code check below) |
| ⌘Tab / Mission Control | when "send Mac shortcuts" is off, or after ⌃⌥⌘⎋ | app switching restores the menu bar/Dock (measured) |
| Hint | first 3 full-screen entries, "Don't Show Again" | non-blocking, auto-hides after 6 s |

**Keyboard checks (code, `SystemShortcutCapture.shouldCapture`):** `if cmd && ctrl && opt
{ return false }` (every ⌃⌥⌘ combination passes, so all chrome shortcuts incl. ⌃⌥⌘⎋), `if cmd
&& opt && keyCode == escape { return false }` (Force Quit); nothing is swallowed unless Naru is
the active app; key-ups only if their key-down was. ⌃⌥⌘ handling happens in
`SessionWindow.performKeyEquivalent` on the main thread; engine input is queued (engine.md), so
a hung protocol thread cannot block an escape. Caveat: `naru_session_resize` briefly takes
`disp_lock`, which the protocol thread holds while writing a layout PDU — the chrome never calls
it; layout changes from the chrome go through the controller's debounced path.
New shortcuts checked against macOS' own ⌃⌥⌘ uses (⌃⌥⌘8, ⌃⌥⌘, ⌃⌥⌘.): no collision (test).
**No double-tap/hold-modifier exit:** Windows uses lone modifier taps (Win = Start, Alt = menu
bar, Shift×5 = Sticky Keys, double Ctrl = PowerToys "find my mouse"); any such gesture would
collide. Not added.

## 2. Reveal gesture (decision and evidence)

- Hot zone: the top 2 pt of a display (the pointer can only be there when pressed against the
  edge), centred span = 40 % of the width, clamped 320…720 pt. The corners stay free for
  Windows' caption buttons and the start of tab strips.
- Reveal after **0.45 s dwell**, or at once after **24 pt of upward push** against the edge
  (mouse-event deltaY). Users throw the pointer to the top and click a remote title bar/tab in
  ~0.2–0.35 s; 0.45 s stays out of that.
- Hide 0.8 s after the pointer is ≥ 24 pt away from the bar; never while pinned, a bar menu is
  open, or the session is not connected.
- Tracking is a 30 Hz poll of `NSEvent.mouseLocation` while the app is active and a session
  window is visible (it also sees the pointer in the menu-bar band above a window that ends
  below the camera housing, and on any display), plus a pass-through local monitor for deltaY.

Measured on this Mac (`shots/behaviour.log`, built-in + MSI, real pointer moves):
| Step | Result |
|---|---|
| pointer at the top centre of the built-in (in the band above the window), 0.25 s | not revealed |
| … kept there | **revealed after 0.50 s**, on the built-in |
| pointer moved away | hidden after 0.72 s |
| 1.5 s in the top-right corner | not revealed |
| 0.3 s at the top centre, then away (throw-and-click) | not revealed |
| top centre of the MSI | **revealed after 0.48 s on the MSI** (bar only on that display's window) |

## 3. Bar behaviour (evidence)

- **Clicks never reach the session:** first measurement found a click on the bar's label area
  delivered to the session view underneath — NSHostingView passes clicks on content without a
  gesture to the view behind. Fixed: the whole capsule is a tap target (`contentShape` +
  no-op tap on the bar's root; buttons keep priority). After the fix: 0 mouseDown at the
  session view; the pin button still works (`togglePin` delivered); "…" menu opens and closes.
- **Focus:** after clicks on the bar, opening/closing its menu and an app switch, the session
  view is still first responder and the window key (`NonFocusingHostingView` refuses first
  responder; controls are `.focusable(false)`).
- **mouseMoved still reaches the session view under the bar** (20 of 20 moves; tracking areas
  are independent of hit testing). Phase 2: MetalDesktopView must ask
  `SessionChromeController.isPointerOverChrome(window:pointInWindow:)` before sending pointer
  moves/buttons/wheel (§6, step C3).
- **Notch:** with the notch area on (window = full panel) the bar starts below the housing
  (`attach(window:topInset: safeAreaInsets.top)`); with it off (window below the housing) at
  the window's top. Screenshots `c-bar-notchOn-*`, `c-hint-notchOn-*`,
  `c-bar-notchOff-reconnecting-*` (light/dark × en/ko, looked at), `behaviour-more-menu.png`,
  `behaviour-revealed-{builtin,external}.png`.
- **Position preference (decision):** app-wide, not per profile (it is a user habit):
  `NaruConnectionBarPosition` = `top` (default) / `hidden` (shortcuts only; also from the bar's
  "…" menu). Pin state is app-wide too.

## 4. System UI, Spaces, failure paths

- Window level **normal (0)** + `presentationOptions = [.hideDock, .hideMenuBar]` while active.
  Measured window layers on screen: ours 0; Notification Center, Window Server overlays and the
  system's own panels sit on other (higher) layers, so the Force Quit panel, notifications and
  permission dialogs are never covered. A raised level (the notch probe's `statusBar + 1`) would
  cover other apps — rejected.
- **App switching** (measured): Finder activated → our window stays visible on the active Space
  at level 0 and the menu bar/Dock come back; re-activated → options back to hideDock+hideMenuBar
  (raw 10), window key, session view first responder.
- **Spaces/Mission Control** ("Displays have separate Spaces" off here): the borderless window is
  an ordinary window on the current desktop Space — no own Space; Mission Control shows it as a
  window; switching desktops leaves it behind (that is the escape a swipe gives). Not exercised
  with real gestures (no gesture injection). `collectionBehavior = [.managed, .fullScreenNone]`
  for the borderless state (it must not try to become a native full-screen Space).
- **Display unplugged:** `FullScreenRecovery.decide` (tested) → `.leaveFullScreen(onDisplay:
  main)` when the window's display UUID is gone; `.wait` with no display. Hook: the
  DisplayArrangementObserver from multimon.md §2 (no real unplug done).
- Connecting/reconnecting/error states: the bar is held open (Cancel = Disconnect, Leave full
  screen); the overlay gets a "Leave Full Screen" button too (§6, C6).

## 5. (A) Single-monitor full screen becomes borderless — decisions

- `startFullScreen` → the window becomes a borderless window on its display before connecting
  (no more waiting for `windowDidEnterFullScreen` and its 2 s fallback): the first desktop size
  is known immediately.
- ⌃⌥⌘F, the bar button and the **green button** all toggle the same borderless full screen.
  Green button: `SessionWindow.toggleFullScreen(_:)` is overridden to call the controller.
  Why: with "separate Spaces" off, native full screen blanks every other display; a single
  behaviour for single and multi-monitor; the notch option and the connection bar only exist in
  the borderless mode. ⌥-click on the green button still zooms (system behaviour).
- Leaving full screen restores the titled style, the saved frame and the tab group.
- Notch option: applies to single full screen (frame = `screen.frame` vs. below the housing).

## 6. Phase-2 patch plan (exact hook-up)

C1 `KeyboardTypes.swift` (keyboard owner): `escapeHatchKeys = ChromeAction.escapeHatchKeyCodes`
(adds D, M, Escape to F W L I R).
C2 `SessionWindowController.swift`:
- `private let chrome = SessionChromeController()`; in `init`: `chrome.model.host =
  profile.displayName`, `chrome.onAction = { [weak self] in self?.perform($0) }`.
- `performLocalShortcut(keyCode:)`: `guard let a = ChromeAction.forShortcut(keyCode:) else
  { return false }; perform(a); return true`.
- `func perform(_ a: ChromeAction)`: toggleFullScreen → `setBorderlessFullScreen(!isFS)`;
  minimize → `window?.miniaturize(nil)` (leave borderless first? no — borderless windows
  minimise fine; presentation options reset in `windowDidResignKey`); toggleDisplays →
  multimon.md P2-6; showLibrary / toggleHUD / disconnect (`closeSession`) / reconnect as today;
  releaseKeyboard → `stopShortcutCapture(); captureSuspended = true` (cleared on the next
  mouseDown in the session view or `windowDidBecomeKey`); sendCtrlAltDel → three
  `naru_send_scancode` (0x1D, 0x38, 0x153 down/up) through RDPSession; toggleNotchArea →
  session override of `useNotchArea` + relayout; toggleShortcutCapture → session override of
  `captureSystemShortcuts`.
- `setBorderlessFullScreen(_:)`: save `frame`, `styleMask`, tab group; `styleMask =
  [.borderless]`; `collectionBehavior = [.managed, .fullScreenNone]`; frame = screen.frame
  (notch on) or screen.frame minus `safeAreaInsets.top`; `chrome.attach(window:topInset:)`
  (inset = `safeAreaInsets.top` when the frame covers the band, else 0); `chrome.model.isFullScreen
  = true`; `chrome.showHintIfNeeded(on: screen)`; `scheduleResize`. Leaving: restore all,
  `chrome.detach(window:)`.
- `windowDidBecomeKey`: if full screen → `NSApp.presentationOptions = [.hideDock, .hideMenuBar]`;
  `windowDidResignKey` → `[]`.
- `SessionWindow.toggleFullScreen(_:)` override → controller toggle (green button).
- `start()`: `startFullScreen` → `setBorderlessFullScreen(true)` then `connect()`; delete the
  `waitingForFullScreen` path.
- State: `setPhase`/`rdpSession(_:stateChanged:)` → `chrome.model.phase`; not connected →
  `chrome.reveal()`; `updateHUD` tick → `chrome.model.grade = LinkGrade.grade(...)`,
  `qualityDetail = ChromeL10n.qualityDetail(rtt:kbps:)`.
- Display change (observer) → `FullScreenRecovery.decide(windowDisplayUUID:connected:)` →
  `.leaveFullScreen(onDisplay:)`: `setBorderlessFullScreen(false)` and centre the window on that
  display.
- `DesktopViewHost` gains `func isPointerOverChrome(_ event: NSEvent) -> Bool` →
  `chrome.isPointerOverChrome(window:pointInWindow:)`.
C3 `MetalDesktopView.swift`: at the top of `queueMove`, `button`, `scrollWheel`:
`if host?.isPointerOverChrome(event) == true { return }`; in `cursorUpdate`/`mouseMoved` over the
chrome set `NSCursor.arrow`.
C4 Multi-monitor windows (multimon.md P2-5): one `attach` per full-screen MonitorWindow, the same
controller (the bar appears on the display whose top edge is pushed — measured).
C5 App menu (`Sources/Naru/main.swift`) / Help: a "Session" menu listing every `ChromeAction`
with `keyEquivalent` + `[.control, .option, .command]` (titles from `ChromeL10n.title`), and
"Session Shortcuts" (`ChromeL10n.shortcutsTitle`) in Help. Settings (LibraryUI SettingsView):
"Connection bar: Top / Hidden (shortcuts only)" bound to `NaruConnectionBarPosition`.
C6 `SessionOverlay.swift`: `OverlayModel.onLeaveFullScreen` + a "Leave Full Screen" button shown
while full screen in the connecting/disconnected states.

## 7. Not verified
- Real three-finger swipes / Mission Control gestures (no gesture injection); a real display
  unplug; Stage Manager; Secure Input interplay with ⌃⌥⌘⎋ (Secure Input stops the tap
  anyway, so ⌘Tab works then).
- VoiceOver navigation of the bar (labels are set; not run with VoiceOver).
