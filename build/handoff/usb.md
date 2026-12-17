# USB device redirection (MS-RDPEUSB / FreeRDP urbdrc) — handoff

STATUS: DONE (engine patch + staged engine, libusb build, model/arguments/UI, real-device tests on
the authorised test drive). Not verifiable here: an actual redirected device on a Windows host (no
server-side urbdrc exists locally, and no device on this Mac is capturable without root — see below).
Scratch (logs, probe tool, package copies): `/private/tmp/claude-501/s/040464070820/scratchpad/usb`.

## Verdict

On macOS an ordinary app (ad-hoc signed, not sandboxed, not root) can redirect only USB devices that
**no macOS driver owns**. Everything macOS drives stays with the Mac.

### Measured on this Mac (macOS 27, M1 Max, as user 501, ad-hoc signed; test drive authorised by the user)
Device: SanDisk 3.2Gen1 0781:5595, serial 03027015122420155517 (serial verified in code before every
call), volume unmounted with `diskutil unmountDisk` first. Logs: `real-libusb.log`, `real-iokit.log`.

| Step | Result |
|---|---|
| libusb 1.0.30 `libusb_init` / enumerate / `libusb_open` | OK (open works; driver-owned → libusb continues with the device not "open-seized") |
| control transfer on EP0 (string descriptor: serial) | OK |
| `libusb_kernel_driver_active(0)` after unmount | 1 (IOUSBMassStorageDriver stays bound; unmount does not unbind) |
| `libusb_claim_interface(0)` | **LIBUSB_ERROR_ACCESS** (kIOReturnExclusiveAccess) |
| `libusb_detach_kernel_driver(0)` | **LIBUSB_ERROR_ACCESS** — libusb log: "USB device capture requires either an entitlement (com.apple.vm.device-access) or root privilege" (returns before any IOKit call) |
| IOUSBLib `USBDeviceReEnumerate(kUSBReEnumerateCaptureDeviceMask)` directly | returns kIOReturnSuccess **but captures nothing**: 4 s later the mass-storage driver is still bound and claim still fails with ACCESS (matches Apple DTS: without `IOServiceAuthorize` the capture is silently not granted) |
| `IOServiceAuthorize(service, 0)` (no UI) | 0xe00002c6 — fails (the interactive variant would show an admin prompt; not tried, it would pop up on the user's screen) |
| Same binary ad-hoc signed with `com.apple.vm.device-access` | **killed by AMFI at launch** (exit 137, SIGKILL) |
| Same binary ad-hoc signed with `com.apple.developer.accessory-access.usb` (macOS 27 AccessoryAccess) | **killed by AMFI at launch** (exit 137) |
| root | not available here (no sudo) — per libusb source and Apple DTS, root makes detach work |
| After all of the above | drive re-mounted (`diskutil mountDisk`), data untouched |
| Staged engine, `/usb:id:0781:5595`, 5 connect/disconnect cycles | device refused before announce with "USB device 0781:5595 (bus 0, address 5) is in use by a macOS driver … requires root or the com.apple.vm.device-access entitlement"; volume stayed mounted the whole time; every session fine |

Consequence: bulk transfers (SCSI INQUIRY / READ CAPACITY) through the urbdrc path could not be run on
the test drive: its interface cannot be claimed without root. There is no driverless USB device on this
Mac (other devices: card reader 05e3:0764 [storage], Realtek LAN 0bda:8156 [dock Ethernet], 2 hubs — not touched beyond enumeration).

### Device classes (ordinary user of the app)
| Device class | Ad-hoc build (as shipped) | Developer-ID build with `com.apple.vm.device-access` (Apple must grant it) / run as root | Evidence |
|---|---|---|---|
| Vendor-specific, no macOS driver: license dongles (many), programmers / debug probes (J-Link, ST-Link, CMSIS-DAP bulk), SDRs, DFU/firmware-update modes, lab instruments, some scanners | **works** (open + claim need no privilege) | works | libusb FAQ; libusb darwin source (claim = `USBInterfaceOpen`, fails only if a driver holds it). Not measured: no such device here |
| Keyboards, mice, game pads, other HID | no (macOS HID driver) — use the session's own keyboard/mouse | possible (whole device captured, lost to the Mac while redirected) | libusb FAQ ("don't use libusb for HID on macOS") |
| Mass storage (sticks, disks, card readers) | **no — measured** (ACCESS on claim and detach) | yes with root/entitlement (measured: root-less capture is silently ignored) | measurements above |
| Audio, MIDI | no (AppleUSBAudio) — use audio/microphone redirection | possible | driver present in /System/Library/Extensions |
| Webcams (UVC) | no (UVC DriverKit service) — use camera redirection | possible | idem |
| USB-serial (FTDI, CP210x, CH34x, PL2303), CDC-ACM | no (Apple DriverKit dexts / AppleUSBCDC) | possible | /System/Library/DriverExtensions |
| Ethernet / Wi-Fi adapters, docks, hubs | no / never offered (hubs are not redirectable) | do not | — |
| Smart-card readers (CCID) | unclear (user-space `usbsmartcardreaderd`); use smart-card redirection instead | possible | not measured |
| Printers | probably claimable while idle (no kext) but CUPS may hold them; printer redirection is the right tool | — | not measured |
| iPhone / iPad, Android (adb/MTP) | iPhone: no (AppleUSBDeviceMux); Android: user-space only, probably claimable when adb is not running | — | not measured |

The UI states this; it never promises more (see "UI").

### Other clients
- **Microsoft Windows App for Mac (11.x)**: no generic USB redirection. Microsoft Learn "Compare Windows App features" (2026-12-11): USB and serial port redirection = Windows only; Mac redirects cameras, drives, microphones, printers, smart cards. AVD docs: "USB redirection is only available from a local Windows device." Locally: Windows App 11.4.4 is sandboxed with `com.apple.security.device.usb` only.
- **VMware Fusion 26**: signed (Developer ID) with `com.apple.vm.device-access` (checked locally) + a USB arbitrator service.
- **UTM**: QEMU usbredir/libusb, needs the same entitlement or root; on macOS 27 a PR adds AccessoryAccess (`com.apple.developer.accessory-access.usb`, user prompt, Developer ID).
- **Parallels**: own privileged service (not verified in detail). **VirtualHere** client: historically a kext installed with admin rights.
- So: generic USB passthrough on macOS is always done with an Apple-granted entitlement or a privileged helper.

What a properly signed build would add: with Developer ID + an Apple-granted `com.apple.vm.device-access`
(DTS has occasionally granted it to remote-access apps) — or on macOS 27, AccessoryAccess (user consent per
device; needs libusb/urbdrc changes to open through that framework — not done) — driver-owned devices
(storage, HID, serial, audio…) become capturable. Patch 0006 already handles that case (captures, counts,
releases). A privileged helper running urbdrc's libusb side as root is the other route (big change).

## Licensing decision
libusb is LGPL-2.1+. Static linking into the single Naru binary would require shipping relinkable objects.
Chosen: **libusb as a separate dylib** (`Contents/Frameworks/libusb-1.0.0.dylib`, unmodified 1.0.30,
`install_name @rpath/libusb-1.0.0.dylib`), **never linked**: the engine dlopen()s it only when a session
uses `/usb`. The user can replace it. `THIRD_PARTY_NOTICES.md` has the entry; make-app copies
libusb's COPYING to `Contents/Resources/libusb-COPYING.txt`. An IOKit backend without libusb was rejected:
far more code for the same device-access limits.

## Build changes
- `scripts/build-deps.sh` (additive): with `WITH_LIBUSB=1`, downloads `libusb-1.0.30.tar.bz2` from the
  GitHub release into `vendor/`, verifies SHA-256 `fea36f34…dbaf` (the digest GitHub publishes for the
  asset), builds a shared lib into `build/deps/libusb/{lib,include}` (`-mmacosx-version-min=14.0`, arm64),
  sets install name `@rpath/libusb-1.0.0.dylib`. Without `WITH_LIBUSB=1` nothing changes. No Homebrew
  paths in the dylib (checked: links only IOKit, CoreFoundation, Security, libobjc, libSystem).
- `scripts/build-freerdp.sh` (additive): `WITH_URBDRC="${WITH_URBDRC:-ON}"` → `-DCHANNEL_URBDRC(_CLIENT)`,
  `-DURBDRC_LIBUSB_DLOPEN=ON`, `LIBUSB_1_*` pointing at build/deps/libusb (headers only are used); passes
  `WITH_LIBUSB` to build-deps. `WITH_URBDRC=OFF` builds exactly as before.
  NOTE: default is now ON, so a default engine build needs network once (libusb tarball) and includes 0006.
- `patches/0006-urbdrc-macos-libusb-dlopen.patch` (+ README entry). Applies with 0001-0005 on a pristine 3.34.2 (checked).
- `scripts/make-app.sh` (additive): if the linked engine contains `urbdrc_DVCPluginEntry`, copies and ad-hoc
  signs the dylib into Contents/Frameworks (before the app is signed) and copies libusb's COPYING.
- Staged engine: `build/xcframework-usb/FreeRDP.xcframework` (build dir `build/freerdp-usb`), live
  `Frameworks/` untouched. Archive: all libusb symbols defined internally (the shim), no undefined libusb
  references, no Homebrew / build-deps paths.

### Patch 0006 — what it fixes (why each)
1. dlopen shim (`libusb_dl.c`, option `URBDRC_LIBUSB_DLOPEN`) — licensing, and the app runs without the dylib.
2. Upstream: a failing USB backend returned an error from the DVC plugin entry → drdynvc init fails →
   **all** dynamic channels (graphics pipeline, audio…) die. Now USB is just disabled (measured: session
   fine, "USB redirection unavailable" logged).
3. Upstream: `addr:` with a missing device was fatal the same way. Now a warning (measured).
4. Upstream bug (all platforms): `udev_get_device_handle` leaked a libusb_device reference per opened
   device. Harmless on Linux; on macOS libusb then refuses **every later `libusb_init` in the process**
   ("libusb_device reference not released on last exit") → USB only worked in the first session after app
   start. Measured before/after (alternating failures in a 5-cycle run → 5/5 OK).
5. Upstream bug: `udev_free` dereferenced a NULL `request_queue` when `udev_init` failed after opening the
   device → SIGSEGV. On macOS every refused device hit it (measured crash, fixed).
6. macOS device safety: a driver-owned device is captured (`libusb_detach_kernel_driver`; works only with
   root/entitlement) or refused before it is announced. Without this, upstream announces it, the server's
   configuration fails, and teardown calls `libusb_reset_device` — which on macOS is a re-enumeration
   (logical unplug/replug) of e.g. a mounted disk — and `libusb_attach_kernel_driver`, which on darwin
   decrements the capture count from 0 to -1 and re-enumerates too. Now: captures counted and undone
   exactly, no auto-detach on macOS (libusb's auto-detach release path would also release *our* capture),
   reset only for devices this client owns.
7. Idle poll timeout 500 µs → 100 ms (+ `libusb_interrupt_event_handler` at shutdown): upstream woke
   ~2000×/s for the whole session. Measured CPU of a 10 s session with the channel loaded ≈ without it.

## App side
- Model (`Sources/NaruModel/ConnectionProfile.swift`): `ConnectionProfile.usb: USBRedirectionSettings`
  { `mode` off|selected, `devices: [USBDeviceSelection]` (vendorID, productID, serial, name), `redirectNewDevices` }.
  Put on the profile, not inside `RedirectionSettings`, because RedirectionSettings uses synthesized Codable
  (a new key would break older libraries) and the redirection agent is editing it; decoding is tolerant
  (`try?` + `decodeIfPresent`, failable elements). `commandLineOption` → `/usb:id:vvvv:pppp#…[,auto]`
  (deduplicated). Serial is kept for display/presence only: urbdrc selects by vid:pid, so all devices with
  the same pair are redirected (the UI says so). `addr:` is never emitted (bus addresses change).
- `ConnectionArguments.swift`: one line appending the option.
- `Sources/NaruLibraryUI/USBDevices.swift` (new): `USBRedirectionSupport.isBundled` (dylib in
  Contents/Frameworks or next to the executable), `USBDeviceMonitor` (IOKit `IOUSBHostDevice` enumeration,
  live via `IOServiceAddMatchingNotification` first-match/terminated + a refresh 1.5 s later for late
  driver binding), `USBDeviceInfo` (name, ids, serial, location, classes, `driverBound` = an interface has a
  non-user-client child — the same test libusb uses, `kind`, hint), `USBRedirectionSection` (editor UI).
  Verified on this Mac: SanDisk / card reader → storage, "in use by macOS — share its folder instead";
  Realtek LAN → "in use by a macOS driver (serial / network adapter)"; hubs hidden.
- `ProfileEditor.swift`: one line in the Devices & Audio tab: `USBRedirectionSection(settings: $profile.usb)`.
- `Strings.swift` / `KoreanStrings.swift`: `section.usb`, `usb.*` (27 keys, en + ko).
- UI: mode picker (Off / Selected devices), selected devices with status (Connected / Not connected —
  redirected when plugged in / warning hint if macOS owns it), "Add Device…" menu split into "Can probably
  be redirected" and "In use by macOS", toggle "Also redirect devices plugged in during the session"
  (`auto`; FreeRDP's default filter keeps HID, storage, audio, smart card, hubs local), footer: what works,
  what does not (with the alternative feature), host-side requirement; "not in this build" when the dylib is missing.
- Build check: NaruModel + NaruLibraryUI compile clean in a package copy (the live tree's
  `DisplayChooser.swift`, another agent's work in progress, did not compile at the time — not mine).
  Model unit checks (`modeltest/main.swift`): old profile without `usb` decodes, round trip, tolerant
  decode, dedup, `auto` — all pass.

## Requests (facade / session — not edited by me)
None are required for the feature to work: the option goes through the normal command line and the
engine finds the dylib by `@executable_path`. Optional, recommended:
1. **Surface "device in use by macOS" in the session** (instead of only the log). In `naru_session.c`,
   when the session's WLog is set up, add a callback appender filter for logger
   `com.freerdp.channels.urbdrc.client` at ERROR whose message contains `"is in use by a macOS driver"`
   (format: `USB device %04x:%04x (bus %u, address %u) is in use by a macOS driver …`), parse vid:pid,
   and raise a new event to Swift (e.g. `NARU_EVENT_USB_REFUSED` with `uint16 vid, pid`), shown as a
   non-modal banner: "<device> stays with macOS: …". Also `"USB redirection unavailable"` (dylib missing).
2. `swift run` / `.build` dev runs: copy `build/deps/libusb/lib/libusb-1.0.0.dylib` next to the binary or
   export `FREERDP_LIBUSB_PATH`, otherwise USB is simply off.
3. If the app moves to hardened runtime + Developer ID: sign the dylib with the same identity (library
   validation); if it is ever sandboxed: add `com.apple.security.device.usb`.
4. `.rdp` import (`RDPFile.swift`, not touched): `usbdevicestoredirect:s:` could map to `usb.mode`, but
   Windows instance IDs/class GUIDs do not translate to vid:pid; left out.

## Host-side setup (in-app text is in Strings/KoreanStrings `usb.hostCaption`)
EN: USB device redirection must be allowed on the remote computer (Windows 10/11 Pro, Enterprise or
Education, or Windows Server with Remote Desktop Session Host; Windows Home cannot host RDP). On the remote
computer open Group Policy (gpedit.msc) ▸ Computer Configuration ▸ Administrative Templates ▸ Windows
Components ▸ Remote Desktop Services ▸ Remote Desktop Session Host ▸ Device and Resource Redirection ▸
"Do not allow supported Plug and Play device redirection" = **Disabled**, then restart. Install the device's
Windows driver on the remote computer. Azure Virtual Desktop: host pool RDP property `usbdevicestoredirect:s:*`;
Windows 365: low-level USB redirection is off by default — enable it with the same policy (Intune). The
"RemoteFX USB Device Redirection" policy under *Remote Desktop Connection Client* only affects Windows'
own client (mstsc), not Naru. Works best on links under ~20 ms.
KO: 원격 컴퓨터에서 USB 장치 리디렉션을 허용해야 합니다(Windows 10/11 Pro·Enterprise·Education 또는 원격
데스크톱 세션 호스트가 있는 Windows Server. Windows Home은 RDP 호스트가 될 수 없습니다). 원격 컴퓨터에서
그룹 정책(gpedit.msc) ▸ 컴퓨터 구성 ▸ 관리 템플릿 ▸ Windows 구성 요소 ▸ 원격 데스크톱 서비스 ▸ 원격 데스크톱
세션 호스트 ▸ 장치 및 리소스 리디렉션 ▸ "지원되는 플러그 앤 플레이 장치 리디렉션 허용 안 함"을 **사용 안 함**으로
설정하고 다시 시작하세요. 원격 컴퓨터에 해당 장치의 Windows 드라이버를 설치하세요. Azure Virtual Desktop은
호스트 풀 RDP 속성 `usbdevicestoredirect:s:*`, Windows 365는 기본적으로 꺼져 있으므로 같은 정책(Intune)으로
켜야 합니다. "원격 데스크톱 연결 클라이언트"의 "RemoteFX USB 장치 리디렉션" 정책은 Windows 자체 클라이언트
(mstsc)에만 해당하며 Naru와는 관계없습니다. 지연 시간이 20 ms 이하인 연결에서 가장 잘 동작합니다.

## What was verified vs. what needs a Windows host
Verified here (staged engine + naru-probe against the local shadow server on 127.0.0.1:34700, logs in scratch):
- channel loads, libusb dlopen()ed from the given path ("using libusb from …"), device enumeration, the
  driver-owned test drive refused before announce; drive stays mounted; session normal (`run-usb-present.log`).
- default search path: probe binary placed at `fakeapp/Naru.app/Contents/MacOS/` with the dylib in
  `Contents/Frameworks/`, no env var → "using libusb from …/Naru.app/Contents/Frameworks/libusb-1.0.0.dylib" (`run-bundlepath.log`).
- dylib missing → "USB redirection unavailable", session normal (`run-nodylib.log`).
- selected device absent (`id:1234:5678`) → warning, session normal; bad `addr:` → warning, session normal.
- 5 connect/disconnect cycles with the test drive selected → refused 5/5, no libusb init failure, no leak
  message, 4 threads at exit (`run-cycles.log`).
- ASan build of the whole engine (`asan/`) + ASan naru-probe: 4 scenarios × 3 cycles + missing dylib:
  0 ASan reports.
- Naru app binary built against the staged engine: `otool -L` shows no libusb — it can only ever be loaded
  by the dlopen in a session, so launch with or without the dylib is identical. (The GUI app was not
  launched: it would use the real app-support folder.)
- No server-side urbdrc exists in FreeRDP (channels/urbdrc has client + common only; the proxy only
  forwards), so the MS-RDPEUSB exchange itself (add-device, URB transfers) is **not** verified locally.
- Unplug mid-session: not tested (needs physical access; no capturable device anyway).

Windows host test (what the user should do, success criteria):
1. Host: policy above = Disabled, restart. Mac: a driverless device (e.g. a J-Link/ST-Link/CMSIS-DAP probe,
   a license dongle, an RTL-SDR, a phone/board in DFU mode).
2. Naru: profile ▸ Devices & Audio ▸ USB Devices ▸ Selected devices ▸ Add Device… (it must be listed under
   "Can probably be redirected") ▸ connect.
3. Success: within ~2 s the device appears in the host's Device Manager under "Remote USB devices"/its class
   and its Windows software sees it; Mac log has no "in use by a macOS driver". Disconnect: it disappears from
   Windows and is usable on the Mac again (e.g. by the vendor's macOS tool).
4. Plug-in during session: unplug/re-plug the selected device → it reappears on Windows. With "Also redirect
   devices plugged in during the session", a new driverless device should appear too.
5. Negative: select the USB stick → session works, stick stays on the Mac, log/banner says it is in use by macOS.
