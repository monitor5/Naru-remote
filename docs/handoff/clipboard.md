# Clipboard bridge handoff (cliprdr <-> NSPasteboard)

## 2026-12-17 hardening — STATUS: done (loopback); real Windows not driven by this agent

What changed (all in `naru_clipboard.c` / `naru_pasteboard.{h,m}`; design comment at the top of
`naru_clipboard.c` is the reference):

1. **Paste never freezes the app.** AppKit calls a lazy provider on the main thread (measured:
   default run loop mode) whenever another app pastes. `fetch()` no longer blocks there: it
   pumps the main run loop in a private mode added to the common modes
   (`naru_pb_main_pump`, 5 ms slices, window-server events dequeued and dispatched), so the
   session's CADisplayLink (common modes) keeps drawing and input keeps flowing.
   Budgets: main thread text/HTML/RTF **1 s**, images **15 s**; worker threads 5 s / 30 s.
   Our own main-queue pasteboard writes are deferred while a promise waits (`run_idle`).
   A re-entrant paste inside the pump answers from the cache only.
2. **Second chance.** A waiter that gives up leaves the request in flight; the answer lands in
   the per-generation cache, and the provider puts a fresh promise on the pasteboard
   (AppKit never asks the same item twice), so the next paste is instant.
3. **Eager text prefetch** (`naru_clip_prefetch`, policy `kPrefetchGraceMs` in
   naru_pasteboard.m): CF_UNICODETEXT when a server list arrives while Naru is active or was
   within 5 s, and again when Naru resigns active; HTML/RTF only if the text was ≤ 256 KB and
   came within 500 ms; never images/files. `NARU_CLIP_PREFETCH=always|never` overrides (tests).
4. **Dead / stalled server.** `naru_clipboard_link_down()` (proposed hook, see below) makes
   every paste answer from the cache at once during auto-reconnect; detach and a new server
   list wake waiters; a request unanswered 3 s = stalled (main-thread text pastes cache-only);
   unanswered 10 s and another format wanted = abandoned (late answer skipped).
5. **Multi-session.** Last server format list owns the Mac pasteboard; only the key window
   announces Mac copies (Swift). Process-wide `g_pb_mutex` around every NSPasteboard call of
   ours (two sessions' workers crashed in `-[NSPasteboard _updateTypeCacheIfNeeded]` before;
   the main thread only try-locks). Files: `g_files_mutex` serialises FreeRDP file-helper
   offer/uninit/free; when a non-owner tears down its file context (which wipes the helper's
   process-wide offer, placeholders and download dir) the owner re-offers its files.
   Proposed FreeRDP patch makes that unnecessary (per-context helper state).
6. **Privacy.** The forced announce after Monitor Ready (connect / reconnect) hides
   `org.nspasteboard.ConcealedType` (password managers); a concealed copy made while the
   session window is key is still announced (deliberate). Server requests are answered only
   for formats we announced, from the changeCount we announced (else FAIL). Decision on
   "announce at connect": kept (the session window is key at connect; mstsc does the same),
   because Windows pulls CF_UNICODETEXT right after our list (orchestrator's real-host log).

Measured UI stall (`app/stall.sh`, another process pastes, loopback; draw = max gap between
display-link frames, events = max input latency; "before" = `app/appclient-orig`):

| case | before: reader / UI frozen | after: reader / draw gap / event gap |
|---|---|---|
| text, server 3 s late | text after 3010 ms / **3013 ms** | empty at 1005 ms / 30 ms / 22 ms; 2nd paste 3 ms (cache) |
| text, server silent | empty at 5003 ms / **5018 ms** | empty at 1004 ms / 23 ms / 17 ms |
| image, server 4 s late | image at 4005 ms / **4015 ms** | image at 4005 ms / 23 ms / 17 ms |
| image, server silent | empty at 5004 ms / **5015 ms** | empty at 15004 ms / 33 ms / 27 ms |
| rich text 300 ms late (NSTextView-like) | 310 ms / 312 ms | 314 ms / 27 ms / 17 ms; prefetch on: **7 ms** |
| paste during auto-reconnect | (not measurable before) | without hook: ≤1 s text / ≤15 s image (UI live); with hook: 2 ms |

Default-mode timers (e.g. the Swift 0.4 s clipboard poll) do not run while a promise waits.
Beachball: could not be measured directly (CGSEventIsAppUnresponsive never reported even for
a 6 s blocked main thread with synthetic events); events are dequeued every ≤5 ms instead.

Tests (`build/clip-tests`, ports 34040–34050, rebuild: `bash harness/build.sh` (+`SAN=address|
thread`, `XC=build/xcframework-clip/FreeRDP.xcframework SUFFIX=-staged`), `bash app/build-orig.sh`):
- app/stall.sh (UI stall table), app/reconnect.sh 9/9 (R1 Mac copy→reconnect→remote paste,
  R2 remote copy→reconnect→Mac paste, 50 reconnects each with a pending image promise: slowest
  returned 339 ms after issue), app/two.sh 10/10 (key-window rule, last list owns, B→A copy,
  20 alternations without cross-wiring), app/files2.sh 7/7 (GENERAL pasteboard; pre-hardening
  4/7: the cross-session file wipe reproduced), app/realapps.sh 6/6 (GENERAL: pbpaste, pbcopy,
  textutil on the RTF promise, NSTextView-style reader, concealed at connect, unannounced
  request → FAIL).
- legacy: convert 184/184, loop 19/19, mask 8/8, stress 6/6 (plain + ASan), cycles 40 (ASan)
  / 30 (+leaks), files 3/3.
- ASan: 0 reports (appclient: stall/two/reconnect; harness: loop/mask/stress/cycles).
  TSan: 0 in clipboard code; 1 benign WLog cached-tag race in naru_monitors.c (other agent),
  1 in harness.m's own test loop. leaks: 413–416 objects, all AppIntents/NSXPCConnection
  (system), same count after 50 reconnects; threads/fds/RSS stable (24/111/68 MB).
- appclient = replica of SessionWindowController's clipboard code (lastChangeCount at
  creation, notify on becomeKey, 0.4 s default-mode poll with 0.1 tolerance only while key),
  linked with `app/gen/naru_session_hook.c` = naru_session.c + the link-down hook + reconnect
  storm guard off (test only). The harness compiles all NaruRDP sources itself (mixing
  .build objects with a concurrently edited naru_internal.h produced a bogus hang).
- General pasteboard was used by files.sh, app/files2.sh, app/realapps.sh: saved to a temp
  dir, restored, types compared (all 6 types incl. the 2 Chromium-internal ones came back),
  temp copy deleted.

Proposed FreeRDP patch: `build/clip-tests/proposed-0008-cliprdr-file-multi-instance.patch`
(applies after 0001–0009; NOTE patches/0008 is already taken by audiotoolbox-aac). Helper
state (offers, download queue, download dir `freerdp-clipboard-<pid>/s<n>/`) kept per
CliprdrFileContext; a context that never offered touches nothing; defines
`FREERDP_CLIPRDR_FILE_APPLE_PER_CONTEXT` in client_cliprdr_file.h, which compiles our re-offer
out. Staged engine: `build/xcframework-clip/FreeRDP.xcframework` (all patches + this one,
`build/clip-tests/p0008/build-staged.sh`); appclient-staged: files2 7/7 (A's placeholder
survives B's teardown unchanged, no re-offer), two 10/10, reconnect 9/9.

Shared-file edits requested (orchestrator applies):
- `naru_internal.h`, next to the other clipboard entry points:
  `void naru_clipboard_link_down(naru_clipboard* clipboard);`
  (comment: protocol thread, clip_lock held, right before an auto-reconnect).
- `naru_session.c`, in the run loop right after `naru_set_state(s, NARU_STATE_RECONNECTING, NULL);`:
  ```c
  pthread_mutex_lock(&s->clip_lock);
  if (s->clipboard)
      naru_clipboard_link_down(s->clipboard);
  pthread_mutex_unlock(&s->clip_lock);
  ```
  (then remove the prototype at the bottom of naru_pasteboard.h).
- None in Swift. Optional later: the pasteboard owner could follow the key window instead of
  "last server list wins" (would need a `naru_clipboard_set_key(session, bool)` call from
  windowDidBecomeKey/ResignKey).

Real Windows host (`Tools/winhost`): not used by this agent. Connecting needs the user's real
Windows password, and agents must not enter real passwords to log in; the user (or the
orchestrator, with the user's own go-ahead) can run it. Plan: Mac→Windows text (Korean+emoji)
via Notepad in C:\NaruTest, image via Paint, small file via Explorer; Windows→Mac via
`Set-Clipboard` one-liner + pbpaste/appclient; measure FormatDataResponse latency (WLog
`prefetched text: N bytes in M ms` at DEBUG for com.naru.clipboard); save/restore both clipboards.

## Files (all in `Sources/NaruEngine/`)

| File | Role |
|---|---|
| `naru_clipboard.c` | FreeRDP half: caps, MonitorReady, ServerFormatList, FormatDataRequest/Response, fetch + cache, CliprdrFileContext integration, the three entry points. |
| `naru_pasteboard.h` | Plain-C seam between the halves (no Apple / WinPR types). |
| `naru_pasteboard.m` | AppKit half (ARC): snapshot, reads, lazy `NSPasteboardItemDataProvider` offers, main-queue writes. |
| `naru_clip_convert.h/.c` | Pure-C converters: CF_UNICODETEXT, CF_TEXT (cp1252), CF_HTML, DIB decode/encode. |
| `naru_clip_image.h/.m` | ImageIO helpers: any image -> 24-bit DIB (over white) / PNG / TIFF, DIB -> PNG / TIFF. |

Entry points unchanged (`naru_internal.h`): `naru_clipboard_attach/_detach/_notify_local_change`.
No other file was touched.

## Build

```
cd "<project root>" && swift build --target NaruRDP --scratch-path .build-clip2 2>&1 \
  | grep -v "was built for newer" | grep -E "error|warning: .*naru_|Build complete"
```

## Design as implemented

Threads: P protocol (attach/detach), C cliprdr channel thread (all `Server*` callbacks), M main,
W = three private serial dispatch queues: `read_q` (server data requests), `notify_q` (format
list announcements), `offer_q` (remote file-list prefetch).

- `struct naru_clipboard` is refcounted. The session owns 1 ref from attach to detach; every
  queued job, main-queue block and pasteboard provider holds one more. The final free can run
  on any thread and never waits.
- `lock`: short sections only (state, cache, every `Client*` send). `file_lock`: every call into
  `CliprdrFileContext`, serialised against `uninit/free` in detach. Order: file_lock before
  lock. `detached` is set under `lock` first thing in detach and broadcast, so blocked pastes
  wake at once (measured: a paste waiting on a muted server returned ~13 ms after the server
  dropped the session).
- C never blocks: callbacks update state and queue work, and always return `CHANNEL_RC_OK`.
- `notify_local_change` (M, session `clip_lock` held) only queues an announce on `notify_q`.
- detach (P) never waits for M, except for the bounded `file_lock` section where M calls the
  file helper's offer (nothing inside it waits). It queues an async main-queue cleanup that
  clears the pasteboard if it still holds our offer and drops the provider (which breaks the
  provider -> core -> pb cycle).

Local -> remote:
- MonitorReady: send caps (`CB_USE_LONG_FORMAT_NAMES | cliprdr_file_context_current_flags`),
  then a forced announce (possibly an empty list) on `notify_q`.
- Announce: snapshot of types + changeCount only, never data. Skipped if the pasteboard holds our
  own offer, is transient (`org.nspasteboard.TransientType`), or that changeCount was already
  announced. If files are present and `LOCAL_TO_REMOTE_FILES` is set, announce only
  FileGroupDescriptorW. Otherwise announce CF_UNICODETEXT, "HTML Format", "Rich Text Format",
  and CF_DIB + "PNG" according to the types, all only if `LOCAL_TO_REMOTE` is set. A
  FormatListResponse FAIL clears the announced count so the next notify retries.
- ServerFormatDataRequest: mask check on C (FAIL at once if not allowed), then `read_q` reads and
  converts:
  - text -> CF_UNICODETEXT (CRLF, NUL);
  - public.html -> CF_HTML (UTF-16 with a BOM is converted to UTF-8 first);
  - public.rtf -> RTF + NUL;
  - image (PNG > TIFF > any public.image) -> 24-bit DIB composited over white, or PNG (copied
    as is if already PNG);
  - files -> uri-list -> `cliprdr_file_context_update_client_data`, then the WinPR synthesizer,
    then `cliprdr_serialize_file_list_ex`. FreeRDP answers FileContents itself.

  It answers FAIL if the pasteboard holds our own offer.
- The uri-list uses `realpath()` bytes, not NSURL paths. NSURL decomposes names (NFD), while WinPR
  finds files by byte-comparing readdir() names, so Korean names failed before this fix.

Remote -> local:
- ServerFormatList: generation++, cache cleared, file context notified and cleared,
  FormatListResponse OK, then an offer is made:
  - text if CF_UNICODETEXT/CF_TEXT, plus HTML, RTF, and image if "PNG"/"image/png"/CF_DIB/
    CF_DIBV5, all only if `REMOTE_TO_LOCAL` is set;
  - files if FileGroupDescriptorW is offered, `REMOTE_TO_LOCAL_FILES` is set and the general
    pasteboard is in use.

  An empty server list leaves the local pasteboard alone.
- Non-file offer (M): one `NSPasteboardItem` with a lazy provider for string / html / rtf /
  png + tiff, written after `prepareForNewContentsWithOptions:NSPasteboardContentsCurrentHostOnly`
  (no Universal Clipboard prefetch). The offer is dropped if the generation moved, or if the
  local pasteboard was announced after the server list arrived. The changeCount after the write
  marks the pasteboard as "owned", so it is never announced back to the server.
- The provider (any thread, normally M) calls `naru_clip_provide`, which calls `fetch`:
  - one request in flight at a time, cache per generation (failures cached too);
  - budgets / pumping / stall / abandon rules: see the 2026-12-17 section above (the old
    "5 s blocking wait, then fail fast 2 s" is gone);
  - 256 MB cap.

  Conversions: CF_UNICODETEXT/CF_TEXT -> UTF-8; the CF_HTML fragment gets a
  `<meta charset='utf-8'>` prefix; trailing NULs are stripped from RTF; "PNG" is passed through
  or DIB -> PNG/TIFF.
- Files: `offer_q` prefetches FileGroupDescriptorW (30 s). Then M calls
  `cliprdr_file_context_set_local_clipboard_data(file, fkt, copy, {"text/uri-list"}, 1)` under
  `file_lock`; fkt returns a private copy that is only used synchronously. FreeRDP's helper
  writes placeholder file URLs to the general pasteboard and downloads on coordinated read. If
  the prefetch fails, the other kinds are offered instead.

Format ids we announce: HTML 0xC0F0, RTF 0xC0F1, PNG 0xC0F2, FileGroupDescriptorW 0xC0F3.

Test hook: the environment variable `NARU_CLIP_PASTEBOARD=<name>` makes the bridge use a named
pasteboard instead of the general one. Remote file offers are skipped in that mode, because
FreeRDP's helper always writes the general pasteboard.

## Verified (how)

Test sources live in `build/clip-tests/`; the scratch copy with binaries is at
`/private/tmp/claude-501/s/040464070820/scratchpad/clip/`. To rerun from `build/clip-tests`:
- `ln -s ../.. root`
- build `server/` (`NARU_ROOT=... server/build.sh`) and `harness/build.sh` (`ASAN=1` builds an
  ASan harness from the sources)
- `python3 gen.py t`
- run the scripts.

The scripts use ports 34000-34004. The server is `clip-server` (FreeRDP's cliprdr server library,
written by the previous agent). The harness links the NaruRDP objects, runs the AppKit main
loop, and polls changeCount every 0.2 s like the Swift layer. `pbtool` reads and writes the
pasteboard from a separate process, so promises are fulfilled through pasteboardd as in a real
paste.

1. **Converter unit tests** (`convert/build.sh`, ASan + UBSan): 184/184 pass. Coverage:
   - text: Korean, emoji/ZWJ surrogates, missing NUL, odd byte counts, a pair cut by an odd
     length, invalid UTF-8, CRLF/LF/CR, cp1252;
   - CF_HTML: generation, offsets, parsing incl. Chrome/Word samples and bogus offsets;
   - DIB: 1/4/8/16 (555, 565 BITFIELDS)/24/32 bit, BI_BITFIELDS / ALPHABITFIELDS, V4/V5 headers,
     Windows' duplicated V5 masks, top-down, alpha rules, malformed headers;
   - fuzz: 12000 mutated DIBs and 20000 random text/HTML buffers.
2. **`loop.sh`** (named pasteboard), 19/19 pass, also under ASan:
   - local -> remote: initial announce after MonitorReady; Korean/emoji text -> exact
     CF_UNICODETEXT; PNG -> CF_DIB (pixels checked, alpha over white) and PNG passthrough;
     HTML -> CF_HTML (offsets checked); UTF-16 HTML; RTF; transient content not announced;
     3 MB file + a directory with a Korean name fetched byte-exact by the server via
     FileContents;
   - remote -> local: exact text; HTML with charset; PNG passthrough; TIFF; DIB-only -> PNG; RTF;
   - our own offer is not echoed back; a local copy after a remote offer is announced; a muted
     server makes the paste return nothing after 5.0 s, with no hang.
3. **`mask.sh`**, 8/8 pass, also under ASan:
   - `direction-to:local`: empty client list, remote text still pastes;
   - `direction-to:remote`: local text is served, a server list does not touch the local
     pasteboard;
   - `files-to:off`: caps 0x02 (no file stream), files not announced;
   - default: caps 0x2E, files announced.
4. **`stress.sh`**, 6/6 pass, also under ASan:
   - local 3840x2160 PNG -> 24 MB DIB, byte-exact in ~0.5 s;
   - remote 24 MB DIB -> PNG (~0.5 s) and TIFF (served from the cache);
   - a server drop while a paste is blocked wakes it at once, and the session frees cleanly.
5. **`cycles.sh`**: 30-40 connect / free cycles at random points (0-400 ms after connect) while
   the server re-announces and requests data and another process pastes and copies. ASan: no
   reports, no hang. `leaks`: 416 objects, all from one AppIntents/NSXPCConnection cycle in
   the system frameworks (same count at 10 and 30 cycles), none from NaruRDP/FreeRDP. Threads,
   fds and RSS were stable.
6. **`files.sh`** (general pasteboard; it saves the user's pasteboard and restores it if it
   changed): remote 5 MB file + a Korean-named file appear as placeholders, are downloaded by
   a coordinated read, and are byte-exact; the pasteboard is cleared on disconnect.
   - The restore keeps only types whose data could be read (2 Chromium-internal types were
     lost once).
   - After the last run, the script's name check was changed to compare NFC-normalized names;
     that edited check has not been rerun.

## Not verified
- **A real Windows server** — nothing here ran against Windows: CF_LOCALE, delayed rendering
  by Office apps, Explorer's CF_HDROP / FileGroupDescriptorW / "Shell IDList Array", Office's
  many formats, real FormatDataResponse latencies (the prefetch thresholds are guesses until
  measured there). Only FreeRDP's server library was used.
- GUI apps pasting (TextEdit/Pages/Preview/Finder) — replaced by pbpaste/pbcopy/textutil,
  an NSTextView-style `readObjectsForClasses` reader and NSFileCoordinator reads.
- The beachball itself (see above), and the real Swift app (appclient replicates its logic).
- Prefetch-on-resign-active (the test client is never the active app; covered only by code
  reading and the `NARU_CLIP_PREFETCH=always` runs).

## Known limitations
- During a waiting promise (≤1 s text, ≤15 s image) default-mode timers don't fire and the
  main queue / events run re-entrantly inside the provider (like during menu tracking).
- With the current engine (no proposed patch): a session's teardown waits for another
  session's running file download (FreeRDP's shared download queue), and a Finder copy in
  progress from the owner's placeholders can fail when another session tears down (the files
  are re-offered, the copy has to be repeated).
- Remote -> local files rely on file coordination; a reader without NSFileCoordinator sees an
  empty placeholder.
- `pbpaste -Prefer rtf` returned plain text for our RTF promise (Cocoa readers get the RTF).
- Local file names are sent as stored on disk (NFD names reach Windows decomposed).
- CF_TEXT / CF_OEMTEXT server requests are answered FAIL (we announce CF_UNICODETEXT only).
- Multiple local pasteboard items: only the first image / string is used; files use all URLs.
- On disconnect our offer is cleared from the pasteboard; after an auto-reconnect it comes
  back when the server re-sends its format list.

## Hooks needed
See "Shared-file edits requested" above (naru_clipboard_link_down). Without it everything
works, a paste during an auto-reconnect just uses its budget (UI stays live).
