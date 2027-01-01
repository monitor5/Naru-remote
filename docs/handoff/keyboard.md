# Keyboard layer handoff

Files (all in `Sources/NaruSession/`):
- `KeyboardTypes.swift`: `KeyAction`, `CapturedKeyKind`, scancode / Mac keycode / flag-bit constants, override table, smart-mode key sets.
- `KeyboardTranslator.swift`: `KeyboardTranslator` (pure; injectable `scancodeLookup`) and `ModKey`.
- `SystemShortcutCapture.swift`: the CGEventTap.
- `TextInputBridge.swift`: the input-method bridge.

The NaruSession target builds clean (no errors, no warnings) together with the session agent's files.
Standalone test package: `/private/tmp/claude-501/s/773180564591/scratchpad/keyboard-test/`. It symlinks the four files and
`ConnectionProfile.swift`. A stub `NaruRDP` module embeds the table dumped from WinPR (built from the same two calls as
`naru_scancode_from_mac_keycode`, linked against `libFreeRDPAll.a`). Run it with
`swift build && .build/debug/KeyboardTests`. For a longer fuzz, use `swift build -c release -Xswiftc -enable-testing`
and then `FUZZ_SEEDS=30000 .build/release/KeyboardTests`.

## Translator model
- **Wire refcount.** `press`/`release` keep a count per scancode. A down goes out on 0→1 and an up on 1→0, so a physical Ctrl and the smart-⌘ synthetic Ctrl share one remote Ctrl. A release is never sent for a key that is not down.
- **One owner per hold.** Every hold has exactly one owner: a non-modifier key (`keys`), a physical modifier (`modWire`) or the smart-⌘ chord (`chord`: none/control/windows/alt).
- **Modifier state.** Left/right state comes from keyCode plus the device bits. The device-independent class bit is the master; if the class bit is set but there are no device bits, the key's own flagsChanged toggles it.
- **Reconcile on every event.** Each event re-checks the modifiers against its flags. Releases are applied always. Presses are applied only on keyDown/flagsChanged, so a lost flagsChanged heals on the next event.
- **Lazy re-press.** A modifier that is physically held but not on the wire is pressed with the next keyDown/flagsChanged. This happens after `syncModifiers`, `releaseAll` or a settings change.
- **Missing keyUp.** When an event's flags show the ⌘ class bit going from set to clear, every non-modifier key still down is released before any modifier. This also covers an IME-key ⌘ and a ⌘ that was never tracked.
- **Repeats and stray events.** A keyDown with `isRepeat` for a key that is down sends a repeat. A repeat for an unknown key is sent as a fresh press. A non-repeat keyDown for a key that is already down sends a release and then a press. A keyUp for an unknown key is ignored.

## Key table (on top of WinPR)
| Key | Sent as | Note |
|---|---|---|
| Fn 0x3F | nothing | WinPR mapped it to RWin |
| Kana 0x68 | Hangul 0x72 | |
| Eisu 0x66 | Hanja 0x71 | |
| JIS ¥ 0x5D | 0x7D | |
| JIS _ 0x5E | 0x73 | |
| Keypad = 0x51 | main-row `=` 0x0D | |
| F14 | ScrollLock 0x46 | |
| F15 | F15 0x66 | see below |
| Context menu 0x6E | Apps 0x15D | |
| Volume up/down/mute | 0x130 / 0x12E / 0x120 | |

These were already correct in WinPR and are kept: Help→Insert 0x152, F13→PrintScreen 0x137, ISO § →0x56, F16–F20, Clear→NumLock, JIS keypad comma→keypad decimal.

**Pause is not possible.** WinPR maps F15 to 0x146, which arrives as E0 46 (Ctrl+Break). Real Pause needs the E1 sequence. `naru_send_scancode` → `freerdp_input_send_keyboard_event_ex` drops bit 0x200 (extended1), and `freerdp_input_send_keyboard_pause_event` is not exposed. A facade function `naru_send_pause(session)` would be needed.

## Decisions (brief left open)
- **Smart Ctrl set.** These keys are sent as Ctrl+key:
  - letters A B C D F G H I K L N O P R S T U V W X Y Z
  - digits 0–9
  - Return, keypad Enter, ⌫, ⌦
  - `[ ] - = / , .` and keypad + / −
  - Home, End, PgUp, PgDn
- **Win+key.** ⌘E and ⌘J, and any other key not in the Ctrl set, are sent as Win+key.
- **⌘Q and ⌘M stay local.** In smart mode they are never sent; `isLocalShortcut` returns true so AppKit's menu quits or minimises. This applies only when ⌘ is held alone (⌘⇧Q is Win+Shift+Q). In control/windows mode, Q and M are ordinary keys.
- **Comma and period are Ctrl.** VS Code uses Ctrl+, (settings) and Ctrl+. (quick fix); Win+. would only open the emoji panel.
- **Navigation idioms.**
  - ⌘← → Home, ⌘→ → End (synthetic Ctrl is released first)
  - ⌘↑ → Ctrl+Home, ⌘↓ → Ctrl+End
  - ⌘⌫ → Ctrl+Backspace (deletes a word, not a line)
  - Shift composes: ⌘⇧→ = Shift+End
- **⌥ is always Alt (right ⌥ = AltGr).** There is no ⌥←/→ word-jump idiom. Deferring Alt would break AltGr layouts, Alt-menu taps and Alt+key. Remote ⌥← is Alt+← (Back). Word jump is ⌃←/→, which works when system shortcut capture is on.
- **Synthetic chord modifier.** Ctrl is pressed once and held while ⌘ is held. It switches to Win (or to Alt for ⌘Tab) when a key of another class comes, and is released on ⌘ up.
- **Bare ⌘ tap = LWin press+release.** Only when ⌘ went down alone (no other key or modifier held) and nothing happened until ⌘ up: no key, modifier, Caps Lock, click or local shortcut. ⌘ held at focus-in never taps, so ⌘Tab-ing back in never opens Start. There is no timing threshold, because the translator is pure.
- **`noteNonKeyActivity() -> [KeyAction]` (added).** Call it on mouse-button down. With smart ⌘ held it cancels the tap and presses the synthetic Ctrl, so ⌘-click becomes Ctrl-click. Send the result before the click. The session view already does this.
- **Shortcuts from the capture path (smart mode only).**
  - ⌘Tab → Alt+Tab, with Alt held until ⌘ up. Repeats and Shift work.
  - ⌘` → Alt+Esc (cycles windows without UI, in the same Alt chord). The reverse direction is ⌘⇧Tab.
  - ⌘Space → Win tap.
  - In control/windows mode these are literal: ⌘Tab = Ctrl+Tab or Win+Tab.
- **IME keys are dedicated keys and never act as modifiers.** Press sends 0x72 (or 0x71) down; release sends it up. Rollover works and nothing can stick.
  - Only the key's own flagsChanged fires it. A key found held at focus-in, or seen only through flags, never fires.
  - If both settings name the same source, Hangul wins.
  - Caps Lock as source: each lock change sends one Hangul/Hanja tap and never 0x3A.
- **Caps Lock otherwise.** Each state change sends 0x3A down/up. `syncModifiers` records the state. `remoteCapsLockOn(modifierFlags:)` (added) gives the LED value for `naru_send_focus_in`; it is false when Caps Lock is an IME key.
- **Settings change.** Changing `settings` releases everything. A setter cannot return actions, so the releases are queued and prepended to the next call's result. `applySettings(_:) -> [KeyAction]` (added) returns them immediately.
- **`text()`.** Each UTF-16 unit is sent as a down/up pair. A surrogate pair is high↓ high↑ low↓ low↑, as in FreeRDP's own unicode injection; Windows emits a WM_CHAR per down and apps join the pair. CR, LF and CRLF become one Return (0x1C). Tab becomes 0x0F.

## How the view must call things
- **keyDown.**
  1. Check `isLocalShortcut`; if true, do the local action and don't consume (so ⌘Q/⌘M reach the menu). `isLocalShortcut` also marks ⌘ as used.
  2. If `shouldUseInputMethod(keyCode:modifierFlags:hasMarkedText: bridge.hasMarkedText)` is true and `bridge.handle(event)` returns true, stop.
  3. Otherwise send `translator.keyDown`.

  `hasMarkedText` is an extra parameter (default `false`).
  - Without marked text, only the main alphanumeric block goes to the input method, and only with no effective ⌘/⌃/⌥.
  - Effective means "not a nominated IME key": with right ⌥ as Hangul, right-⌥+A still goes to the input method.
  - With marked text, every key goes to the input method.
  - `handle` returns false when the input method answers with `doCommand(by:)` (insertNewline:, moveLeft:, …). Any text it committed has already been sent, and the view then sends the key as a scancode.
- **keyUp** → `translator.keyUp` (an unknown key is ignored, so it is safe after the input method consumed the down).
- **flagsChanged** → `translator.flagsChanged`.
- **Input context.** The view's `inputContext` returns `bridge.inputContext`. `handle` activates it if needed.
- **Focus.** On focus loss: `releaseAll()` and `discardMarkedText()`. On focus gain: `syncModifiers`.
- **Capture.** `start` when the session view is first responder of the key window, `stop` on resign. It swallows only while the app is active.
  - Swallowed: ⌘Tab, ⌘⇧Tab, ⌘`, ⌘Space, ⌘⌥Space, ⌃←↑→↓ (without ⌘), and F11 with no ⌘/⌃/⌥.
  - Never swallowed: ⌃⌥⌘ combos, ⌘⌥Esc, ⌃Space (Mac input-source switch), ⌘H/⌘M/⌘Q (they reach the view through performKeyEquivalent anyway). flagsChanged is never swallowed, so `.flagsChanged` is not delivered.
  - A keyUp is swallowed only if its keyDown was.
  - The tap is re-enabled after `tapDisabledByTimeout`/`tapDisabledByUserInput`. `stop` is idempotent, and a `TapHandle` deinit invalidates the port.

## Seam deviation
`NSTextInputClient` requires `func hasMarkedText() -> Bool`, and Swift forbids a property with the same name. So `TextInputBridge` is a plain `NSObject` and a private inner `Client` conforms to the protocol (with `@preconcurrency`). The public `var hasMarkedText`, `handle`, `discardMarkedText` and `inputContext` are as specified.

## Tests (standalone package)
- 555k checks pass in the debug run: 2,000 fuzz seeds × 300 events, plus about 30 scenario tests.
- The release run passes 8.3M checks (30,000 seeds, 9M events).
- A wire model replays every action and asserts:
  - no release of a key that is not down
  - no double press (except `isRepeat`, and only for a held key)
  - no scancode 0
  - unicode events balanced
  - the translator's own `wireDown` equals the model after every call
- After every scenario, `releaseAll` leaves nothing down, and a second `releaseAll` returns nothing.
- Fuzz covers:
  - random modifiers on both sides, with 5% of flagsChanged events lost and 4% missing device bits
  - keyUps dropped while ⌘ is held, repeats, Caps Lock, clicks, `text`
  - focus out/in, and random settings changes (both via the setter and `applySettings`)
  - local-shortcut queries
- Fuzz also asserts that releasing every physical key with events delivered leaves nothing down, even without `releaseAll`. The check is skipped only when the fuzzer dropped a keyUp under a ⌘ whose press and release events were both lost, because that is undetectable.
- The fuzz found two real bugs, both fixed by the flag-based missing-keyUp rule:
  - an IME-key ⌘ that was not tracked never released keys whose keyUp was lost
  - flag-only ⌘ state did not count as "⌘ held"

## Runtime status
- **SystemShortcutCapture.** Ran `start`/`stop` in the test executable. This machine already trusts the build environment for Accessibility, so `start` returned true; the tap was installed and removed cleanly. `stop` before `start`, and a double `stop`, are harmless. The untrusted → false path is a plain guard and was not exercised. `requestTrust` was not called. Swallowing was not exercised: the test app was never active.
- **TextInputBridge.** Smoke-tested in a headless `NSApplication` (Korean 2-Set input source). `handle(a)` was consumed and committed "a". `handle(Return)` was not consumed. keyUp is never consumed. Real Hangul composition did not happen because the app was not frontmost, so composition, the candidate window position and `doCommand` ordering are **untested at runtime**.
- **Nothing tested against a real server.**

## Contract / facade changes needed
1. `naru_send_pause(session)`, or support for bit 0x200 in `naru_send_scancode`, to make Pause/Break possible (F15).
2. None needed in `ConnectionProfile.swift`.

## Known limits
- **Mac "Caps Lock switches input source".** If this setting is on, Caps Lock events are odd; with Caps Lock as the IME key the user should turn it off.
- **Local Caps Lock state with the Mac input method.** With Caps Lock as IME key the Mac Caps Lock state still toggles locally. That only matters with `useMacInputMethod` (uppercase).
- **Capture ordering.** A key delivered through the capture path can overtake an older queued flagsChanged. Reconcile makes the state right, but the remote may see Tab before a Shift press that came just before it.

## 2026-12-17 (window track)
- F15 is now Pause (Ctrl+F15 = Break, `KeyboardTranslator.pauseScancode` 0x21D / 0x146); the two
  test expectations were updated and a Ctrl+F15 case added. Debug: 555,349 checks, 0 failures;
  release fuzz (30,000 seeds, 9M events): 8,304,738 checks, 0 failures.
- `escapeHatchKeys` now also has D, M and Escape (connection bar shortcuts, chrome.md).
