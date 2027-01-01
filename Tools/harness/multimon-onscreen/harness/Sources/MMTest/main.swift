// Multi-monitor phase 2b harness: real SessionWindowController / MonitorWindowController windows
// against the local multi-monitor test server. Never activates the app (accessory policy, no
// NSApp.activate), dims its windows, closes everything on exit / watchdog / signals.
//   MMTest windowed PORT [swap]     two small windowed monitors (built-in + external)
//   MMTest single PORT              a server that keeps one desktop (collapse)
//   MMTest flap PORT                reconnects through a flapping relay (PORT = relay)
//   MMTest cycles PORT N            N open/close cycles of a 2-monitor session
//   MMTest fullscreen PORT          both displays full screen (≤ 8 s)
//   MMTest h264 PORT                display-mode switch logic (single window, local)
//   MMTest all PORT [quick]         "all displays": every display full screen, simulated hot-plug
//                                   (unplug / re-plug / a third virtual display), ⌃⌥⌘D, ⌃⌥⌘F
import AppKit
import Metal
import NaruCore
import NaruEngine
@testable import NaruRender
@testable import NaruSession

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let mode = args.count > 1 ? args[1] : "windowed"
let port = args.count > 2 ? Int(args[2]) ?? 34010 : 34010
let extra = Array(args.dropFirst(3))
let t0 = ProcessInfo.processInfo.systemUptime
func now() -> Double { ProcessInfo.processInfo.systemUptime }
func log(_ s: String) { print(String(format: "[%6.2f] ", now() - t0) + s) }

let watchdogSeconds = Double(ProcessInfo.processInfo.environment["WATCHDOG"] ?? "120") ?? 120
Thread.detachNewThread {
    Thread.sleep(forTimeInterval: watchdogSeconds)
    print("WATCHDOG: exiting")
    _exit(3)
}
for sig in [SIGINT, SIGTERM, SIGHUP] { signal(sig) { _ in _exit(4) } }

let mmColors: [(UInt8, UInt8, UInt8)] = [(180, 40, 40), (40, 160, 60), (40, 70, 190), (200, 120, 30),
                                         (130, 50, 170), (30, 150, 150), (140, 140, 40), (200, 80, 140)]
func near(_ a: (UInt8, UInt8, UInt8), _ b: (UInt8, UInt8, UInt8), _ tol: Int = 24) -> Bool {
    abs(Int(a.0) - Int(b.0)) <= tol && abs(Int(a.1) - Int(b.1)) <= tol && abs(Int(a.2) - Int(b.2)) <= tol
}

struct Image {
    var w: Int, h: Int, bytes: [UInt8]
    func px(_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
        let o = (y * w + x) * 4
        return (bytes[o + 2], bytes[o + 1], bytes[o])
    }
    func codeRow(x: Int, y: Int) -> UInt32? {
        var v: UInt32 = 0
        for bit in 0..<32 {
            let cx = x + bit * 16 + 8, cy = y + 8
            guard cx < w, cy < h else { return nil }
            let p = px(cx, cy)
            let lum = (Int(p.0) + Int(p.1) + Int(p.2)) / 3
            if lum > 200 { v |= 1 << (31 - bit) } else if lum > 60 { return nil }
        }
        return v
    }
}

@MainActor final class Readback {
    var want = Set<Int>()
    var images: [Int: Image] = [:]
    func install(_ r: MetalRenderer) {
        let device = r.device
        r.drawableHook = { [weak self] tex, viewID, cb in
            MainActor.assumeIsolated {
                guard let self, self.want.contains(viewID) else { return }
                self.want.remove(viewID)
                let bpr = tex.width * 4
                guard let buf = device.makeBuffer(length: bpr * tex.height, options: .storageModeShared),
                      let blit = cb.makeBlitCommandEncoder() else { return }
                blit.copy(from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: tex.width, height: tex.height, depth: 1), to: buf,
                          destinationOffset: 0, destinationBytesPerRow: bpr, destinationBytesPerImage: bpr * tex.height)
                blit.endEncoding()
                let w = tex.width, h = tex.height
                cb.addCompletedHandler { _ in
                    let bytes = [UInt8](UnsafeRawBufferPointer(start: buf.contents(), count: bpr * h))
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.images[viewID] = Image(w: w, h: h, bytes: bytes) } }
                }
            }
        }
    }
}

@MainActor final class Driver: NSObject, NSApplicationDelegate {
    var failures = 0
    var passes = 0
    var controllers: [SessionWindowController] = []
    let readback = Readback()

    func check(_ ok: Bool, _ what: String) {
        log((ok ? "PASS " : "FAIL ") + what)
        if ok { passes += 1 } else { failures += 1 }
    }
    func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    func until(_ timeout: Double, _ cond: () -> Bool) async -> Bool {
        let end = now() + timeout
        while now() < end { if cond() { return true }; await sleep(0.05) }
        return cond()
    }

    var displays: [LocalDisplay] { DisplayArrangement.current() }
    var builtin: LocalDisplay? { displays.first { $0.topInset > 0 } }
    var external: LocalDisplay? { displays.first { $0.topInset == 0 } }

    func profile(entries: [MonitorEntry], port: Int = port) -> ConnectionProfile {
        // Real-host runs: MM_HOST / MM_USER from the environment, password from NARU_PASS
        // (never printed). Default: the local test server.
        let env = ProcessInfo.processInfo.environment
        var p = ConnectionProfile(name: "Naru mm test", host: env["MM_HOST"] ?? "127.0.0.1",
                                  port: env["MM_HOST"] != nil ? (Int(env["MM_PORT"] ?? "") ?? 3389) : port,
                                  username: env["MM_USER"] ?? "bench")
        if env["MM_HOST"] != nil { p.security.autoReconnect = false; p.redirection.clipboard = false; p.redirection.audioOutput = .off }
        p.security.certificatePolicy = .ignore
        p.redirection.audioOutput = .off
        p.redirection.clipboard = false
        p.display.monitorMode = .multi
        p.display.monitors = entries
        p.display.sizing = .followWindow
        p.display.adaptiveRetina = false
        p.performance.frameInterpolation = .off
        return p
    }

    func open(_ p: ConnectionProfile) -> SessionWindowController? {
        guard let c = SessionWindowController(request: SessionRequest(profile: p, password: ProcessInfo.processInfo.environment["NARU_PASS"] ?? "bench", newWindow: true)) else { return nil }
        controllers.append(c)
        readback.install(c.renderer)
        c.start()
        dim(c)
        return c
    }

    /// Dim, keep above other apps' windows without activating (test only).
    func dim(_ c: SessionWindowController) {
        for w in c.sessionWindows {
            w.alphaValue = 0.3
            if w.styleMask.contains(.titled) { w.level = .floating }
        }
    }

    func close(_ c: SessionWindowController) async {
        c.closeSession()
        controllers.removeAll { $0 === c }
        _ = await until(5) { SessionManager.liveEngineSessions == 0 }
    }

    func waitConnected(_ c: SessionWindowController, _ t: Double = 15) async -> Bool {
        await until(t) { c.phase == .connected }
    }

    /// Waits until the server honoured the planned layout and every view's monitor is shown.
    func waitHonoured(_ c: SessionWindowController, _ t: Double = 8) async -> Bool {
        await until(t) {
            guard let l = c.serverLayout, let p = c.plannedLayout, l.matches(p), !l.awaitingServer else { return false }
            return c.renderer.shownMonitorKeys().count >= p.monitors.count && c.monitorWindowsForTest.allSatisfy(\.isShown)
        }
    }

    func capture(_ views: [MetalDesktopView]) async -> [Int: Image] {
        readback.images = [:]
        for v in views { readback.want.insert(v.interpolationViewID); v.requestRedraw() }
        _ = await until(3) { views.allSatisfy { $0.window?.screen == nil || self.readback.images[$0.interpolationViewID] != nil } }
        return readback.images
    }

    /// What each view drew must be exactly its monitor of the pattern: drawable == monitor size,
    /// white frame on the view's edges, the monitor's colour inside, code rows naming the monitor
    /// the plan put on that window.
    func checkViews(_ c: SessionWindowController, _ tag: String) async {
        guard let l = c.serverLayout else { check(false, "\(tag): no server layout"); return }
        await sleep(0.6) // a full repaint after the change
        let views = c.allViews
        let imgs = await capture(views)
        for v in views {
            let name = v === c.desktopView ? "main" : "monitor"
            if v.window?.screen == nil {
                // a simulated display that does not exist: no screen, so no display link ticks
                log("SKIP \(tag) \(name): window on a simulated display (no screen, nothing drawn)"); continue
            }
            guard let img = imgs[v.interpolationViewID] else { check(false, "\(tag) \(name): no readback"); continue }
            let src = v.sourceRect()
            guard let m = l.monitors.first(where: { l.framebufferRect(of: $0) == src }) else {
                check(false, "\(tag) \(name): source \(src) is no reported monitor"); continue
            }
            let sizeOK = img.w == Int(m.width) && img.h == Int(m.height)
            let idx = l.sent.firstIndex { $0.rect == m.rect } ?? -1
            let want = mmColors[max(0, idx) % 8]
            let w = img.w, h = img.h
            func global(_ x: Int, _ y: Int) -> Bool { (src.x + x < 1024 && src.y + y < 256) || (x < 1024 && y < 256) }
            let edges: [(Int, Int, (UInt8, UInt8, UInt8))] = [
                (0, h / 2, (255, 255, 255)), (w - 1, h / 2, (255, 255, 255)),
                (w * 2 / 3, h - 1, (255, 255, 255)), (w * 2 / 3, h - 5, want),
                (6, h * 3 / 4, want), (w - 7, h * 3 / 4, want), (3, h * 3 / 4, (255, 255, 255)), (4, h * 3 / 4, want), (w - 4, h * 3 / 4, (255, 255, 255)), (w - 5, h * 3 / 4, want), (w * 2 / 3, h - 4, (255, 255, 255))]
            // the frame is exactly at the edge: the pixel next to it is the body colour
            let edgeOK = edges.allSatisfy { global($0.0, $0.1) || near(img.px($0.0, $0.1), $0.2) }
            if !edgeOK {
                let row = (0..<8).map { img.px($0, h * 3 / 4) } + (w - 8..<w).map { img.px($0, h * 3 / 4) }
                let col = (0..<4).map { img.px(w * 2 / 3, $0) } + (h - 4..<h).map { img.px(w * 2 / 3, $0) }
                log("  body \([(w / 8, h * 7 / 8), (w * 7 / 8, h * 7 / 8), (w / 8, h / 2), (w/2, h*3/4), (20, h*3/4), (6, h/2), (6, h*7/8)].map { img.px($0.0, $0.1) }.map { "\($0.0),\($0.1),\($0.2)" }) want \(want)")
                log("  top row: \(stride(from: 0, to: w, by: 50).map { img.px($0, 1) }.map { "\($0.0),\($0.1),\($0.2)" })")
                log("  edge pixels row: \(row.map { "\($0.0),\($0.1),\($0.2)" }) col: \(col.map { "\($0.0),\($0.1),\($0.2)" })")
            }
            let bodyOK = [(w / 8, h * 7 / 8), (w * 7 / 8, h * 7 / 8), (w / 8, h / 2)].allSatisfy { near(img.px($0.0, $0.1), want) }
            let g = img.codeRow(x: 16, y: 288), hh = img.codeRow(x: 16, y: 304), ii = img.codeRow(x: 16, y: 320)
            let wantG = 0x4D4D_0000 | UInt32(max(0, idx)) << 8 | (m.isPrimary ? 0x80 : 0) | UInt32(l.sent.count)
            let wantI = UInt32(Int(m.left) + 32768) << 16 | UInt32(Int(m.top) + 32768)
            // the low byte (the server's monitor count) is not compared: the test server keeps the
            // count of an earlier connection after a reconnect with fewer monitors (seen in `all`
            // after a 4-monitor layout); index, primary flag, size and position are.
            let codesOK = (g ?? 0) & ~0x7F == wantG & ~0x7F && hh == (m.width << 16 | m.height) && ii == wantI
            if !codesOK {
                log(String(format: "  codes g=%08x want %08x, h=%08x want %08x, i=%08x want %08x (sent %d)", g ?? 0, wantG,
                           hh ?? 0, m.width << 16 | m.height, ii ?? 0, wantI, l.sent.count))
            }
            let key = v.monitorKey ?? -1
            let planOK = c.plannedRectForTest(key: key) == m.rect
            let hz = v.window?.screen?.maximumFramesPerSecond ?? 0
            check(sizeOK && edgeOK && bodyOK && codesOK && planOK,
                  "\(tag) \(name) on \(v.window?.screen?.localizedName ?? "?") (\(hz) Hz): drawable \(img.w)x\(img.h) = monitor \(m) fb \(src) colour#\(idx) size=\(sizeOK) edges=\(edgeOK) body=\(bodyOK) codes=\(codesOK) plan=\(planOK)")
        }
    }

    func fps(_ c: SessionWindowController, seconds: Double) async -> [String] {
        let views = c.allViews
        let before = views.map(\.presentedCount)
        await sleep(seconds)
        return zip(views, before).map { v, b in
            String(format: "%@ %d Hz: %.1f fps", v.window?.screen?.localizedName ?? "?", v.window?.screen?.maximumFramesPerSecond ?? 0,
                   Double(v.presentedCount - b) / seconds)
        }
    }

    func mouseEvent(_ type: NSEvent.EventType, in v: MetalDesktopView, at p: NSPoint) -> NSEvent {
        // p: view points from the top-left (flipped view)
        let inWindow = v.convert(p, to: nil)
        return NSEvent.mouseEvent(with: type, location: inWindow, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                  windowNumber: v.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    /// Pointer: a move and a click in a view must reach the engine as framebuffer coordinates
    /// (monitor origin + 2 × points on a 2x display), and the server must report that position.
    func checkPointer(_ c: SessionWindowController, _ v: MetalDesktopView, _ p: NSPoint, _ tag: String) async {
        let src = v.sourceRect()
        let scale = v.backingScale
        let want = (Int32(src.x + Int(p.x * scale)), Int32(src.y + Int(p.y * scale)))
        v.mouseMoved(with: mouseEvent(.mouseMoved, in: v, at: p))
        _ = await until(1) { RDPSession.inputCountsForTest.lastMove == want }
        let sent = RDPSession.inputCountsForTest.lastMove
        v.mouseDown(with: mouseEvent(.leftMouseDown, in: v, at: p))
        v.mouseUp(with: mouseEvent(.leftMouseUp, in: v, at: p))
        let button = RDPSession.lastButtonForTest
        // the pattern shows the position the server received (code row at fb (0,48))
        var seen: UInt32?
        let wantCode = UInt32(truncatingIfNeeded: want.0) << 16 | UInt32(truncatingIfNeeded: want.1) & 0xFFFF
        _ = await until(3) {
            guard let img = c.renderer.copyDisplayedImage(), let data = img.dataProvider?.data as Data? else { return false }
            let bytes = [UInt8](data)
            seen = Image(w: img.width, h: img.height, bytes: bytes).codeRow(x: 0, y: 48)
            return seen == wantCode
        }
        check(sent == want && button == want && seen == wantCode,
              "\(tag): view point \(p) → sent move \(sent) click \(button), want \(want); server saw \(String(format: "%08x", seen ?? 0))")
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        naru_set_log_level(1)
        NSApp.setActivationPolicy(.accessory)
        MetalDesktopView.readbackForTests = true
        MetalDesktopView.drawWhenHiddenForTests = ProcessInfo.processInfo.environment["DRAW_HIDDEN"] == "1"
        UserDefaults.standard.set(99, forKey: ChromePreferences.hintCountKey) // no hint popups
        Task {
            defer {
                for c in controllers { c.shutdown() }
                SessionManager.waitForTeardown(timeout: 3)
                log("RESULT \(passes) passed, \(failures) failed; live engines \(SessionManager.liveEngineSessions)")
                exit(failures == 0 ? 0 : 1)
            }
            switch mode {
            case "windowed": await windowed(swap: extra.contains("swap"))
            case "single": await single()
            case "flap": await flap()
            case "cycles": await cycles(Int(extra.first ?? "15") ?? 15)
            case "fullscreen": await fullscreen()
            case "h264": await h264()
            case "all": await allDisplays()
            case "realhost": await realHost()
            default: log("unknown mode")
            }
        }
    }

    func windowedEntries(swap: Bool, size: (Double, Double) = (600, 360)) -> [MonitorEntry]? {
        guard let b = builtin, let e = external else { log("need the built-in and an external display"); return nil }
        return [MonitorEntry(displayUUID: b.uuid, displayName: b.name, form: .window, windowWidth: size.0, windowHeight: size.1, isPrimary: !swap),
                MonitorEntry(displayUUID: e.uuid, displayName: e.name, form: .window, windowWidth: size.0, windowHeight: size.1, isPrimary: swap)]
    }

    // MARK: scenarios

    func windowed(swap: Bool) async {
        guard let entries = windowedEntries(swap: swap), let c = open(profile(entries: entries)) else { return }
        check(await waitConnected(c), "connected")
        check(c.multiActive && c.monitorWindowsForTest.count == 1, "two windows (main + 1 monitor window)")
        check(await waitHonoured(c), "server honoured \(c.serverLayout.map { "\($0.desktopWidth)x\($0.desktopHeight)" } ?? "-")")
        log("HUD-like: \(c.renderer.desktopLayoutDescription())")
        for w in c.sessionWindows { log("window \(w.frame) on \(w.screen?.localizedName ?? "?") visible=\(w.occlusionState.contains(.visible)) key=\(w.isKeyWindow)") }
        await checkViews(c, "connect")
        for line in await fps(c, seconds: 3) { log("fps " + line) }
        if let mw = c.monitorWindowsForTest.first {
            await checkPointer(c, mw.view, NSPoint(x: 100, y: 80), "pointer on monitor window")
            await checkPointer(c, c.desktopView, NSPoint(x: 300, y: 200), "pointer on main window")
            // live resize of the monitor window → that monitor's size changes (debounced)
            let before = c.serverLayout?.desktopWidth ?? 0
            mw.window?.setContentSize(NSSize(width: 680, height: 400))
            let changed = await until(6) { (c.serverLayout?.desktopWidth ?? 0) != before && c.serverLayout?.awaitingServer == false }
            let hon = await waitHonoured(c)
            check(changed && hon, "resize monitor window → layout \(c.serverLayout.map { "\($0.desktopWidth)x\($0.desktopHeight)" } ?? "-")")
            await checkViews(c, "after resize")
        }
        // ⌃⌥⌘D: one window, then the layout again
        c.perform(.toggleDisplays)
        check(await until(6) { !c.multiActive && c.monitorWindowsForTest.isEmpty && c.serverLayout?.monitors.count == 1 && c.serverLayout?.awaitingServer == false },
              "⌃⌥⌘D → one window, desktop \(c.serverLayout.map { "\($0.desktopWidth)x\($0.desktopHeight) n=\($0.monitors.count) awaiting=\($0.awaitingServer)" } ?? "-") multi=\(c.multiActive) windows=\(c.monitorWindowsForTest.count) switches=\(c.modeSwitchCountForTest) phase=\(c.phase)")
        await sleep(1)
        c.perform(.toggleDisplays)
        dim(c)
        check(await waitHonoured(c), "⌃⌥⌘D → layout again")
        dim(c)
        await checkViews(c, "after toggle")
        // simulated unplug of the external display, then re-plug
        let real = DisplayArrangement.current()
        DisplayArrangement.overrideForTest = { real.filter { $0.topInset > 0 } }
        c.refreshDisplaysForTest()
        // a windowed monitor whose display is gone opens on the main display (MonitorPlan rule)
        // the window that belongs to the external display: the monitor window, or the main one when swapped
        let externalWindow: () -> NSWindow? = { swap ? c.desktopView.window : c.monitorWindowsForTest.first?.window }
        check(await until(6) { externalWindow()?.screen?.safeAreaInsets.top ?? 0 > 0 && c.serverLayout?.awaitingServer == false },
              "external display gone → its window moved to the built-in display; notices \(c.noticesForTest)")
        _ = await waitHonoured(c)
        dim(c)
        await checkViews(c, "display gone")
        DisplayArrangement.overrideForTest = nil
        c.refreshDisplaysForTest()
        check(await until(8) { externalWindow()?.screen?.safeAreaInsets.top == 0 }, "external display back → window back on it")
        dim(c)
        check(await waitHonoured(c), "honoured after re-plug")
        await checkViews(c, "after re-plug")
        c.toggleHUD(); await sleep(1.1)
        log("HUD rows: " + c.hudModelRowsForTest().filter { $0.hasPrefix("Monitors") || $0.hasPrefix("Layout") || $0.hasPrefix("Desktop") || $0.hasPrefix("Per window") || $0.hasPrefix("Interpolation") || $0.hasPrefix("Colour") || $0.hasPrefix("HDR display") || $0.hasPrefix("Graphics") }.joined(separator: " | "))
        await close(c)
        check(SessionManager.liveEngineSessions == 0, "closed, live engines 0")
    }

    func single() async {
        guard let entries = windowedEntries(swap: false), let c = open(profile(entries: entries)) else { return }
        check(await waitConnected(c), "connected")
        check(await until(8) { !c.multiActive && c.monitorWindowsForTest.isEmpty }, "single-desktop server → one window")
        check(c.noticesForTest.contains(L10n.serverSingleMonitor), "notice shown: \(c.noticesForTest)")
        await sleep(1)
        let s = c.renderer.stats.snapshot()
        log("desktop \(s.remoteWidth)x\(s.remoteHeight), view \(c.desktopView.bounds.size)")
        await close(c)
    }

    func flap() async {
        guard let entries = windowedEntries(swap: false), let c = open(profile(entries: entries)) else { return }
        check(await waitConnected(c), "connected")
        _ = await waitHonoured(c)
        // sample both windows' overlay state and drawn luma for 12 s while the relay cuts
        var overlaySeen = 0, overlayMismatch = 0, phases: [String] = []
        let end = now() + 12
        while now() < end {
            let a = c.overlayStateForTest
            let others = c.monitorWindowsForTest.map { ($0.overlayHost.isHidden, $0.overlayHost.alphaValue) }
            if !a.hidden { overlaySeen += 1 }
            for o in others where o.0 != a.hidden { overlayMismatch += 1 }
            let p = "\(c.phase)"
            if phases.last != p { phases.append(p) }
            await sleep(0.1)
        }
        log("phases: \(phases.joined(separator: " → "))")
        check(overlayMismatch == 0, "overlay on every window together (samples with overlay up: \(overlaySeen), mismatches \(overlayMismatch))")
        if c.phase == .connected, await waitHonoured(c, 4) { await checkViews(c, "after reconnects") }
        await close(c)
    }

    func cycles(_ n: Int) async {
        guard let entries = windowedEntries(swap: false) else { return }
        for i in 0..<n {
            guard let c = open(profile(entries: entries)) else { return }
            let ok = await waitConnected(c, 10)
            _ = await waitHonoured(c, 3)
            let wins = c.sessionWindows.count
            await close(c)
            let threads = Thread.isMainThread ? countThreads() : 0
            log("cycle \(i + 1): connected=\(ok) windows=\(wins) live=\(SessionManager.liveEngineSessions) threads=\(threads)")
            if !ok || SessionManager.liveEngineSessions != 0 { failures += 1 }
        }
        check(NSApp.windows.filter(\.isVisible).isEmpty, "no window left (\(NSApp.windows.filter(\.isVisible).count))")
        log("PAUSE for leaks"); await sleep(Double(ProcessInfo.processInfo.environment["LEAKS_PAUSE"] ?? "0") ?? 0)
    }

    func countThreads() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS else { return -1 }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        return Int(count)
    }

    func fullscreen() async {
        guard let b = builtin, let e = external else { return }
        let notch = extra.contains("notch")
        var p = profile(entries: [MonitorEntry(displayUUID: b.uuid, displayName: b.name, form: .fullScreen, isPrimary: true),
                                  MonitorEntry(displayUUID: e.uuid, displayName: e.name, form: .fullScreen)])
        p.display.useNotchArea = notch
        guard let c = SessionWindowController(request: SessionRequest(profile: p, password: ProcessInfo.processInfo.environment["NARU_PASS"] ?? "bench", newWindow: true)) else { return }
        controllers.append(c)
        readback.install(c.renderer)
        c.start()
        check(await waitConnected(c), "connected")
        check(await waitHonoured(c, 5), "honoured \(c.serverLayout.map { "\($0.desktopWidth)x\($0.desktopHeight)" } ?? "-")")
        await checkViews(c, "full screen notch=\(notch)")
        for w in c.sessionWindows { log("window \(w.frame) on \(w.screen?.localizedName ?? "?") borderless=\(!w.styleMask.contains(.titled))") }
        for line in await fps(c, seconds: 1.5) { log("fps " + line) }
        if extra.contains("quick") { c.shutdown(); controllers.removeAll(); return }
        log("h264Session=\(c.h264SessionForTest)")
        // notch toggle live
        let before = c.serverLayout?.desktopHeight ?? 0
        c.perform(.toggleNotchArea)
        let n1 = await until(6) { (c.serverLayout?.desktopHeight ?? 0) != before }
        let h1 = await waitHonoured(c)
        check(n1 && h1, "notch toggle → desktop \(c.serverLayout.map { "\($0.desktopWidth)x\($0.desktopHeight)" } ?? "-")")
        await checkViews(c, "after notch toggle")
        // ⌃⌥⌘F: every monitor a window (inside the H.264 envelope again → one quiet reconnect after settling)
        let sw = c.modeSwitchCountForTest
        c.perform(.toggleFullScreen)
        for _ in 0..<6 { await sleep(0.5); log("  styles \(c.sessionWindows.map { $0.styleMask.rawValue }) phase \(c.phase)") }
        let f1 = await until(10) { c.sessionWindows.allSatisfy { $0.styleMask.contains(.titled) } && c.phase == .connected }
        let f2 = await waitHonoured(c, 10)
        check(f1 && f2, "⌃⌥⌘F → windows on both displays [f1=\(f1) f2=\(f2) matches=\(c.serverLayout.map { l in c.plannedLayout.map { l.matches($0) } ?? false } ?? false) awaiting=\(c.serverLayout?.awaitingServer ?? true) shown=\(c.renderer.shownMonitorKeys()) windowsShown=\(c.monitorWindowsForTest.map(\.isShown))], desktop \(c.serverLayout.map { "\($0.desktopWidth)x\($0.desktopHeight)" } ?? "-"), mode switches \(c.modeSwitchCountForTest - sw), h264Session=\(c.h264SessionForTest), phase \(c.phase)")
        await checkViews(c, "windows form")
        for w in c.sessionWindows { log("window \(w.frame) on \(w.screen?.localizedName ?? "?") style \(w.styleMask.rawValue) fs=\(c.isFullScreen)") }
        c.perform(.toggleFullScreen)
        let g1 = await until(10) { c.sessionWindows.allSatisfy { !$0.styleMask.contains(.titled) } }
        let g2 = await waitHonoured(c, 10)
        check(g1 && g2, "⌃⌥⌘F → full screen again, desktop \(c.serverLayout.map { "\($0.desktopWidth)x\($0.desktopHeight)" } ?? "-"), mode switches \(c.modeSwitchCountForTest - sw)")
        await checkViews(c, "full screen again")
        c.perform(.toggleDisplays)
        check(await until(6) { !c.multiActive && c.sessionWindows.count == 1 }, "⌃⌥⌘D from full screen → one window (full screen: \(c.isFullScreen))")
        c.shutdown()
        controllers.removeAll()
    }

    /// "All displays" (MonitorMode.all): one full-screen monitor per connected display, primary
    /// on the display the session window starts on; hot-plug simulated through
    /// DisplayArrangement.overrideForTest (the windows stay on the real displays).
    func allDisplays() async {
        let real = displays
        guard real.count >= 2, let b = builtin else { log("needs two displays"); return }
        var p = profile(entries: [])
        p.display.monitorMode = .all
        guard let c = SessionWindowController(request: SessionRequest(profile: p, password: ProcessInfo.processInfo.environment["NARU_PASS"] ?? "bench", newWindow: true)) else { return }
        controllers.append(c)
        readback.install(c.renderer)
        // the session window starts on the built-in display → the remote primary goes there
        if let screen = DisplayArrangement.screen(for: b.displayID) {
            let v = screen.visibleFrame
            c.window?.setFrame(NSRect(x: v.midX - 300, y: v.midY - 200, width: 600, height: 400), display: false)
        }
        c.start()
        dim(c)
        check(await waitConnected(c), "connected")
        check(c.multiActive && c.sessionWindows.count == real.count, "one window per display: \(c.sessionWindows.count) for \(real.count) displays")
        check(c.sessionWindows.allSatisfy { !$0.styleMask.contains(.titled) }, "all borderless full screen")
        check(await waitHonoured(c), "honoured \(c.serverLayout.map { "\($0.desktopWidth)x\($0.desktopHeight) n=\($0.monitors.count)" } ?? "-")")
        check(c.desktopView.window?.screen.flatMap(DisplayArrangement.localDisplay(for:))?.uuid == b.uuid
              && c.serverLayout?.monitors.first(where: \.isPrimary).map { c.desktopView.sourceRect() == c.serverLayout!.framebufferRect(of: $0) } == true,
              "primary monitor on the built-in display (the session window's)")
        dim(c)
        await checkViews(c, "all connect")
        for w in c.sessionWindows { log("window \(w.frame) on \(w.screen?.localizedName ?? "?")") }
        if extra.contains("quick") { await close(c); return }

        // unplug every display but the built-in → one window (full screen on the built-in)
        DisplayArrangement.overrideForTest = { real.filter { $0.uuid == b.uuid } }
        c.refreshDisplaysForTest()
        check(await until(8) { !c.multiActive && c.monitorWindowsForTest.isEmpty && c.serverLayout?.monitors.count == 1 && c.serverLayout?.awaitingServer == false },
              "displays gone → one window, desktop \(c.serverLayout.map { "\($0.desktopWidth)x\($0.desktopHeight)" } ?? "-") fullScreen=\(c.isFullScreen) notices \(c.noticesForTest.suffix(1))")
        // re-plug → all displays again (auto-added in this mode)
        DisplayArrangement.overrideForTest = nil
        c.refreshDisplaysForTest()
        check(await until(8) { c.multiActive && c.sessionWindows.count == real.count }, "display back → added automatically")
        dim(c)
        check(await waitHonoured(c), "honoured after re-plug")
        await checkViews(c, "after re-plug")

        // a third (virtual) display appears to the right of the arrangement → a third monitor
        let maxX = real.map { $0.frame.maxX }.max() ?? 0
        let ref = real.first { $0.uuid != b.uuid } ?? real[0]
        let virt = LocalDisplay(id: 0x7FFF_0001, uuid: "display-virtual-test", frame: MMRect(x: maxX, y: ref.frame.y, width: 1280, height: 720),
                                backingScale: 1, isMain: false, name: "Virtual test display")
        DisplayArrangement.overrideForTest = { real + [virt] }
        c.refreshDisplaysForTest()
        check(await until(8) { c.sessionWindows.count == real.count + 1 }, "third display → third window (\(c.sessionWindows.count))")
        dim(c)
        let h3 = await waitHonoured(c, 12)
        check(h3 && c.serverLayout?.monitors.count == real.count + 1,
              "3 monitors honoured \(c.serverLayout.map { "\($0.desktopWidth)x\($0.desktopHeight) n=\($0.monitors.count)" } ?? "-"), display-mode reconnects \(c.modeSwitchCountForTest)")
        if h3 { await checkViews(c, "three displays") }
        DisplayArrangement.overrideForTest = nil
        c.refreshDisplaysForTest()
        check(await until(8) { c.sessionWindows.count == real.count }, "virtual display gone → its window closed")
        check(await waitHonoured(c, 12), "honoured after removal")

        // ⌃⌥⌘D: one window, then all displays again
        c.perform(.toggleDisplays)
        check(await until(8) { !c.multiActive && c.sessionWindows.count == 1 && c.serverLayout?.monitors.count == 1 && c.serverLayout?.awaitingServer == false },
              "⌃⌥⌘D → one window")
        await sleep(1)
        c.perform(.toggleDisplays)
        dim(c)
        let back = await until(8) { c.multiActive && c.sessionWindows.count == real.count }
        let backH = await waitHonoured(c, 10)
        check(back && backH, "⌃⌥⌘D → all displays again")
        dim(c)
        await checkViews(c, "after ⌃⌥⌘D")
        // ⌃⌥⌘F: every display's monitor a window, and back
        c.perform(.toggleFullScreen)
        dim(c)
        let wf = await until(10) { c.sessionWindows.count == real.count && c.sessionWindows.allSatisfy { $0.styleMask.contains(.titled) } }
        let wfH = await waitHonoured(c, 12)
        check(wf && wfH, "⌃⌥⌘F → windows, desktop \(c.serverLayout.map { "\($0.desktopWidth)x\($0.desktopHeight)" } ?? "-")")
        c.perform(.toggleFullScreen)
        let ff = await until(10) { c.sessionWindows.allSatisfy { !$0.styleMask.contains(.titled) } }
        let ffH = await waitHonoured(c, 12)
        check(ff && ffH, "⌃⌥⌘F → full screen again")
        await close(c)
        check(SessionManager.liveEngineSessions == 0, "closed, live engines 0")
    }

    /// Real Windows host, multi-monitor full screen (MM_HOST…): no input, no pattern checks —
    /// layout honoured, codec, per-view presented fps. extra: "all" = every display (MonitorMode.all),
    /// default = built-in (primary) + one external; "seconds=N" measuring time (default 5).
    func realHost() async {
        guard let b = builtin, let e = external else { log("needs the built-in and an external display"); return }
        var p: ConnectionProfile
        if extra.contains("all") {
            p = profile(entries: [])
            p.display.monitorMode = .all
        } else {
            p = profile(entries: [MonitorEntry(displayUUID: b.uuid, displayName: b.name, form: .fullScreen, isPrimary: true),
                                  MonitorEntry(displayUUID: e.uuid, displayName: e.name, form: .fullScreen)])
        }
        p.performance.udpTransport = !extra.contains("tcp")
        if extra.contains("h264") { p.display.largeDesktopPolicy = .preferH264 }
        let seconds = extra.compactMap { $0.hasPrefix("seconds=") ? Double($0.dropFirst(8)) : nil }.first ?? 5
        guard let c = SessionWindowController(request: SessionRequest(profile: p, password: ProcessInfo.processInfo.environment["NARU_PASS"] ?? "bench", newWindow: true)) else { return }
        controllers.append(c)
        if let screen = DisplayArrangement.screen(for: b.displayID) {
            let v = screen.visibleFrame
            c.window?.setFrame(NSRect(x: v.midX - 300, y: v.midY - 200, width: 600, height: 400), display: false)
        }
        c.start()
        dim(c)
        check(await waitConnected(c), "connected")
        dim(c)
        check(await waitHonoured(c, 12), "honoured \(c.serverLayout.map { "\($0.desktopWidth)x\($0.desktopHeight) n=\($0.monitors.count)" } ?? "-") planned \(c.plannedLayout.map { "\($0.desktopWidth)x\($0.desktopHeight) n=\($0.monitors.count)" } ?? "-")")
        dim(c)
        for w in c.sessionWindows { log("window \(w.frame) on \(w.screen?.localizedName ?? "?") borderless=\(!w.styleMask.contains(.titled))") }
        log("layout: \(c.renderer.desktopLayoutDescription()); h264Session=\(c.h264SessionForTest); display-mode reconnects \(c.modeSwitchCountForTest); notices \(c.noticesForTest)")
        // per second: presented fps per view (in window order) and frames decoded
        var last = c.renderer.stats.snapshot()
        for i in 0..<Int(seconds) {
            let views = c.allViews
            let before = views.map(\.presentedCount)
            await sleep(1)
            let st = c.renderer.stats.snapshot()
            log("second \(i + 1): presented " + zip(views, before).map { "\($0.presentedCount - $1)" }.joined(separator: " / ")
                + " fps, remote updates \(st.remoteUpdates - last.remoteUpdates), uploaded \(String(format: "%.1f", Double(st.uploadedPixels - last.uploadedPixels) / 1e6)) Mpx")
            last = st
        }
        c.toggleHUD(); await sleep(1.2)
        for row in c.hudModelRowsForTest() where !row.hasPrefix("Server") && !row.hasPrefix("User") { log("HUD " + row) }
        check(c.phase == .connected, "still connected after \(seconds) s (phase \(c.phase))")
        await close(c)
        check(SessionManager.liveEngineSessions == 0, "closed, live engines 0")
    }

    func h264() async {
        // single window on the built-in, `.nativeResolution`: widening it beyond 4096 px (2050 pt
        // at 2x) crosses the H.264 envelope → one quiet reconnect at the new size; back to a small
        // window → one more after the settle delay. Client-side decision (the local server's
        // codec does not matter). A wide, short, dimmed window at the bottom of the built-in.
        guard let b = builtin, let screen = DisplayArrangement.screen(for: b.displayID) else { return }
        var p = profile(entries: [])
        p.display.monitorMode = .single
        let c = open(p)!
        let v = screen.visibleFrame
        c.window?.setFrame(NSRect(x: v.maxX - 700, y: v.minY + 10, width: 640, height: 420), display: true)
        check(await waitConnected(c), "connected, h264Session=\(c.h264SessionForTest)")
        await sleep(2.5)
        let n0 = c.modeSwitchCountForTest
        var phases: [String] = []
        let wide = NSRect(x: v.minX, y: v.minY + 10, width: v.width, height: 300)
        c.window?.setFrame(wide, display: true)
        let wantW = Int(c.desktopView.bounds.width * 2) & ~1
        let switched = await until(6) { c.modeSwitchCountForTest == n0 + 1 }
        let sized = await until(8) { phases.append("\(c.phase)"); return c.phase == .connected && c.renderer.stats.snapshot().remoteWidth == wantW }
        check(switched && sized,
              "wider than 4096 px → one display-mode reconnect, desktop \(c.renderer.stats.snapshot().remoteWidth)x\(c.renderer.stats.snapshot().remoteHeight) (want width \(wantW), not capped), h264Session=\(c.h264SessionForTest), overlay \(c.overlayStateForTest)")
        await sleep(3.2) // modeSwitchMinInterval
        c.window?.setFrame(NSRect(x: v.maxX - 700, y: v.minY + 10, width: 640, height: 420), display: true)
        let t = now()
        check(await until(8) { c.modeSwitchCountForTest == n0 + 2 }, String(format: "small again → reconnect after %.1f s (settle ≥ 1 s), h264Session=%@", now() - t, "\(c.h264SessionForTest)"))
        check(await until(8) { phases.append("\(c.phase)"); return c.phase == .connected }, "connected again")
        check(!phases.contains("reconnecting") && !phases.contains("connecting"), "phase stayed connected (no overlay): \(Set(phases))")
        await close(c)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let driver = Driver()
    app.delegate = driver
    withExtendedLifetime(driver) { app.run() }
}
