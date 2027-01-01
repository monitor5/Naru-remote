// hs-client — the host setup runtime (HostSetupCore: runner, marker watcher, share, executor)
// on the real facade, against the local test server build/hostsetup-tests/server/hs-server.
// Driven by TAB-separated commands on stdin; prints "HS …" lines. Never point it at a real host.
//
//   hs-client --share-base DIR [--no-device-redirection] [--no-unicode-request] -- /v:127.0.0.1:PORT …
//
// Commands:
//   share | unshare | sharestate | unicode | latch | uacended | quit
//   run <0|1 elevated> <line>        executor .run (automatic path, manual fallback)
//   wait <marker> <seconds>          executor .waitForMarker
//   place <name> <text>              executor .placeFiles
//   focus <0|1>                      the "session window" has the focus
//   losefocus <n>                    lose the focus after the n-th character went out
//   cancelafter <seconds>            user presses Esc after that long
//   cycle <n>                        share/unshare n times, as fast as the engine allows
//   disconnect                       ends the session while whatever is shared stays shared

import Foundation
import NaruEngine
@testable import HostSetupCore

setvbuf(stdout, nil, _IOLBF, 0)
func out(_ s: String) { print("HS " + s); fflush(stdout) }

var shareBase = NSTemporaryDirectory()
var rdpArgs: [String] = []
var deviceRedirection = true
var requestUnicode = true
var ignoreInvalidDevices = true
var it = CommandLine.arguments.dropFirst().makeIterator()
while let a = it.next() {
    switch a {
    case "--share-base": shareBase = it.next() ?? shareBase
    case "--no-device-redirection": deviceRedirection = false
    case "--no-unicode-request": requestUnicode = false
    case "--no-ignore-invalid-devices": ignoreInvalidDevices = false
    case "--": while let r = it.next() { rdpArgs.append(r) }
    default: rdpArgs.append(a)
    }
}

/// Everything the protocol thread reports, moved to the main thread.
final class Box: @unchecked Sendable {
    var onState: ((naru_state) -> Void)?
    var onFrame: (() -> Void)?
}
let box = Box()

@MainActor
final class FacadeTarget: HostInputTarget {
    let h: OpaquePointer
    var isConnected = false
    var connectionGeneration = 0
    var firstFrameTime: TimeInterval?
    var hasFocus = true
    var loseFocusAfterChars: Int?
    private var charsSent = 0
    init(_ h: OpaquePointer) { self.h = h }
    var unicodeInputAvailable: Bool { naru_session_unicode_input(h) }
    func releaseHeldKeys() { out("RELEASE") }
    func send(_ events: [InjectionEvent]) {
        for e in events {
            switch e {
            case let .key(code, down): naru_send_scancode(h, code, down, false)
            case let .unicode(unit, down):
                naru_send_unicode(h, unit, down)
                if down { charsSent += 1 }
            }
        }
        if let n = loseFocusAfterChars, charsSent >= n { hasFocus = false; loseFocusAfterChars = nil; out("FOCUS-LOST after \(charsSent)") }
    }
}

var cb = naru_callbacks()
cb.user = Unmanaged.passUnretained(box).toOpaque()
cb.state_changed = { user, state, _ in
    let b = Unmanaged<Box>.fromOpaque(user!).takeUnretainedValue()
    DispatchQueue.main.async { b.onState?(state) }
}
cb.desktop_resized = { user, _, _, _, _ in
    // the first desktop counts as "drawn" for this harness when the server sends no frame
    let b = Unmanaged<Box>.fromOpaque(user!).takeUnretainedValue()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { b.onFrame?() }
}
cb.frame_updated = { user, _, _ in
    let b = Unmanaged<Box>.fromOpaque(user!).takeUnretainedValue()
    DispatchQueue.main.async { b.onFrame?() }
}
cb.pointer_set = { _, _, _, _, _, _ in }
cb.pointer_hidden = { _ in }
cb.pointer_default = { _ in }
cb.verify_certificate = { _, _ in NARU_CERT_TRUST_ONCE }
cb.authenticate = { _, _ in false }
cb.keyboard_indicators = { _, _ in }
cb.status_message = { _, _ in }

naru_set_log_level(Int32(ProcessInfo.processInfo.environment["HS_LOG"] ?? "1") ?? 1)
let h: OpaquePointer = naru_session_new(&cb) ?? { out("ERROR new"); exit(1) }()
var err = [CChar](repeating: 0, count: 256)
let cArgs = rdpArgs.map { strdup($0) }
let argsOK = cArgs.withUnsafeBufferPointer { buf -> Bool in
    buf.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buf.count) {
        naru_session_apply_args(h, Int32(buf.count), $0, &err, err.count)
    }
}
cArgs.forEach { free($0) }
guard argsOK else { out("ERROR args \(String(cString: err))"); exit(2) }
// What the app does at connect (RDPSession.start): rdpdr always loaded so the setup drive can be
// added on demand; Unicode input requested so the runner can type layout-independently.
if deviceRedirection { out("SET DeviceRedirection \(naru_session_set(h, "FreeRDP_DeviceRedirection", "TRUE"))") }
// An IRP for a device that was just removed (Windows still closing a handle) must not end the
// connection (upstream: rdpdr channel error -> disconnect -> auto-reconnect).
if ignoreInvalidDevices { out("SET IgnoreInvalidDevices \(naru_session_set(h, "FreeRDP_IgnoreInvalidDevices", "TRUE"))") }
if requestUnicode { out("SET UnicodeInput \(naru_session_set(h, "FreeRDP_UnicodeInput", "TRUE"))") }
naru_session_set_credentials(h, "tester", nil, "x")
naru_session_set_display(h, 800, 600, 100, 100)

@MainActor
final class Driver {
    let clock = MainQueueClock.shared
    let target: FacadeTarget
    let share: HostSetupShare
    let latch = InjectionLatch()
    let injector: RunDialogInjector
    let watcher: MarkerWatcher
    let exec: HostSetupExecutor
    var ready = false
    var queue: [[String]] = []
    var busy = false

    init() {
        target = FacadeTarget(h)
        share = HostSetupShare(sessionID: UUID(), baseDirectory: URL(fileURLWithPath: shareBase))
        try! share.prepare()
        injector = RunDialogInjector(target: target, clock: clock, latch: latch)
        watcher = MarkerWatcher(directory: share.directory, clock: clock)
        exec = HostSetupExecutor(share: share, injector: injector, watcher: watcher, lender: nil)
        out("SHAREDIR \(share.directory.path)")
    }

    func onState(_ state: naru_state) {
        switch state {
        case NARU_STATE_CONNECTED:
            target.isConnected = true
            target.connectionGeneration += 1
            target.firstFrameTime = nil
            out("STATE connected gen=\(target.connectionGeneration)")
        case NARU_STATE_RECONNECTING:
            target.isConnected = false
            out("STATE reconnecting")
        case NARU_STATE_DISCONNECTED:
            target.isConnected = false
            out("STATE disconnected")
        default: break
        }
    }

    func onFrame() {
        if target.isConnected, target.firstFrameTime == nil {
            target.firstFrameTime = clock.now
            if !ready { ready = true; out("READY") }
        }
    }

    func report(_ r: HostSetupReport) { out("REPORT \(r)") }

    func shareNow(_ done: @escaping (String) -> Void) {
        let st = naru_session_share_folder(h, HostSetupShare.driveName, share.directory.path, 0)
        guard st == NARU_SHARE_OK || st == NARU_SHARE_PENDING else { return done("status=\(st.rawValue)") }
        let start = clock.now
        func poll() {
            let s = naru_session_shared_folder_state(h, HostSetupShare.driveName)
            if s == NARU_SHARE_STATE_ANNOUNCED { return done("announced after \(String(format: "%.2f", clock.now - start)) s") }
            if s == NARU_SHARE_STATE_NONE { return done("dropped") }
            if clock.now - start > 8 { return done("timeout") }
            clock.after(0.02) { poll() }
        }
        poll()
    }

    func enqueue(_ p: [String]) { queue.append(p); pump() }

    func done() { out("DONE"); busy = false; DispatchQueue.main.async { MainActor.assumeIsolated { self.pump() } } }

    func pump() {
        guard !busy, !queue.isEmpty else { return }
        let p = queue.removeFirst()
        busy = true
        switch p.first ?? "" {
        case "share": shareNow { out("SHARE \($0)"); self.done() }
        case "unshare":
            let st = naru_session_unshare_folder(h, HostSetupShare.driveName, 3000)
            out("UNSHARE status=\(st.rawValue)"); done()
        case "sharestate":
            out("SHARESTATE \(naru_session_shared_folder_state(h, HostSetupShare.driveName).rawValue) channel=\(naru_session_device_channel_ready(h))"); done()
        case "unicode": out("UNICODE \(target.unicodeInputAvailable)"); done()
        case "latch": out("LATCH open=\(latch.isOpen) violations=\(latch.violations)"); done()
        case "uacended": exec.uacWaitEnded(); out("LATCH open=\(latch.isOpen)"); done()
        case "focus": target.hasFocus = p.count > 1 && p[1] == "1"; done()
        case "losefocus": target.loseFocusAfterChars = Int(p.count > 1 ? p[1] : "1"); done()
        case "cancelafter":
            let s = Double(p.count > 1 ? p[1] : "0") ?? 0
            clock.after(s) { self.injector.cancel(); out("CANCELLED") }
            done()
        case "place":
            exec.perform(.placeFiles([p[1]: Data((p.count > 2 ? p[2] : "").utf8)])) { self.report($0); self.done() }
        case "run":
            exec.perform(.run(line: p.count > 2 ? p[2] : "", elevated: p.count > 1 && p[1] == "1")) { self.report($0); self.done() }
        case "wait":
            exec.perform(.waitForMarker(name: p[1], seconds: Double(p.count > 2 ? p[2] : "20") ?? 20)) { self.report($0); self.done() }
        case "cycle":
            let n = Int(p.count > 1 ? p[1] : "1") ?? 1
            var i = 0
            var marks: [String] = []
            func step() {
                guard i < n else { out("CYCLE \(n) \(marks.joined(separator: " "))"); return done() }
                i += 1
                shareNow { r in
                    marks.append(r.hasPrefix("announced") ? "a" : "x(\(r))")
                    let st = naru_session_unshare_folder(h, HostSetupShare.driveName, 3000)
                    if st != NARU_SHARE_OK { marks.append("u\(st.rawValue)") }
                    step()
                }
            }
            step()
        case "disconnect":
            naru_session_disconnect(h); out("DISCONNECT-SENT"); done()
        case "quit":
            out("QUITTING")
            naru_session_disconnect(h)
            let dir = share
            DispatchQueue.global().async {
                naru_session_free(h)
                DispatchQueue.main.async {
                    out("SHARESTATE-AFTER-FREE \(naru_session_shared_folder_state(h, HostSetupShare.driveName).rawValue)")
                    dir.destroy()
                    out("BYE")
                    exit(0)
                }
            }
        default: out("ERROR unknown \(p)"); done()
        }
    }
}

let driver = MainActor.assumeIsolated { Driver() }
box.onState = { s in MainActor.assumeIsolated { driver.onState(s) } }
box.onFrame = { MainActor.assumeIsolated { driver.onFrame() } }
Thread.detachNewThread {
    while let line = readLine() {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        DispatchQueue.main.async { MainActor.assumeIsolated { driver.enqueue(parts) } }
    }
}
guard naru_session_connect(h) else { out("ERROR connect"); exit(1) }
RunLoop.main.run()
