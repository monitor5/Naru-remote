// On-screen checks for the host setup runtime and the idle-timer change (perf2.md), with real
// SessionWindowController windows against LOCAL test servers only. Never activates the app
// (accessory policy), small dimmed windows, everything closed on exit / watchdog.
//   HSTest timers PORT   (mm-server)  idle timers: running / minimised / restored / app inactive
//   HSTest panel PORT    (hs-server)  menu action → panel + NaruSetup drive; no focus → manual path,
//                                     nothing typed; panel closed → drive removed
import AppKit
import NaruCore
import NaruHostTuning
import NaruEngine
@testable import NaruRender
@testable import NaruSession

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let mode = args.count > 1 ? args[1] : "timers"
let port = args.count > 2 ? Int(args[2]) ?? 35330 : 35330
let t0 = ProcessInfo.processInfo.systemUptime
func now() -> Double { ProcessInfo.processInfo.systemUptime }
func log(_ s: String) { print(String(format: "[%6.2f] ", now() - t0) + s) }
let watchdog = Double(ProcessInfo.processInfo.environment["WATCHDOG"] ?? "90") ?? 90
Thread.detachNewThread { Thread.sleep(forTimeInterval: watchdog); print("WATCHDOG: exiting"); _exit(3) }
for sig in [SIGINT, SIGTERM, SIGHUP] { signal(sig) { _ in _exit(4) } }

@MainActor
final class App: NSObject, NSApplicationDelegate {
    var passes = 0, failures = 0
    var controllers: [SessionWindowController] = []

    func check(_ ok: Bool, _ what: String) {
        if ok { passes += 1 } else { failures += 1 }
        log((ok ? "PASS " : "FAIL ") + what)
    }
    func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    func until(_ timeout: Double, _ cond: () -> Bool) async -> Bool {
        let end = now() + timeout
        while now() < end { if cond() { return true }; await sleep(0.05) }
        return cond()
    }

    func profile(_ port: Int, adaptive: Bool) -> ConnectionProfile {
        var p = ConnectionProfile(name: "Naru hostsetup test", host: "127.0.0.1", port: port, username: "bench")
        p.security.certificatePolicy = .ignore
        p.redirection.audioOutput = .off
        p.redirection.clipboard = false
        p.display.sizing = .followWindow
        p.display.useRetinaResolution = true
        p.display.adaptiveRetina = adaptive
        p.performance.frameInterpolation = .off
        return p
    }

    func open(_ p: ConnectionProfile) -> SessionWindowController? {
        guard let c = SessionWindowController(request: SessionRequest(profile: p, password: "bench", newWindow: true)) else { return nil }
        controllers.append(c)
        c.start()
        for w in c.sessionWindows {
            w.alphaValue = 0.3
            w.setContentSize(NSSize(width: 480, height: 300))
            w.level = .floating
        }
        return c
    }

    func rate(_ t: [String: TimeInterval]) -> Double { t.values.reduce(0) { $0 + 1 / $1 } }
    func describe(_ c: SessionWindowController) -> String {
        let t = c.idleTimersForTest
        return t.keys.sorted().map { "\($0) \(t[$0]!)s" }.joined(separator: ", ") + String(format: " → %.2f wake-ups/s", rate(t))
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        naru_set_log_level(1)
        NSApp.setActivationPolicy(.accessory)
        UserDefaults.standard.set(99, forKey: ChromePreferences.hintCountKey)
        // never the real app-support folder
        let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HS_SCRATCH"] ?? NSTemporaryDirectory())
        HostSetupController.shareBaseDirectory = scratch.appendingPathComponent("onscreen-shares")
        HostSetupController.store = HostTuningStore(directory: scratch.appendingPathComponent("onscreen-store"))
        Task {
            defer {
                for c in controllers { c.shutdown() }
                SessionManager.waitForTeardown(timeout: 3)
                log("RESULT \(passes) passed, \(failures) failed")
                exit(failures == 0 ? 0 : 1)
            }
            switch mode {
            case "timers": await timers()
            case "panel": await panel()
            default: log("unknown mode")
            }
        }
    }

    func timers() async {
        guard let c = open(profile(port, adaptive: true)) else { return check(false, "window") }
        check(await until(15) { c.phase == .connected }, "connected")
        await sleep(1.5)
        let visible = c.idleTimersForTest
        log("visible, app not active: " + describe(c))
        check(visible["grade"] != nil && visible["adaptive"] != nil, "grade + adaptive timers run while visible")
        check(visible["clipboard"] == nil, "no clipboard poll while the app is not active (window not key)")
        c.window?.miniaturize(nil)
        check(await until(5) { c.idleTimersForTest.isEmpty }, "minimised: no idle timers (\(describe(c)))")
        log("minimised: " + describe(c))
        c.window?.deminiaturize(nil)
        check(await until(5) { c.idleTimersForTest["grade"] != nil && c.idleTimersForTest["adaptive"] != nil },
              "restored: grade + adaptive back (\(describe(c)))")
        log("restored: " + describe(c))
        // occlusion by another window of ours
        let cover = NSWindow(contentRect: c.window!.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        cover.level = .floating + 1
        cover.backgroundColor = .black
        cover.alphaValue = 1
        cover.setFrame(c.window!.frame.insetBy(dx: -40, dy: -40), display: true)
        cover.orderFrontRegardless()
        let occl = await until(5) { c.idleTimersForTest.isEmpty }
        log("covered: " + describe(c) + " (occlusion state visible: \(c.window!.occlusionState.contains(.visible)))")
        check(occl || c.window!.occlusionState.contains(.visible), "covered: timers stop when macOS reports the window occluded")
        cover.orderOut(nil)
        check(await until(5) { c.idleTimersForTest["grade"] != nil }, "uncovered: timers back")
        // app deactivation clears a running clipboard poll
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        check(c.idleTimersForTest["clipboard"] == nil, "didResignActive: clipboard poll off")
    }

    func panel() async {
        // stand-in for the optimizer's view (NaruLibraryUI is not linked here)
        HostTuningUI.makeView = { _ in NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 420)) }
        UserDefaults.standard.set(true, forKey: "NaruHostTuningPractice")
        let p = profile(port, adaptive: false)
        guard let c = open(p) else { return check(false, "window") }
        check(await until(15) { c.phase == .connected }, "connected")
        await sleep(1.5)
        let s = c.inputSession
        check(s?.sharedFolderState(name: HostTuning.shareName) == NARU_SHARE_STATE_NONE, "no setup drive before the flow")
        check(s?.unicodeInputAvailable == true, "unicode input negotiated")
        c.perform(.hevcSetup)
        let h = c.hostSetup
        check(h.runtime != nil, "menu action opened the flow")
        check(await until(5) { s?.sharedFolderState(name: HostTuning.shareName) == NARU_SHARE_STATE_ANNOUNCED },
              "Naru-Setup drive announced while the flow is open")
        h.runtime?.model.choose(.startAutomatic)
        // the app is not active, so the runner must not type: manual path, nothing sent
        check(await until(12) { h.runtime?.model.flow.manualLine != nil }, "no focus → manual path")
        log("runtime log: " + (h.runtime?.log.joined(separator: " | ") ?? "-"))
        log("run failure: \(h.runtime?.model.flow.runFailure ?? "-")")
        check(h.runtime?.injector.sentLog.isEmpty ?? true, "nothing typed without focus")
        h.runtime?.cancel()
        check(await until(5) { h.runtime == nil }, "flow closed")
        check(await until(5) { s?.sharedFolderState(name: HostTuning.shareName) == NARU_SHARE_STATE_NONE }, "drive removed after the flow")
        UserDefaults.standard.removeObject(forKey: "NaruHostTuningPractice")
    }
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { App() }
app.delegate = delegate
app.run()
