# Device redirection handoff (drive / audio / mic / camera / printer / smart card)

Status: **drive sharing fixed and loopback-tested; the other redirections verified against local
FreeRDP server code.** Nothing was tried against a real Windows host.

Deliverables:
- Engine patch `patches/0005-drive-redirection-macos.patch` (README entry added). It applies on a
  pristine 3.34.2 together with 0001-0004 and 0006 (checked with `git apply --check` in order). It
  touches no file of 0001-0004 or 0006.
- Staged engine: `build/xcframework-redir/FreeRDP.xcframework`, built with
  `FREERDP_OUT=… FREERDP_BUILD_DIR=build/freerdp-redir` from a scratch copy of the script and
  patches 0001-0005. 0004 is the 06:33 version. `Frameworks/` and `scripts/build-freerdp.sh` were
  not touched.
- Swift: `NaruModel/ConnectionProfile.swift` (RedirectionSettings / SharedFolder),
  `NaruModel/ConnectionArguments.swift` (redirection section), `NaruLibraryUI/ProfileEditor.swift`
  (Devices & Audio tab), `Strings.swift`, `KoreanStrings.swift`, `Resources/Info.plist`, and the new
  `Resources/ko.lproj/InfoPlist.strings`.
- Build check: `swift build --target NaruLibraryUI --scratch-path .build-redir` reports Build
  complete with no warnings.
- Tests: `build/redir-tests/` (see "Test rig").

## Test rig (build/redir-tests)
- `server/drive-server.c`: a loopback RDP server (clip-server skeleton) with a hand-written server
  side of rdpdr (MS-RDPEFS).
  - Session setup: announce, caps v2, client-id confirm, user-logged-on, and device-announce
    replies. Printer and smart-card announces are decoded.
  - Raw IRPs: create, close, read, write, query/set information, volume information, directory
    query, notify, and ioctl. Pipelined `put` / `get` use N outstanding IRPs. `par N` runs commands
    concurrently.
  - Driven by TAB-separated stdin commands; prints `EV …` lines.
  - Build: `server/build.sh` (against build/freerdp-server). Ports ≥ 34600.
- `tests/rd.py`: the rig. It starts the server and `naru-probe` (from a scratch package linked
  against the staged engine; `restage.sh` rebuilds it).
- Test scripts:
  - `tests/drive_tests.py`: the 94-check matrix;
  - `tests/special.py`: volume removed while shared, read-only volume, FAT, long share path, drive
    names, missing path;
  - `tests/hotplug.py`: external drives;
  - `tests/perf.py`: throughput and 10k listing.
- `asan-build.sh`: the same engine built with AddressSanitizer, plus an ASan naru-probe.
- `swift/model-test.swift`: unit checks for the new model code. Build with
  `swiftc Sources/NaruCore/*.swift model-test.swift`.
- `b/`: part B: `avserver.c` (rdpsnd, audin, rdpecam and SCARD ioctls) and scripts.
  `b/FINDINGS.md` has the full evidence.

## A. Drive sharing

### Bugs found and fixed (engine patch 0005)
Baseline: unpatched 3.34.2 + 0001-0004 passed 74 of 91 checks (4 of the 17 failures were test
bugs, fixed later; the matrix then grew to 94 checks). With 0005: **94/94 pass**, also with the ASan engine (no reports). `special.py`
passes 24/24, also under ASan, and so do the hotplug runs.

| Problem (upstream) | Effect for the user | Fix |
|---|---|---|
| Volume reported as "FAT32" | Explorer refuses to copy files > 4 GB to the drive | "NTFS"; real case sensitivity and name length (255) |
| Volume serial = free clusters & 0xffff | Serial changes on every write (Windows may treat the volume as changed) | statfs fsid |
| 1-byte sectors, 32-bit cluster counts | Unusual geometry | 512-byte sectors, 64-bit sizes; purgeable APFS space counted as free (same as Finder) |
| Names listed as stored (NFD from Finder) | Windows shows Korean names as separate jamo; exact lookups miss | Names sent as NFC; exact-name query falls back to a normalisation- and case-insensitive match (CoreFoundation) |
| Case-only or normalisation-only rename refused (COLLISION) | Renaming `a.txt` → `A.txt` fails | Same inode → rename() |
| FileAllocationInformation handled like EndOfFile; create AllocationSize hint writes a byte at size-1 | Files grow, padded with zeros, when Windows pre-allocates (some apps/copy engines) | Allocation only truncates below EOF; the hint is ignored |
| FileBasicInformation attributes 0 cleared read-only; times -1/-2 applied; directories had no time support | Read-only flags lost; folder dates fail | 0 / -1 / -2 = no change; directory times by path; creation time via setattrlist |
| Delete-on-close of a non-empty directory removed it **recursively** | Data loss if a server/app does that | Non-empty directories are kept (.DS_Store / ._* do not count as content) |
| Delete errors reported as success (stale last error), e.g. on a read-only volume | Explorer believes deleted files are gone | errno mapped; disposition fails early when the parent is not writable |
| FILE_OPEN_IF on a read-only file: WinPR opens read-write | Opening fails | Existing file → OPEN_EXISTING |
| `..` rename target rejected but reported as success | Wrong result (no escape happened) | ACCESS_DENIED |
| Symlinks reported with FILE_ATTRIBUTE_REPARSE_POINT | Windows may treat them as unreadable reparse points | Attribute dropped (links are followed) |
| Share path limited to 260 bytes (MAX_PATH) | Korean paths (3 bytes per syllable) are silently not shared | PATH_MAX |
| DR_CREATE_RSP.Information always "superseded/opened" | Win32 `ERROR_ALREADY_EXISTS` after OPEN_ALWAYS / CREATE_ALWAYS is wrong | created / opened / overwritten |
| macOS hotplug (`/drive:hotplug,*`, `/drive:DynamicDrives`): every /Volumes entry was shared, including the "Macintosh HD" link to `/` (**the whole start-up disk**) and network mounts. `*` also shared `/` via GetLogicalDriveStrings. The BOOL result was used as an error code; paths were prefix-matched | Over-sharing; broken removal | Only local, browsable volumes under /Volumes; DynamicDrives = only volumes mounted after connect; ASCII names; exact matching; FSEvents queue drained before release |

Also in 0005 (part B, below): the mac audio backend (initial volume and default-device changes) and
CUPS (discovered printers).

### Test matrix (drive_tests.py, patched engine; all PASS)
- **Listing:**
  - root and sub-directories;
  - classes 1/2/3/12 and `*.*`;
  - attributes (directory, hidden dot-files);
  - 4 GB+ sizes in listings.
- **Create / open:**
  - create, collision, missing file, missing parent;
  - overwrite_if, open_if, supersede;
  - a gap write;
  - directory vs. file mismatches.
- **Directories:** mkdir, mkdir collision, open_if mkdir, rmdir of a non-empty directory (refused),
  rmdir, delete-on-close of a non-empty directory (kept).
- **Delete and rename:**
  - delete, delete-on-close;
  - rename, rename with and without replace;
  - case-only rename;
  - directory move into a subdirectory;
  - `..` rename rejected;
  - read-only delete denied.
- **Sizes and times:** EOF shrink/grow, allocation, create allocation hint, mtime set, read-only
  set/clear, attributes 0.
- **Volume:** fs = NTFS, free space vs. statvfs, stable serial.
- **Korean (all pass):**
  - a file created with an NFC name is stored and listed as NFC and opens;
  - a **Mac-created NFD file is listed as NFC**, opens by its NFC name, and is **found by an
    exact-name query**;
  - an NFD directory can be reached through an NFC path, and files can be created inside it;
  - a normalisation-only rename works;
  - emoji (surrogate pairs) round-trip;
  - an 85-syllable name works, and a 300-syllable name fails cleanly;
  - non-ASCII case-insensitive open and query work.

  The same behaviour was checked on FAT (MS-DOS) and case-sensitive APFS images: macOS lookups are
  normalisation-insensitive on APFS, HFS+, exFAT and FAT, so only listing and matching needed
  fixing.
- **Odd names:** Mac names Windows cannot use (`q?.txt`, `a:b.txt`, `CON`, `trail `, `star*`, …) are
  listed as they are; Windows cannot open them. `trail.` is not listed (WinPR canonicalises it
  away). Dot-files are hidden. `..` is rejected. A FIFO does not block.
- **Symlinks:** followed (decision below), no reparse attribute, dangling links skipped, directory
  links listable.
- **Permissions:**
  - read-only folder: create denied, read OK;
  - mode-000 file: denied but still listed;
  - mode-000 directory: listing denied;
  - read-only file: write-open denied, open_if read works.
- **Large files:** write/read at 5 GB + 123, size, listing size, and EOF set at 4 GB + 1 (sparse).
- **Many open files:** the 512-file limit answers STATUS_TOO_MANY_OPENED_FILES.
- **Concurrency:** 8 parallel 4 MB reads and 8 parallel writes (4 IRPs in flight each) are
  byte-exact; 4 parallel listings.
- **Deep paths:** a 917-character path inside the share (the macOS limit is 1024 bytes).
- **special.py:**
  - **volume ejected while shared:** reads on open handles → STATUS_UNSUCCESSFUL; listing, create
    and volume queries → NO_SUCH_FILE; closing works; after re-attach the same drive works again;
    the client stays connected;
  - **read-only volume:** create, write and delete are denied, read works;
  - **case-sensitive volume:** flag reported;
  - **FAT:** Korean create and list work; NFD is listed as NFC; macOS adds `._*` AppleDouble files,
    which Windows sees as hidden;
  - **share path of 360 bytes (Korean):** shared;
  - **missing share path:** FreeRDP skips it with only a log line (the Swift side now reports it).
- **hotplug.py (patched):**
  - "later" mode: a disk image mounted after connect is announced, and removed when ejected; the USB
    stick present at connect is not shared; "Macintosh HD" is never shared;
  - "all" mode: USB stick at connect, then image announce and remove;
  - nobrowse mounts are ignored.

  Unpatched behaviour, from the logs: Macintosh_HD (the root filesystem) was announced in both
  modes.

### Throughput and listing (perf.py, loopback, M1 Max, 1 GiB random file)
| | 1 IRP in flight | 4 in flight | 16 in flight |
|---|---|---|---|
| upload (server writes) | 69.8 MB/s | 103.2 MB/s | 106.5 MB/s |
| download (server reads) | 78.2 MB/s | 124.7 MB/s | 120.9 MB/s |

- sha256 was identical for source, share and download.
- Listing 10,000 files (Korean names) takes 2.5-2.6 s for classes 3/1/12, about 0.25 ms per entry.
  That is the IRP round trip: RDPDR returns one entry per IRP, and a trivial IRP takes 0.29 ms.
- `sample` of the client during listing shows it idle in poll: no hotspot in our layer, nothing
  pathological. Over a WAN a listing costs one RTT per entry; Windows' own client behaves the same.

### Product decisions
- **Drive names (ASCII only):** letters, digits, `-` and `_`. Other runs become `_`; at most 32
  characters; unique (`_2`, `_3`); fallback to the folder name, then "Mac".
  - MS-RDPEFS says DeviceData is a "null-terminated Unicode string"; FreeRDP sends UTF-8. ASCII is
    the same either way. A Korean name would be shown garbled or as `______` (PreferredDosName).
  - The editor shows "Shown in Windows as “X”" when the stored name differs.
  - Verify on real Windows whether non-ASCII names could ever be allowed.
- **Symlinks are followed,** including ones pointing outside the shared folder. The server cannot
  create links through RDPDR, so only links the user made are reachable, which matches Finder and
  SMB intent. `..` is rejected.
- **Read-only flag per folder: not offered.** The drive channel has no read-only mode. Enforcing it
  needs another engine change; doable later.
- **External drives:** a new toggle, "Share external drives, also ones connected later"
  (`RedirectionSettings.externalDrives`, emits `/drive:hotplug,*`). It shares local, browsable
  volumes under /Volumes now and when they are connected, never the start-up disk or network
  shares. **It requires patch 0005 in the live engine:** with upstream, `*` shares `/`. Keep the
  toggle hidden or off until the swap if the patches are not merged together.
- **Quick choices:** the "Add Folder…" button is now a menu: the primary click opens the panel;
  the menu has Home, Desktop, Documents and Downloads.
- **Missing or invalid paths:** the editor shows a warning per folder (not found / not a folder /
  path contains `"`). `ConnectionArguments` leaves such folders out. FreeRDP would skip them anyway
  and, with a missing path, may swap name and path: a drive name that exists relative to the cwd
  would be shared.
  - Public API for the session layer:
    `ConnectionArguments.unavailableSharedFolders(in:) -> [(SharedFolder, SharedFolderProblem)]`.
  - See Requests.
- **Paths with commas:** quoted (`/drive:name,"/a,b"`). Without quotes FreeRDP cut the path at the
  comma and skipped the folder; verified both ways.
- **macOS privacy (TCC):** Info.plist now has Desktop, Documents, Downloads, RemovableVolumes and
  NetworkVolumes usage strings (English). Korean versions of all usage strings, including the
  existing microphone, camera and local-network ones, are in `ko.lproj/InfoPlist.strings`
  (make-app.sh copies every .lproj).
  - The editor reads a folder once, in the background, right after it is added, so a privacy
    prompt appears next to the choice rather than mid-session.
  - Folders picked in NSOpenPanel are normally granted through user intent anyway.
  - A denied folder reaches the server as ACCESS_DENIED on listing or open. This is the same code
    path as the mode-000 tests; the session stays up.
  - Not tested with a real TCC denial, because the dialogs cannot be clicked here.
- **Change notifications:** not supported by FreeRDP's drive channel (it answers
  NOT_SUPPORTED, verified). Explorer does not auto-refresh when Mac-side changes happen; F5 is
  needed. Changes made from Windows itself show up. Not implemented: it needs pending-IRP support
  in the drive thread plus FSEvents or kqueue; a candidate for later.
- **Dynamic add/remove of folders during a session:** the channel supports it cleanly. Announce
  and remove PDUs mid-session were verified through the hotplug path. It needs a facade call;
  see Requests.
- Leftover: the extension `ConnectionArguments.sanitizedName` at the bottom of ProfileEditor.swift
  is now unused. I did not remove it (outside the Devices tab).

## B. Other redirections (details and evidence: build/redir-tests/b/FINDINGS.md)

| Option (emits) | Result | Notes |
|---|---|---|
| Sound "Play on this Mac" (`/sound:sys:mac /audio-mode:redirect`) | **Works.** Negotiated PCM. Wave confirms show real render latency (100 → 152-165 ms). 3 reconnects OK | **Only PCM** in our build (no FFmpeg, FAAD2, FDK-AAC or Opus): about 1.4 Mbit/s. Fixed in 0005: initial volume was announced as 0 (now full scale), and the output did not follow default-device changes and went silent after an engine error (now reopens on the next wave). Verified after the fix: volume 0xffffffff, same confirms. The device switch itself is not exercised (no device changes allowed) |
| Sound "remote" (`/audio-mode:server`) / "off" | Flags as expected | Check on Windows that "remote" (NOAUDIOPLAYBACK + REMOTECONSOLEAUDIO) really plays on the server |
| Microphone (`/microphone:sys:mac`) | **Works** where TCC is granted (4 PCM formats, 1.36 MB in 8 s, samples discarded) | Denied: an empty format list, fails soft (from code). First-time prompt arrives after negotiation, so the first session has no mic. See Requests |
| Camera (`/dvc:rdpecam`) | Channel v2 negotiated. The probe CLI has no usage string, so enumeration is refused: no crash, session stays up | Needs the user to grant the camera in Naru.app, and a Windows host with camera redirection |
| Printers (`/printer`) | **Enumerated** in about 0.1 s; driver "Microsoft Print to PDF" (Windows sends PDF, CUPS prints it) | Fixed in 0005: Bonjour-discovered printers of other Macs are no longer redirected (7 → 6 here). Default = CUPS default, else the first printer (this Mac has "Last Printer Used", so the default is arbitrary). **Print job not verified** (only real printers here) |
| Smart cards (`/smartcard`) | Loads without a reader and adds no connect delay (0.02-0.07 s). EstablishContext, ListReaders (empty) and ReleaseContext answer in under 20 ms | Needs a reader and card on real Windows; reader hot-plug untested |

Note: FreeRDP adds a "fake" rdpsnd whenever rdpdr is loaded, even in "remote" or "off" mode. This is
harmless.

## Requests (C facade / session layer; I did not edit Sources/NaruEngine or Sources/NaruSession)
1. **Swap the live engine with 0005 before shipping the external-drives toggle.** Until then hide the
   toggle: with upstream FreeRDP, `/drive:hotplug,*` shares `/`.
2. **Missing shared folders at connect (session layer):** before connecting, call
   `ConnectionArguments.unavailableSharedFolders(in: profile.redirection)`. If it is non-empty, show
   a non-blocking notice ("Not shared: <name> — folder not found") and connect anyway.
3. **TCC timing (session layer):**
   - Before connecting, when the profile shares folders, read each folder once off the main thread
     (`FileManager.contentsOfDirectory`) so prompts appear before the window goes full screen.
   - If microphone or camera is on, `await AVCaptureDevice.requestAccess(for: .audio/.video)`
     before connecting. If access is denied, show "…turn it on in System Settings › Privacy &
     Security" and connect without it.
4. **Optional, dynamic folders during a session (C facade):**
   - In `naru_on_channel_connected`, when `strcmp(e->name, "rdpdr") == 0`, keep
     `RdpdrClientContext* rdpdr = (RdpdrClientContext*)e->pInterface` under a lock; clear it on
     disconnect.
   - Add `int naru_session_share_folder(naru_session*, const char* name, const char* path,
     uint32_t* out_id)`:
     `RDPDR_DEVICE* d = freerdp_device_new(RDPDR_DTYP_FILESYSTEM, 2, (const char*[]){name, path});
     rc = rdpdr->RdpdrRegisterDevice(rdpdr, d, out_id); freerdp_device_free(d);`
   - Add `int naru_session_unshare_folder(naru_session*, uint32_t id)`:
     `rdpdr->RdpdrUnregisterDevice(rdpdr, 1, &id)`.
   - Any thread is fine; the hotplug code calls these from a dispatch queue.
5. **Optional, engine/build:** a compressed audio codec (Opus or AAC) for WAN use. Today only PCM
   is negotiated, in both directions.

## Needs a real Windows host / the user
- Drive name display (and whether non-ASCII could work).
- Explorer copy of a file > 4 GB (should now be allowed with "NTFS").
- Korean names in Explorer.
- Explorer behaviour with symlinked folders.
- No auto-refresh (no change notify).
- Initial "Remote Audio" volume and AirPods / output switching mid-session.
- `/audio-mode:server` playback on the server.
- Microphone in Teams or Voice Recorder; camera in Windows Settings › Camera.
- An actual print job (page size, Korean text, cancel, two jobs at once: the CUPS backend refuses a
  second concurrent job per printer).
- Smart-card logon and reader hot-plug.
- TCC prompts and denial in the signed Naru.app (Desktop, Documents, Downloads, removable, network,
  microphone, camera). They cannot be clicked here.

## Not done
- Change-notify support.
- A per-folder read-only mode.
- Non-ASCII drive names.
- Default printer = macOS "last used".
- ASan was used for the drive and rdpdr paths only (drive_tests, special and hotplug under the ASan
  engine: no reports). The audio and printer changes were run on the release engine only.
