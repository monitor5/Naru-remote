# Handoff: NaruLibraryUI (connection library UI)

**State: feature-complete against the brief, runs, screenshotted in light/dark × English/Korean,
195 smoke checks + 15 keyboard-flow checks pass. 0 errors / 0 warnings from NaruLibraryUI**
(fresh scratch path, all files compiled). The whole app (`swift build --product Naru`) also
builds and links against the current `Sources/Naru/main.swift`.

```sh
cd "<project root>"   # path contains a space, always quote
swift build --target NaruLibraryUI --scratch-path .build-library 2>&1 | grep -E "error|warning: |Build complete" | sort -u
```

## The LibShots crash ("Array index out of range", harness main.swift:181)

Not a harness bug at heart — it exposed two real bugs in the quick-connect field:

1. **⌘Return did nothing.** `QuickSearchField.performKeyEquivalent` is never reached: the
   SwiftUI hosting view does not pass key equivalents down to AppKit subviews. So the typed
   address stayed in the field, the list stayed filtered to 0 rows, and the harness indexed
   row 3. Fix: `LibraryWindow.performKeyEquivalent` handles ⌘Return (and keypad Enter) when the
   first responder is the quick field's field editor.
2. **Return connected but the text came back.** After Return the model cleared `query`, but
   while a field is being edited its text lives in the window's *field editor*, which
   `NSTextField.stringValue =` did not update; the next keystroke re-sent the old text
   (`webCORP\kb@…`). `updateNSView` was also not reliably called. Fix: synchronous
   `LibraryViewModel.showQueryInField` hook set by the field; `QuickConnectField.show` writes
   the field editor and the cell, never touches an active IME composition (`hasMarkedText`),
   and is suppressed while the user's own edit is being copied into the model (`isTyping`).

Also added: **Return in the list connects, Space edits** (`LibraryWindow.sendEvent`; SwiftUI
`Table`'s primary action is double-click only; `open`'s 0.4 s repeat guard prevents a double
open if both fire). The harness itself was hardened (guards, sequential step queue, events
delivered to the window rather than via `NSApp.sendEvent`, so it does not depend on being the
active app).

## Files (all `Sources/NaruLibraryUI/`)

| File | Contents |
|---|---|
| `LibraryController.swift` | Public API used by `Sources/Naru/main.swift`: `shared`, `install()`, `showWindow()`, `open(urls:)`, `open(rdpURL:)`, `open(rdpLink:)` (raw string, for Microsoft-style links), `newConnection()`, `importRDPFiles()`, `focusQuickConnect()`, `showSettings()`. Env overrides for tests: `NARU_LIBRARY_DIR`, `NARU_IN_MEMORY_CREDENTIALS=1`. `LibraryWindow` (1100×700 default, min 720×560, frame autosave `NaruLibraryWindow`): ⌘K/⌘F/⌘L focus field, ⌘N new, ⌘I edit, ⌘⌫ delete (not while editing text), ⌘Return save+connect, Return/Space in list. |
| `LibraryView.swift` | `NavigationSplitView`: sidebar (All / Favourites / Recents with counts, Groups with rename/delete context menu + drop target, Ungrouped, Tags, "New Group" button, empty-groups hint); quick-connect bar; ad-hoc banner ("Return connects to X without saving · ⌘Return saves and connects"); `Table` (name with live-session dot → click focuses the session window, favourite star; address; account; group + tag capsules that collapse to "+N" instead of truncating; relative last-connected), sortable, draggable rows, context menu (Connect, Connect in New Window, Edit, Duplicate, Favourite, Move to Group ▸, Copy Address, Export .rdp, Delete); empty states (library / search with connect hint / favourites / recents / group); status bar (load issue + Dismiss, save error, transient status, "N connections · M open"); toolbar (Edit, Sort menu, New); text-prompt sheet for groups. |
| `QuickConnectField.swift` | `NSSearchField` representable: typing filters + preselects, ↑/↓ move selection, Return connects (selection or typed address, unsaved), Esc clears. |
| `ProfileEditor.swift` | Sheet 660×540, segmented tabs: **General** (name, computer, port, user, domain, password with Keychain "saved" seal + Clear/Undo — the secret is never read for display —, group picker incl. "New group…", tags, favourite, notes); **Display** (follow window / fixed + size presets + custom W×H, full screen, Retina, remote scale, smooth scaling); **Devices & Audio** (clipboard, clipboard files, sound, mic, camera, printers, smart cards, shared folders list with rename/remove/"Add Folder…"); **Keyboard** (⌘ mode with explanation, 한/영 and 한자 key sources, Korean keyboard type, Mac IME mode, system-shortcut capture, remote layout presets + custom hex); **Performance** (codec, network, six experience toggles, UDP); **Gateway** (enable, host, port, transport, bypass, own account incl. password); **Advanced** (certificate policy with warning, admin session, restricted admin, auto-reconnect + max attempts, extra FreeRDP arguments, read-only effective options from `ConnectionArguments.build`). Validation message + disabled Save; new connections focus the Computer field. |
| `SettingsView.swift` | Settings window: default ⌘ mode and Retina for new connections, confirm quit with open sessions, log level, about. |
| `Strings.swift` | `L10n`: bundle `Localizable.strings` by key → built-in Korean (when Korean is preferred) → English. `L10n.locale` is used for formatted strings and relative dates. |
| `KoreanStrings.swift` | **New.** Korean for all 262 keys; positional specifiers where word order differs. |
| `ConnectionStore`, `CredentialStore`, `QuickConnect`, `RDPFile`, `Preferences`, `LibraryViewModel` | As described in the previous note (still accurate); `LibraryViewModel` gained `showQueryInField`. |

## Korean

The app bundle has no `ko.lproj` (Resources has only Info.plist/icns/entitlements, although
Info.plist lists `ko` in `CFBundleLocalizations`), so the Korean table is compiled in. It is
used when `Bundle.preferredLocalizations(from: ["en","ko"], forPreferences: Locale.preferredLanguages)`
picks `ko`. No Resources change is needed; a future `ko.lproj/Localizable.strings` would override
it key by key. Checked by a script that every key exists in both tables with matching format
specifiers, and by formatting tests.

## How it was tested (nothing in the package; never the real Keychain or ~/Library/Application Support/Naru)

Harness: `/private/tmp/claude-501/s/040464070820/scratchpad/library/` — a throwaway SwiftPM
package whose `NaruModel`/`NaruLibraryUI` targets are symlinks to the real sources.

- `LibTests` (195 checks, pass in English and Korean): every mapped .rdp key; export→import round
  trip (UTF-16LE + BOM, CRLF, no password keys); decoding UTF-16LE with/without BOM, UTF-16BE,
  UTF-8 BOM, CP949, CP1252; quick-connect forms (`host`, `host:port`, `user@host`,
  `DOMAIN\user@host:port`, UPN, `[v6]:port`, `user@[v6]:port`, bare v6, `rdp://…`, password
  dropped, bad port, other schemes); `rdp://` URLs (simple, v6, Microsoft dialect incl.
  unencoded spaces, passwords ignored); `InMemoryCredentialStore`; `ConnectionStore` (search:
  case/diacritic/width-insensitive, multi-word; groups; favourites; recents; tags; duplicate
  copies passwords; delete removes passwords; reload; debounced save + flush; corrupt file
  moved aside; partially corrupt file keeps good profiles, re-keys duplicate ids, backs up;
  bare array); view model + SessionHub seam (quick field decisions, transient connects not
  saved, ⌘Return save/reuse, new window alias, saveCredentials/sessionDidConnect, editor commit,
  password change/removal, sidebar drop, import dedupe); L10n lookup/fallback/positional formats.
  The previous agent's test also wrote to the real Keychain under a fake service — removed.
- `LibShots` (`SHOT_APPEARANCE=dark`, `-AppleLanguages "(ko)"`): opens the real window with an
  in-memory credential store and a temp library dir, seeds 30 profiles, takes screenshots, and
  drives 15 keyboard flows with synthetic key events (⌘K, typing, Return transient, ↓, Return on
  match, field cleared, ⌘Return save, ⌘I, Esc, Return in list, ⌘⌫ confirm). 15/15 in all four
  light/dark × en/ko runs, repeated runs stable.
- Screenshots looked at: main, group, search/ad-hoc, search match, favourites, recents, every
  editor tab (+ bottom of Keyboard and Advanced), new-connection editor, group prompt, settings,
  empty library — in light/dark and en/ko. Best ones: `docs/handoff/shots/library-*.png`.

## Links and .rdp files are untrusted

- `open(rdpLink:)`, `open(urls:)` and an `rdp://` link pasted in the quick field ask first
  (`LibraryViewModel.confirmExternal`): address, user, gateway, shared devices, extra options.
  Return cancels. Declined: nothing is saved or connected. A file matching a saved connection
  uses the saved settings and does not ask; plain import (⌘O) does not connect, so it does not ask.
- Values from a file that go into comma-separated FreeRDP options (`/app:`, `/kerberos:`,
  `/gateway:`) must not contain a comma: it would add sub-options such as `pkcs11-module:`.
- Tests: `Tests/NaruLibraryUITests/ExternalOpenTests.swift`.

## Not verified

- Real Keychain (`KeychainCredentialStore`) — deliberately not touched.
- Mouse-only interactions: drag rows onto sidebar groups/favourites (logic unit-tested via
  `handleDrop`, the drag itself not), context menus, double-click, clicking the session dot.
- Open/save panels (import, export, Add Folder) — interactive, not driven.
- Real typing with a hardware keyboard / Korean IME in the quick field (the marked-text guard is
  reasoned, not exercised).
- End-to-end with the session layer (only through a fake `SessionHub.openSession`).

## Known issues / limits

- Korean text in multi-line captions wraps mid-word (SwiftUI `Text` has no Hangul word-wrap
  strategy on macOS 14).
- The delete confirmation's Delete button is destructive, so on current macOS it has no Return
  key equivalent: Return does nothing, Esc cancels, Delete must be clicked. Intentional.
- English editor tab segments have uneven widths (SwiftUI segmented picker sizes to content).
- "M open" in the status bar counts profiles with sessions, including unsaved quick connections.
- Previous note's risks still apply: `.rdp` values with double quotes lose them; legacy Keychain
  re-prompts after rebuilds of an ad-hoc-signed app; `duplicate` may prompt for Keychain access.

## Contract requests (not done — outside this directory)

- `Sources/Naru/main.swift` passes `rdp://` links as `URL`s to `open(rdpURL:)`. Microsoft-style
  links (`rdp://full%20address=s:host:3389&…`) are not valid URLs and AppKit does not deliver
  them to `application(_:open:)` (the harness sent both kinds by Apple event: only the simple
  one arrived). To support them, install a `kAEGetURL` Apple-event handler and pass the raw
  string to `LibraryController.shared.open(rdpLink:)`.
- Optional: ship `Resources/ko.lproj/Localizable.strings` only if translators want to override
  the built-in table; not required.
- From the previous note, still open: `SessionHub.openSession` cannot request a second window
  for the same profile (worked around with aliases); `GatewaySettings` has no field for the
  gateway credential source.
