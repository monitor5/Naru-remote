// naru-probe — headless connection tester for the NaruEngine bridge.
//
//   naru-probe [--user U] [--password P] [--domain D] [--size WxH] [--seconds N]
//              [--png out.png] [--trust] [--log N] [--resize WxH] [--input]
//              [--no-stats] [--cycles N] [--stats-hammer] [--hammer-all] [--suppress-at S]
//              -- <FreeRDP options, e.g. /v:host:3389 /gfx:AVC444>
//
// Connects, reports state changes and frame statistics, optionally saves the final
// framebuffer as PNG, then disconnects. Exit code 0 only if frames were received.
// While connected, prints one engine-statistics line (naru_session_get_stats) per second
// and the last snapshot in the summary (--no-stats turns that off).
// --cycles N: N connect / run --seconds / disconnect / free cycles (fresh session each).
// --carry-held: with --cycles, each session hands what the server was told is held to the next
// one (naru_session_copy_held_input / naru_session_inherit_held_input, as the app's quiet
// reconnect does); the --key-at / --button-at / --moves-at input runs in the first cycle only.
// --stats-hammer: a second thread calls naru_session_get_stats in a tight loop for the
// whole lifetime of each session (stress / TSan test).
// --hammer-all: the hammer thread also toggles output suppression, sends mouse / key / Pause
// input and resize requests, all through the thread-safe public API (TSan test).
// --suppress-at S: suppress output S seconds after start (and resume 2 s later), to see
// frames stop and restart.
//
// Multi-monitor (naru_monitors.c; docs/handoff/multimon.md):
//   --monitors SPEC          initial layout (naru_session_set_monitors). SPEC = monitors joined
//                            by ';', each WxH@X,Y with '*' after it for the primary and an
//                            optional ':scale' (desktop scale %, device scale follows), e.g.
//                            "3024x1964@0,0*:200;1920x1080@-1920,0:100"
//   --layout-at T SPEC       at T seconds: naru_session_set_monitor_layout(SPEC) (repeatable)
//   --png-at T FILE          at T seconds: write the framebuffer to FILE (repeatable)
//   --check-at T             at T seconds: check the test-bench multi-monitor pattern
//                            (SHADOW_PATTERN_MULTIMON=1) against the newest monitor report
//   --mouse-at T X Y         at T seconds: pointer move to framebuffer (X,Y); 1 s later the
//                            pattern's pointer row and sprite are checked
//   --run-at T "command"     at T seconds: Win+R, type the command (needs /kbd:unicode:on), Enter
//   --flood-at T N           at T seconds: N layouts in a tight loop (alternating the last
//                            --layout-at SPEC with the initial one), to see coalescing
// Every monitor report is printed ("monitors: …"); the exit code is also 1 when a check failed.
//
// Baseline (scripts/bench/baseline, docs/refactor/baseline.md):
//   --frame-log FILE         one arrival time per frame (seconds since start) written at the end
//   --input-lat FILE         from 2 s after connect until the end, every 50-100 ms one key
//                            (scancode 0x76, F24) down+up; the uptime (CLOCK_UPTIME_RAW, ns) of
//                            each send goes to FILE. scripts/bench/baseline/wlog.dylib records
//                            the socket writes on the same clock (input -> wire latency).

import CoreGraphics
import Foundation
import ImageIO
import NaruEngine
import UniformTypeIdentifiers

final class Probe {
    var session: OpaquePointer?
    let lock = NSLock()

    // framebuffer as announced by desktop_resized (valid while connected)
    var pixels: UnsafePointer<UInt8>?
    var width = 0
    var height = 0
    var stride = 0
    var snapshot: [UInt8] = []

    var frames = 0
    var dirtyPixels = 0
    var resizes = 0
    var firstFrameAt: Date?
    /// Arrival gap between consecutive frames (baseline: regularity and the longest freeze).
    var frameGapsMs: [Float] = []
    /// Arrival time of every frame, seconds since `started` (--frame-log; scripts/bench/baseline).
    var frameTimes: [Double] = []
    var lastFrameAt: Date?
    var states: [String] = []
    var disconnectReason = ""
    var done = DispatchSemaphore(value: 0)
    var connected = DispatchSemaphore(value: 0)
    var framesSinceResize = 0
    var sentBeforeLayout: UInt32 = 0 // report.layouts_sent before the last --layout-at
    var layoutPending = false
    var dirtySinceResize = 0
    var trust = false
    var password = ""
    var pointerUpdates = 0
    var awaitFirstFrame = false // liveness tests: log the first frame after each connect
    var lastStats: naru_stats?
    let started = Date()

    func log(_ s: String) {
        let t = String(format: "%6.3f", Date().timeIntervalSince(started))
        FileHandle.standardError.write("[\(t)] \(s)\n".data(using: .utf8)!)
    }
}

func box(_ user: UnsafeMutableRawPointer?) -> Probe {
    Unmanaged<Probe>.fromOpaque(user!).takeUnretainedValue()
}

func str(_ p: UnsafePointer<CChar>?) -> String { p.map { String(cString: $0) } ?? "" }

var argsIter = CommandLine.arguments.dropFirst().makeIterator()
var user: String?
var password: String?
var domain: String?
var size = (1280, 720)
var resizeTo: (Int, Int)?
var seconds = 5.0
var pngPath: String?
var logLevel = 2
var sendInput = false
var showStats = true
var cycles = 1
var hammer = false
var hammerAll = false
var suppressAt: Double?
var trustCert = false
var inputLatPath: String? // --input-lat FILE (see the header)
var frameLogPath: String? // --frame-log FILE: one arrival time per frame (s since start), for scripts/bench
// liveness (docs/handoff/liveness.md): one liveness line per second in every state, and
// network / sleep events injected at times counted from the start (simulated NWPathMonitor)
var showLiveness = false
var netEvents: [(Double, naru_net_event)] = []
// input safety tests (liveness.md): timed input from the start, local test servers only
enum InputAction { case key(UInt32, Bool), button(Bool), moves(Int) }
var inputEvents: [(Double, InputAction)] = []
var carryHeld = false
var carriedHeld: OpaquePointer? // naru_held_input from the previous cycle (--carry-held)
var rdpArgs: [String] = []
var probe = Probe()

func parseSize(_ s: String) -> (Int, Int)? {
    let p = s.lowercased().split(separator: "x").compactMap { Int($0) }
    return p.count == 2 ? (p[0], p[1]) : nil
}

// ---- multi-monitor options ------------------------------------------------------------

func parseMonitors(_ spec: String) -> [naru_monitor]? {
    var out: [naru_monitor] = []
    for part in spec.split(separator: ";") {
        var s = String(part)
        var scale: UInt32 = 100
        if let c = s.firstIndex(of: ":") {
            scale = UInt32(s[s.index(after: c)...]) ?? 100
            s = String(s[..<c])
        }
        let primary = s.hasSuffix("*")
        if primary { s.removeLast() }
        let at = s.split(separator: "@")
        guard at.count == 2, let size = parseSize(String(at[0])) else { return nil }
        let xy = at[1].split(separator: ",").compactMap { Int32($0) }
        guard xy.count == 2 else { return nil }
        var m = naru_monitor()
        m.left = xy[0]; m.top = xy[1]
        m.width = UInt32(size.0); m.height = UInt32(size.1)
        m.flags = primary ? NARU_MONITOR_PRIMARY : 0
        m.desktop_scale = scale
        m.device_scale = scale >= 200 ? 180 : (scale >= 140 ? 140 : 100)
        // physical size as a 2x Retina / 1x desktop panel would report it (~110 / ~96 dpi)
        let dpi = scale >= 200 ? 220.0 : 96.0
        m.physical_width_mm = UInt32(Double(size.0) / dpi * 25.4)
        m.physical_height_mm = UInt32(Double(size.1) / dpi * 25.4)
        out.append(m)
    }
    return out.isEmpty ? nil : out
}

func describe(_ m: naru_monitor) -> String {
    "\((m.flags & NARU_MONITOR_PRIMARY) != 0 ? "*" : "")\(m.width)x\(m.height)@\(m.left),\(m.top)"
        + (m.desktop_scale > 0 ? ":\(m.desktop_scale)" : "")
}

func monitorList<T>(_ tuple: T, _ count: UInt32) -> [naru_monitor] {
    withUnsafeBytes(of: tuple) { raw in Array(raw.bindMemory(to: naru_monitor.self).prefix(Int(count))) }
}

func verdictName(_ v: naru_monitor_verdict) -> String {
    switch v {
    case NARU_VERDICT_HONOURED: return "HONOURED"
    case NARU_VERDICT_SINGLE: return "SINGLE"
    case NARU_VERDICT_MISMATCH: return "MISMATCH"
    default: return "pending"
    }
}

func sourceName(_ s: naru_monitors_source) -> String {
    switch s {
    case NARU_MONITORS_FROM_RESET_GRAPHICS: return "ResetGraphics"
    case NARU_MONITORS_FROM_LAYOUT_PDU: return "MonitorLayoutPDU"
    case NARU_MONITORS_FROM_REQUEST: return "request"
    case NARU_MONITORS_FROM_DESKTOP: return "desktop"
    default: return "none"
    }
}

func reportLine(_ r: naru_monitor_report) -> String {
    let shown = monitorList(r.monitors, r.count).map(describe).joined(separator: " ")
    let sent = monitorList(r.sent, r.sent_count).map(describe).joined(separator: " ")
    let rg = monitorList(r.reset_graphics, r.reset_graphics_count).map(describe).joined(separator: " ")
    let pdu = monitorList(r.layout_pdu, r.layout_pdu_count).map(describe).joined(separator: " ")
    return "#\(r.generation) desktop \(r.desktop_width)x\(r.desktop_height) origin (\(r.origin_x),\(r.origin_y))"
        + " verdict \(verdictName(r.verdict))\(r.awaiting_server ? " (awaiting server)" : "")"
        + " | shown[\(r.count)] from \(sourceName(r.source)): \(shown)"
        + " | sent[\(r.sent_count)/\(r.requested_count)]: \(sent)"
        + " | RG[\(r.reset_graphics_count)]: \(rg) | PDU[\(r.layout_pdu_count)]: \(pdu)"
        + " | sent \(r.layouts_sent) coalesced \(r.layouts_coalesced) truncated \(r.layouts_truncated)"
}

enum TimedAction {
    case layout([naru_monitor], String)
    case png(String)
    case check
    case mouse(Int32, Int32)
    case checkPointer(Int32, Int32)
    case run(String)
    case flood(Int)
}

var initialMonitors: [naru_monitor]?
var initialSpec = ""
var lastLayoutSpec = ""
var timeline: [(Double, TimedAction)] = []
var checkFailures = 0

/// The test bench's multi-monitor pattern (patches/testbench/0003): monitor i (order of the
/// sent layout) is filled with colour i, framed white, and carries code rows G/H/I at
/// monitor-local (16, 288/304/320), cells 16 px, msb first.
let mmColors: [(UInt8, UInt8, UInt8)] = [(180, 40, 40), (40, 160, 60), (40, 70, 190), (200, 120, 30),
                                         (130, 50, 170), (30, 150, 150), (140, 140, 40), (200, 80, 140)]

func pixel(_ snap: [UInt8], _ stride: Int, _ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
    let o = y * stride + x * 4
    return (snap[o + 2], snap[o + 1], snap[o])  // BGRX -> RGB
}

func near(_ a: (UInt8, UInt8, UInt8), _ b: (UInt8, UInt8, UInt8), _ tol: Int = 24) -> Bool {
    abs(Int(a.0) - Int(b.0)) <= tol && abs(Int(a.1) - Int(b.1)) <= tol && abs(Int(a.2) - Int(b.2)) <= tol
}

func codeRow(_ snap: [UInt8], _ stride: Int, _ w: Int, _ h: Int, x: Int, y: Int) -> UInt32? {
    var v: UInt32 = 0
    for bit in 0..<32 {
        let px = x + bit * 16 + 8, py = y + 8
        guard px < w, py < h else { return nil }
        let p = pixel(snap, stride, px, py)
        let lum = (Int(p.0) + Int(p.1) + Int(p.2)) / 3
        if lum > 200 { v |= 1 << (31 - bit) } else if lum > 60 { return nil }
    }
    return v
}

/// Wait (up to 8 s) until the whole framebuffer was painted since the last desktop change.
func waitForFullFrame(_ p: Probe) {
    let until = Date().addingTimeInterval(8)
    while Date() < until {
        p.lock.lock()
        let full = p.width > 0 && p.dirtySinceResize >= p.width * p.height && p.framesSinceResize >= 2
        p.lock.unlock()
        if full { return }
        usleep(50_000)
    }
    p.log("warning: no complete frame within 8 s")
}

func checkPattern(_ p: Probe, _ session: OpaquePointer) {
    // the server's answer to the last layout first (≤ 5 s), then a complete repaint
    let until = Date().addingTimeInterval(5)
    var r0 = naru_monitor_report()
    while Date() < until {
        if naru_session_get_monitor_report(session, &r0), !p.layoutPending || r0.layouts_sent > p.sentBeforeLayout,
           !r0.awaiting_server { break }
        usleep(50_000)
    }
    waitForFullFrame(p)
    var r = naru_monitor_report()
    guard naru_session_get_monitor_report(session, &r) else {
        p.log("check: no monitor report"); checkFailures += 1; return
    }
    p.lock.lock(); defer { p.lock.unlock() }
    let snap = p.snapshot, stride = p.stride, w = p.width, h = p.height
    guard !snap.isEmpty, w == Int(r.desktop_width), h == Int(r.desktop_height) else {
        p.log("check: framebuffer \(w)x\(h) does not match the report"); checkFailures += 1; return
    }
    let sent = monitorList(r.sent, r.sent_count)
    if r.awaiting_server { p.log("check: the server did not answer the last layout (no desktop change) — checking the picture anyway") }
    if r.sent_count == 1 {
        let ok = r.verdict == NARU_VERDICT_HONOURED
        p.log("check: single monitor (plain pattern) \(r.desktop_width)x\(r.desktop_height) verdict \(verdictName(r.verdict)) → \(ok ? "OK" : "FAIL")")
        if !ok { checkFailures += 1 }
        return
    }
    var ok = 0
    for m in monitorList(r.monitors, r.count) {
        let fx = Int(m.left - r.origin_x), fy = Int(m.top - r.origin_y)
        let mw = Int(m.width), mh = Int(m.height)
        // which monitor of the sent layout is this (the server colours by that order)
        guard let idx = sent.firstIndex(where: { $0.left == m.left && $0.top == m.top && $0.width == m.width && $0.height == m.height }) else {
            p.log("check: \(describe(m)) is not a sent monitor"); checkFailures += 1; continue
        }
        let want = mmColors[idx % 8]
        // body colour at four inner points (clear of the frame, digit and code rows)
        let pts = [(fx + mw / 8, fy + mh * 7 / 8), (fx + mw * 7 / 8, fy + mh * 7 / 8),
                   (fx + mw * 7 / 8, fy + mh / 8 + 40), (fx + mw / 8, fy + mh / 2)]
        let bodyOK = pts.allSatisfy { near(pixel(snap, stride, $0.0, $0.1), want) }
        // the white frame exactly on the monitor's edges, and the colour just inside it
        // (the global code rows, patches and bar live in framebuffer (0,0)-(1024,256): skipped)
        let edgePts: [(Int, Int, (UInt8, UInt8, UInt8))] = [
            (fx, fy + mh / 2, (255, 255, 255)), (fx + mw - 1, fy + mh / 2, (255, 255, 255)),
            (fx + mw * 2 / 3, fy, (255, 255, 255)), (fx + mw * 2 / 3, fy + mh - 1, (255, 255, 255)),
            (fx + 6, fy + mh * 3 / 4, want), (fx + mw - 7, fy + mh * 3 / 4, want)]
        let edgeOK = edgePts.allSatisfy { ($0.0 < 1024 && $0.1 < 256) || near(pixel(snap, stride, $0.0, $0.1), $0.2) }
        let g = codeRow(snap, stride, w, h, x: fx + 16, y: fy + 288)
        let hh = codeRow(snap, stride, w, h, x: fx + 16, y: fy + 304)
        let ii = codeRow(snap, stride, w, h, x: fx + 16, y: fy + 320)
        let primary = (m.flags & NARU_MONITOR_PRIMARY) != 0
        let wantG = 0x4D4D_0000 | UInt32(idx) << 8 | (primary ? 0x80 : 0) | r.sent_count
        let wantH = m.width << 16 | m.height
        let wantI = UInt32(Int(m.left) + 32768) << 16 | UInt32(Int(m.top) + 32768)
        let codesOK = g == wantG && hh == wantH && ii == wantI
        let line = "check \(describe(m)) fb (\(fx),\(fy)) colour#\(idx) body=\(bodyOK) edges=\(edgeOK) codes=\(codesOK)"
            + (codesOK ? "" : String(format: " (G %08x/%08x H %08x/%08x I %08x/%08x)", g ?? 0, wantG, hh ?? 0, wantH, ii ?? 0, wantI))
        p.log(line)
        if bodyOK && edgeOK && codesOK { ok += 1 } else { checkFailures += 1 }
    }
    // dead area (bounding box not covered by a monitor) is the dark fill
    p.log("check: \(ok)/\(r.count) monitors correct, verdict \(verdictName(r.verdict))")
}

func checkPointer(_ p: Probe, _ x: Int32, _ y: Int32) {
    // the pattern shows the position the server received with its next frame: poll up to 3 s
    let want0 = UInt32(truncatingIfNeeded: x) << 16 | UInt32(truncatingIfNeeded: y) & 0xFFFF
    let until = Date().addingTimeInterval(3)
    while Date() < until {
        p.lock.lock()
        let seen = p.snapshot.isEmpty ? nil : codeRow(p.snapshot, p.stride, p.width, p.height, x: 0, y: 48)
        p.lock.unlock()
        if seen == want0 { break }
        usleep(50_000)
    }
    usleep(200_000) // one more frame for the sprite
    p.lock.lock(); defer { p.lock.unlock() }
    let snap = p.snapshot, stride = p.stride
    guard !snap.isEmpty else { p.log("pointer check: no frame"); checkFailures += 1; return }
    let d = codeRow(snap, stride, p.width, p.height, x: 0, y: 48)
    let want = UInt32(truncatingIfNeeded: x) << 16 | UInt32(truncatingIfNeeded: y) & 0xFFFF
    let sprite = Int(y) >= 192 && Int(x) + 12 < p.width && Int(y) + 12 < p.height
        ? near(pixel(snap, stride, Int(x) + 12, Int(y) + 12), (255, 0, 255)) : true
    let ok = d == want && sprite
    p.log(String(format: "pointer check (%d,%d): server saw %08x (want %08x), sprite %@ → %@",
                 x, y, d ?? 0, want, sprite ? "there" : "MISSING", ok ? "OK" : "FAIL"))
    if !ok { checkFailures += 1 }
}

func savePNG(_ p: Probe, _ path: String) {
    waitForFullFrame(p)
    p.lock.lock(); defer { p.lock.unlock() }
    guard !p.snapshot.isEmpty, p.width > 0 else { print("no frame for \(path)"); return }
    var data = p.snapshot
    for i in stride(from: 3, to: data.count, by: 4) { data[i] = 255 }
    let provider = CGDataProvider(data: Data(data) as CFData)!
    let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    if let image = CGImage(
        width: p.width, height: p.height, bitsPerComponent: 8, bitsPerPixel: 32,
        bytesPerRow: p.stride, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info,
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
        let dest = CGImageDestinationCreateWithURL(
            URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)
    {
        CGImageDestinationAddImage(dest, image, nil)
        p.log(CGImageDestinationFinalize(dest) ? "wrote \(path) (\(p.width)x\(p.height))" : "failed to write \(path)")
    }
}

func runCommand(_ session: OpaquePointer, _ command: String) {
    // Win+R (scancodes: left Win 0x15B, R 0x13), then the text as Unicode, then Enter
    naru_send_scancode(session, 0x15B, true, false)
    naru_send_scancode(session, 0x13, true, false)
    naru_send_scancode(session, 0x13, false, false)
    naru_send_scancode(session, 0x15B, false, false)
    usleep(1_200_000)
    for unit in command.utf16 {
        naru_send_unicode(session, unit, true)
        naru_send_unicode(session, unit, false)
    }
    usleep(300_000)
    naru_send_scancode(session, 0x1C, true, false)
    naru_send_scancode(session, 0x1C, false, false)
}

func applyLayout(_ session: OpaquePointer, _ mons: [naru_monitor], _ spec: String) {
    let st = mons.withUnsafeBufferPointer { naru_session_set_monitor_layout(session, $0.baseAddress, UInt32($0.count)) }
    probe.log("layout \(spec): \(String(cString: naru_layout_status_string(st)))")
}

while let a = argsIter.next() {
    switch a {
    case "--user": user = argsIter.next()
    case "--password": password = argsIter.next()
    case "--domain": domain = argsIter.next()
    case "--size": size = parseSize(argsIter.next() ?? "") ?? size
    case "--resize": resizeTo = parseSize(argsIter.next() ?? "")
    case "--seconds": seconds = Double(argsIter.next() ?? "") ?? seconds
    case "--png": pngPath = argsIter.next()
    case "--log": logLevel = Int(argsIter.next() ?? "") ?? logLevel
    case "--trust": trustCert = true
    case "--frame-log": frameLogPath = argsIter.next()
    case "--input-lat": inputLatPath = argsIter.next()
    case "--input": sendInput = true
    case "--no-stats": showStats = false
    case "--cycles": cycles = max(1, Int(argsIter.next() ?? "") ?? 1)
    case "--carry-held": carryHeld = true
    case "--stats-hammer": hammer = true
    case "--hammer-all": hammer = true; hammerAll = true
    case "--suppress-at": suppressAt = Double(argsIter.next() ?? "")
    case "--liveness": showLiveness = true
    case "--key-at":
        let t = Double(argsIter.next() ?? "") ?? 0
        let code = UInt32(argsIter.next() ?? "", radix: 16) ?? 0x1E
        inputEvents.append((t, .key(code, (argsIter.next() ?? "down") == "down")))
    case "--button-at":
        let t = Double(argsIter.next() ?? "") ?? 0
        inputEvents.append((t, .button((argsIter.next() ?? "down") == "down")))
    case "--moves-at":
        let t = Double(argsIter.next() ?? "") ?? 0
        inputEvents.append((t, .moves(Int(argsIter.next() ?? "") ?? 1000)))
    case "--net-at":
        let t = Double(argsIter.next() ?? "") ?? 0
        let ev: naru_net_event
        switch argsIter.next() ?? "" {
        case "up": ev = NARU_NET_PATH_UP
        case "down": ev = NARU_NET_PATH_DOWN
        case "changed": ev = NARU_NET_PATH_CHANGED
        case "sleep": ev = NARU_NET_WILL_SLEEP
        case "wake": ev = NARU_NET_DID_WAKE
        default: print("bad --net-at event (up|down|changed|sleep|wake)"); exit(2)
        }
        netEvents.append((t, ev))
    case "--monitors":
        initialSpec = argsIter.next() ?? ""
        initialMonitors = parseMonitors(initialSpec)
        if initialMonitors == nil { print("bad --monitors \(initialSpec)"); exit(2) }
    case "--layout-at":
        let t = Double(argsIter.next() ?? "") ?? 0, spec = argsIter.next() ?? ""
        guard let m = parseMonitors(spec) else { print("bad --layout-at \(spec)"); exit(2) }
        lastLayoutSpec = spec
        timeline.append((t, .layout(m, spec)))
    case "--png-at":
        let t = Double(argsIter.next() ?? "") ?? 0
        timeline.append((t, .png(argsIter.next() ?? "out.png")))
    case "--check-at": timeline.append((Double(argsIter.next() ?? "") ?? 0, .check))
    case "--mouse-at":
        let t = Double(argsIter.next() ?? "") ?? 0
        let x = Int32(argsIter.next() ?? "") ?? 0, y = Int32(argsIter.next() ?? "") ?? 0
        timeline.append((t, .mouse(x, y)))
    case "--run-at":
        let t = Double(argsIter.next() ?? "") ?? 0
        timeline.append((t, .run(argsIter.next() ?? "")))
    case "--flood-at":
        let t = Double(argsIter.next() ?? "") ?? 0
        timeline.append((t, .flood(Int(argsIter.next() ?? "") ?? 100)))
    case "--":
        while let r = argsIter.next() { rdpArgs.append(r) }
    default:
        rdpArgs.append(a)
    }
}

if rdpArgs.isEmpty {
    print("naru-probe — FreeRDP \(String(cString: naru_freerdp_version()))")
    print("usage: naru-probe [--user U] [--password P] [--size WxH] [--seconds N] [--png f] [--trust] -- /v:host …")
    exit(2)
}

naru_set_log_level(Int32(logLevel))

var cb = naru_callbacks()
cb.user = Unmanaged.passUnretained(probe).toOpaque()
cb.state_changed = { user, state, info in
    let p = box(user)
    let name: String
    switch state {
    case NARU_STATE_CONNECTING: name = "connecting"
    case NARU_STATE_CONNECTED: name = "connected"
    case NARU_STATE_RECONNECTING: name = "reconnecting"
    case NARU_STATE_DISCONNECTED: name = "disconnected"
    default: name = "idle"
    }
    p.states.append(name)
    if let info = info?.pointee, state == NARU_STATE_DISCONNECTED {
        p.disconnectReason =
            "error=0x\(String(info.error_code, radix: 16)) \(str(info.error_name)) \(str(info.error_text)) | info=0x\(String(info.error_info, radix: 16)) \(str(info.info_text)) | byUser=\(info.by_user)"
        p.log("state: \(name) — \(p.disconnectReason)")
        p.lock.lock()
        p.pixels = nil
        p.lock.unlock()
        p.done.signal()
    } else {
        p.log("state: \(name)")
        if state == NARU_STATE_CONNECTED {
            p.lock.lock(); p.awaitFirstFrame = true; p.lock.unlock()
            p.connected.signal()
        }
    }
}
cb.desktop_resized = { user, pixels, w, h, stride in
    let p = box(user)
    p.lock.lock()
    p.pixels = pixels
    p.width = Int(w)
    p.height = Int(h)
    p.stride = Int(stride)
    p.resizes += 1
    p.framesSinceResize = 0
    p.dirtySinceResize = 0
    p.lock.unlock()
    p.log("desktop: \(w)x\(h) stride \(stride)")
}
cb.frame_updated = { user, rects, count in
    let p = box(user)
    p.lock.lock()
    p.frames += 1
    if p.awaitFirstFrame { p.awaitFirstFrame = false; p.log("frame: first after connect") }
    let now = Date()
    if p.firstFrameAt == nil { p.firstFrameAt = now }
    if let last = p.lastFrameAt { p.frameGapsMs.append(Float(now.timeIntervalSince(last) * 1000)) }
    p.lastFrameAt = now
    if frameLogPath != nil { p.frameTimes.append(now.timeIntervalSince(p.started)) }
    if let rects {
        for i in 0..<Int(count) {
            p.dirtyPixels += Int(rects[i].w) * Int(rects[i].h)
            p.dirtySinceResize += Int(rects[i].w) * Int(rects[i].h)
        }
    }
    p.framesSinceResize += 1
    // Keep a copy so a PNG can be written after disconnect.
    if let px = p.pixels, p.width > 0 {
        let n = p.stride * p.height
        if p.snapshot.count != n { p.snapshot = [UInt8](repeating: 0, count: n) }
        p.snapshot.withUnsafeMutableBytes { dst in
            if let rects {
                for i in 0..<Int(count) {
                    let r = rects[i]
                    for y in Int(r.y)..<Int(r.y + r.h) {
                        let off = y * p.stride + Int(r.x) * 4
                        memcpy(dst.baseAddress! + off, px + off, Int(r.w) * 4)
                    }
                }
            }
        }
    }
    p.lock.unlock()
}
cb.pointer_set = { user, _, _, _, _, _ in box(user).pointerUpdates += 1 }
cb.pointer_hidden = { _ in }
cb.pointer_default = { _ in }
cb.verify_certificate = { user, cert in
    let p = box(user)
    let c = cert!.pointee
    p.log("certificate: host=\(str(c.host)):\(c.port) cn=\(str(c.common_name)) fp=\(str(c.fingerprint)) changed=\(c.changed) → \(p.trust ? "trust once" : "reject")")
    return p.trust ? NARU_CERT_TRUST_ONCE : NARU_CERT_REJECT
}
cb.authenticate = { user, creds in
    let p = box(user)
    p.log("authenticate requested (kind \(creds!.pointee.kind.rawValue))")
    guard !p.password.isEmpty else { return false }
    withUnsafeMutablePointer(to: &creds!.pointee.password) {
        $0.withMemoryRebound(to: CChar.self, capacity: 512) { dst in
            _ = strlcpy(dst, p.password, 512)
        }
    }
    return true
}
cb.keyboard_indicators = { user, leds in box(user).log("keyboard leds: \(leds)") }
cb.status_message = { user, msg in box(user).log("status: \(str(msg))") }

// ---- engine statistics helpers -------------------------------------------------------

func cstr<T>(_ tuple: T) -> String {
    withUnsafeBytes(of: tuple) { raw in
        String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
    }
}

func statsLine(_ s: naru_stats) -> String {
    let hw = s.hardware_decode_known ? (s.hardware_decode ? "hw" : "sw") : "?"
    let caps = s.gfx_caps_version == 0 ? "-" : "0x" + String(s.gfx_caps_version, radix: 16)
    return "\(cstr(s.transport)) | gfx=\(s.graphics_pipeline ? "on" : "off") caps=\(caps) codec=\(cstr(s.graphics).isEmpty ? "-" : cstr(s.graphics)) dec=\(hw)"
        + " | \(s.desktop_width)x\(s.desktop_height)@\(s.desktop_scale)% | rtt=\(s.rtt_ms)ms bw=\(s.bandwidth_kbps)kbps"
        + " | in=\(s.bytes_in) out=\(s.bytes_out)" + (s.udp_bytes_known ? " udp-in=\(s.udp_bytes_in) udp-out=\(s.udp_bytes_out)" : "") + " frames=\(s.frames_decoded)"
        + " | sec=\(cstr(s.security)) | audio=\(cstr(s.audio).isEmpty ? "-" : cstr(s.audio)) | srv=\(cstr(s.server))"
        + " | fail=\(s.codec_failures) run=\(s.codec_failures_run) runmax=\(s.codec_failures_run_max)"
        + " lastfail=0x\(String(s.last_failed_codec, radix: 16)) gfxclosed=\(s.gfx_channel_closed) refresh=\(s.refresh_requests)"
        + String(format: " | fps=%.1f dec=%.2fms", s.fps, s.decode_ms)
        + " kbps in=\(s.in_kbps) out=\(s.out_kbps) gfx=\(s.graphics_kbps) gfxbytes=\(s.graphics_bytes)"
        + " tflags=0x\(String(s.transport_flags, radix: 16)) reconnects=\(s.reconnects)"
        + " | fack=\(s.frame_ack_policy)/\(s.frame_ack_mode) sw=\(s.frame_ack_switches) q=\(s.frame_queue_ms)ms"
        + " | inq=\(s.input_queue_len)/\(s.input_queue_max) wait=\(s.input_wait_max_ms)ms dropped=\(s.input_dropped) evicted=\(s.input_evicted) resyncs=\(s.input_resyncs)"
}

final class Hammer {
    let session: OpaquePointer
    var stop = DispatchSemaphore(value: 0)
    var finished = DispatchSemaphore(value: 0)
    var calls = 0
    var trueCalls = 0
    var running = true
    let flagLock = NSLock()
    init(_ s: OpaquePointer) { session = s }
    func start() {
        let t = Thread { [self] in
            var st = naru_stats()
            while true {
                flagLock.lock(); let r = running; flagLock.unlock()
                if !r { break }
                for _ in 0..<1000 {
                    if naru_session_get_stats(session, &st) { trueCalls += 1 }
                    calls += 1
                }
                if hammerAll {
                    let i = Int32(truncatingIfNeeded: calls / 1000)
                    naru_session_set_output_suppressed(session, i % 7 == 3)
                    naru_send_mouse_move(session, 100 + i % 300, 100 + i % 200)
                    if i % 50 == 0 {
                        naru_send_scancode(session, 0x2A, true, false)   // shift
                        naru_send_scancode(session, 0x2A, false, false)
                        naru_send_scancode(session, NARU_SCANCODE_PAUSE, true, false)
                        naru_send_scancode(session, NARU_SCANCODE_PAUSE, false, false)
                        naru_send_pause(session)
                        naru_send_unicode(session, 0x41, true)
                        naru_send_unicode(session, 0x41, false)
                        naru_send_mouse_wheel(session, 120, false, 10, 10)
                        naru_send_focus_in(session, 0)
                        _ = naru_session_can_resize(session)
                        _ = naru_session_resize(session, 1024, 768, 100, 100)
                        // multi-monitor API from another thread (TSan)
                        var mm = [naru_monitor](repeating: naru_monitor(), count: 2)
                        mm[0].width = 1024; mm[0].height = 768; mm[0].flags = NARU_MONITOR_PRIMARY
                        mm[1] = mm[0]; mm[1].flags = 0; mm[1].left = i % 2 == 0 ? 1024 : -1024
                        for k in 0..<2 { mm[k].desktop_scale = 100; mm[k].device_scale = 100 }
                        _ = naru_session_set_monitor_layout(session, &mm, 2)
                        var caps = naru_display_caps()
                        _ = naru_session_get_display_caps(session, &caps)
                        var rep = naru_monitor_report()
                        _ = naru_session_get_monitor_report(session, &rep)
                        _ = naru_session_state(session)
                    }
                    usleep(500)
                }
            }
            finished.signal()
        }
        t.start()
    }
    func join() {
        flagLock.lock(); running = false; flagLock.unlock()
        finished.wait()
    }
}

// ---- one session ----------------------------------------------------------------------

func runSession(_ probe: Probe, cycle: Int) -> Int {
probe.password = password ?? ""
probe.trust = trustCert
cb.user = Unmanaged.passUnretained(probe).toOpaque()
guard let session = naru_session_new(&cb) else {
    print("failed to create session")
    exit(1)
}
probe.session = session
if let held = carriedHeld {
    naru_session_inherit_held_input(session, held)
    naru_held_input_free(held)
    carriedHeld = nil
    probe.log("held input inherited from the previous session")
}

var errbuf = [CChar](repeating: 0, count: 256)
let cArgs = rdpArgs.map { strdup($0) }
let ok = cArgs.withUnsafeBufferPointer { buf -> Bool in
    buf.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buf.count) {
        naru_session_apply_args(session, Int32(buf.count), $0, &errbuf, errbuf.count)
    }
}
cArgs.forEach { free($0) }
guard ok else {
    print("bad arguments: \(String(cString: errbuf))")
    exit(2)
}
naru_session_set_credentials(session, user, domain, password)
naru_session_set_display(session, UInt32(size.0), UInt32(size.1), 100, 100)
if let mons = initialMonitors {
    let st = mons.withUnsafeBufferPointer { naru_session_set_monitors(session, $0.baseAddress, UInt32($0.count)) }
    probe.log("monitors \(initialSpec): \(String(cString: naru_layout_status_string(st)))")
    if st != NARU_LAYOUT_OK { exit(2) }
}
naru_session_set_monitor_callback(session, { user, report in
    guard let report else { return }
    box(user).log("monitors: " + reportLine(report.pointee))
}, Unmanaged.passUnretained(probe).toOpaque())

var hammerThread: Hammer?
if hammer {
    hammerThread = Hammer(session)
    hammerThread!.start()
}

probe.log(String(format: "epoch %.3f", probe.started.timeIntervalSince1970)) // liveness rig: event time origin
guard naru_session_connect(session) else {
    print("failed to start session")
    exit(1)
}

// One stats line per second while connected.
let statsTimer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "naru-probe.stats"))
statsTimer.schedule(deadline: .now() + 1, repeating: 1)
statsTimer.setEventHandler {
    var st = naru_stats()
    if naru_session_get_stats(session, &st) {
        probe.lock.lock()
        probe.lastStats = st
        probe.lock.unlock()
        if showStats { probe.log("stats: " + statsLine(st)) }
    }
}
statsTimer.resume()

func livenessLine(_ l: naru_liveness_info) -> String {
    let names = ["idle", "connecting", "ok", "quiet", "suspect", "dead", "waiting-network", "backoff"]
    let st = Int(l.state.rawValue) < names.count ? names[Int(l.state.rawValue)] : "?"
    return "liveness: \(st) rx_ago=\(l.last_rx_ms_ago) probe_rtt=\(l.probe_rtt_ms) tcp_rtt=\(l.tcp_rtt_ms) dead_after=\(l.dead_after_ms) unacked=\(l.unacked_ms) hb=\(l.heartbeat_period_s)s/\(l.heartbeats) probes=\(l.probes_answered)/\(l.probes_sent) answers=\(l.server_answers_probes) deaths=\(l.deaths) attempt=\(l.attempt) \(cstr(l.stage))+\(l.attempt_elapsed_ms)ms timeouts=\(l.attempt_timeouts) total=\(l.attempts_total) net=\(l.network) last_death=\(cstr(l.last_death))"
}
let livenessTimer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "naru-probe.liveness"))
livenessTimer.schedule(deadline: showLiveness ? .now() + 1 : .distantFuture, repeating: showLiveness ? .seconds(1) : .never)
if showLiveness {
    livenessTimer.setEventHandler {
        var l = naru_liveness_info()
        if naru_session_get_liveness(session, &l) { probe.log(livenessLine(l)) }
    }
}
// Always resumed: releasing a dispatch source that was never resumed traps (exit 133).
livenessTimer.resume()
// --input-lat: key bursts with their send times (input -> socket write latency, wlog.dylib)
var inputLatStop = false
var inputLatThread: Thread?
if let path = inputLatPath {
    let t = Thread {
        Thread.sleep(forTimeInterval: 2)
        var sends: [UInt64] = []
        while !inputLatStop {
            sends.append(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
            naru_send_scancode(session, 0x76, true, false)
            naru_send_scancode(session, 0x76, false, false)
            Thread.sleep(forTimeInterval: Double.random(in: 0.05...0.1))
        }
        try? (sends.map(String.init).joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }
    inputLatThread = t
    t.start()
}
for (t, a) in (carryHeld && cycle > 0 ? [] : inputEvents) {
    DispatchQueue.global().asyncAfter(deadline: .now() + t) {
        switch a {
        case .key(let code, let down):
            probe.log("input: key 0x\(String(code, radix: 16)) \(down ? "down" : "up")")
            naru_send_scancode(session, code, down, false)
        case .button(let down):
            probe.log("input: left button \(down ? "down" : "up")")
            naru_send_mouse_button(session, NARU_BUTTON_LEFT, down, 100, 100)
        case .moves(let n):
            // alternating with wheel steps so they do not all coalesce
            for i in 0..<n {
                naru_send_mouse_move(session, Int32(i % 1000), 200)
                naru_send_mouse_wheel(session, 120, false, Int32(i % 1000), 200)
            }
            probe.log("input: \(n) moves + wheel steps queued")
        }
    }
}
for (t, ev) in netEvents {
    DispatchQueue.global().asyncAfter(deadline: .now() + t) {
        probe.log("network event injected: \(ev.rawValue)")
        naru_session_network_event(session, ev)
    }
}

if let at = suppressAt {
    DispatchQueue.global().asyncAfter(deadline: .now() + at) {
        probe.log("output suppressed")
        naru_session_set_output_suppressed(session, true)
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            probe.log("output resumed")
            naru_session_set_output_suppressed(session, false)
        }
    }
}

// Timed multi-monitor actions, if any; otherwise the classic run below.
if !timeline.isEmpty {
    // times count from the CONNECTED state
    _ = probe.connected.wait(timeout: .now() + 20)
    let start = Date()
    var capsShown = false
    for (t, action) in timeline.sorted(by: { $0.0 < $1.0 }) {
        let wait = t - Date().timeIntervalSince(start)
        if wait > 0, probe.done.wait(timeout: .now() + wait) == .success { probe.done.signal(); break }
        if !capsShown {
            var caps = naru_display_caps()
            if naru_session_get_display_caps(session, &caps) {
                probe.log("display caps: MaxNumMonitors \(caps.max_monitors), MaxMonitorAreaFactorA \(caps.max_area_factor_a), B \(caps.max_area_factor_b)")
                capsShown = true
            }
        }
        switch action {
        case .layout(let m, let spec):
            // the next check / PNG waits for a complete repaint after this point (the test
            // bench repaints everything on every layout, even when the size stays)
            var before = naru_monitor_report()
            _ = naru_session_get_monitor_report(session, &before)
            probe.lock.lock(); probe.dirtySinceResize = 0; probe.framesSinceResize = 0
            probe.sentBeforeLayout = before.layouts_sent; probe.layoutPending = true; probe.lock.unlock()
            applyLayout(session, m, spec)
        case .png(let path): savePNG(probe, path)
        case .check: checkPattern(probe, session)
        case .mouse(let x, let y):
            naru_send_mouse_move(session, x, y)
            probe.log("pointer move to (\(x),\(y))")
            checkPointer(probe, x, y)
        case .checkPointer(let x, let y): checkPointer(probe, x, y)
        case .run(let cmd):
            runCommand(session, cmd)
            probe.log("ran a command (\(cmd.count) characters)")
        case .flood(let n):
            let a = parseMonitors(lastLayoutSpec) ?? [], b = initialMonitors ?? a
            for i in 0..<n {
                let m = i % 2 == 0 ? b : a
                _ = m.withUnsafeBufferPointer { naru_session_set_monitor_layout(session, $0.baseAddress, UInt32($0.count)) }
            }
            probe.log("flood: \(n) layouts queued, the last one = \(n % 2 == 0 ? lastLayoutSpec : initialSpec)")
        }
    }
    let rest = seconds - Date().timeIntervalSince(start)
    if probe.done.wait(timeout: .now() + max(0, rest)) == .timedOut {
        probe.log("time is up — disconnecting")
        naru_session_disconnect(session)
        _ = probe.done.wait(timeout: .now() + 10)
    }
} else {
// Let it run, optionally poke input and resize half way through.
let half = seconds / 2
if probe.done.wait(timeout: .now() + half) == .timedOut {
    if sendInput {
        for i in 0..<60 {
            naru_send_mouse_move(session, Int32(100 + i * 5), Int32(100 + i * 3))
            usleep(4000)
        }
        naru_send_mouse_button(session, NARU_BUTTON_LEFT, true, 400, 280)
        naru_send_mouse_button(session, NARU_BUTTON_LEFT, false, 400, 280)
        naru_send_mouse_wheel(session, -360, false, 400, 280)
        let a = naru_scancode_from_mac_keycode(0)  // kVK_ANSI_A
        naru_send_scancode(session, a, true, false)
        naru_send_scancode(session, a, false, false)
        naru_send_unicode(session, 0xD55C, true)  // 한
        naru_send_unicode(session, 0xD55C, false)
        probe.log("input sent (scancode for 'A' = 0x\(String(a, radix: 16)))")
    }
    if let r = resizeTo {
        let can = naru_session_can_resize(session)
        let sent = naru_session_resize(session, UInt32(r.0), UInt32(r.1), 100, 100)
        probe.log("resize to \(r.0)x\(r.1): canResize=\(can) sent=\(sent)")
    }
    if probe.done.wait(timeout: .now() + half) == .timedOut {
        probe.log("time is up — disconnecting")
        naru_session_disconnect(session)
        _ = probe.done.wait(timeout: .now() + 10)
    }
}
}
statsTimer.cancel()
inputLatStop = true
if inputLatThread != nil { Thread.sleep(forTimeInterval: 0.15) }
var finalReport = naru_monitor_report()
if naru_session_get_monitor_report(session, &finalReport) { print("final monitors: " + reportLine(finalReport)) }
if let h = hammerThread {
    h.join()
    probe.log("stats hammer: \(h.calls) calls, \(h.trueCalls) returned true")
}
if carryHeld {
    naru_session_disconnect(session)
    carriedHeld = naru_session_copy_held_input(session)
    probe.log("held input at close: \(carriedHeld == nil ? "none" : "carried to the next session")")
}
naru_session_free(session)

// Report.
probe.lock.lock()
let frames = probe.frames
let span = (probe.lastFrameAt ?? Date()).timeIntervalSince(probe.firstFrameAt ?? Date())
let fps = span > 0 ? Double(frames - 1) / span : 0
print("states: \(probe.states.joined(separator: " → "))")
print("desktop: \(probe.width)x\(probe.height)  resizes: \(probe.resizes)  pointer updates: \(probe.pointerUpdates)")
print(String(format: "frames: %d over %.2fs (%.1f fps), dirty pixels: %d", frames, span, fps, probe.dirtyPixels))
do {
    let g = probe.frameGapsMs.sorted()
    if !g.isEmpty {
        func q(_ f: Double) -> Float { g[min(g.count - 1, Int(Double(g.count) * f))] }
        print(String(format: "gaps: n=%d p50=%.1f p95=%.1f p99=%.1f max=%.0f ms over50=%d over100=%d over250=%d",
                     g.count, q(0.5), q(0.95), q(0.99), g.last!, g.filter { $0 > 50 }.count, g.filter { $0 > 100 }.count, g.filter { $0 > 250 }.count))
    }
}
print("disconnect: \(probe.disconnectReason)")
if let path = frameLogPath {
    let suffix = cycles > 1 ? ".\(cycle)" : ""
    let text = probe.frameTimes.map { String(format: "%.4f", $0) }.joined(separator: "\n") + "\n"
    try? text.write(toFile: path + suffix, atomically: true, encoding: .utf8)
}
if showStats {
    if let st = probe.lastStats {
        print("stats: " + statsLine(st))
    } else {
        print("stats: (no snapshot — never connected)")
    }
}

if let path = pngPath, !probe.snapshot.isEmpty, probe.width > 0 {
    // BGRX → opaque image.
    var data = probe.snapshot
    for i in stride(from: 3, to: data.count, by: 4) { data[i] = 255 }
    let provider = CGDataProvider(data: Data(data) as CFData)!
    let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    if let image = CGImage(
        width: probe.width, height: probe.height, bitsPerComponent: 8, bitsPerPixel: 32,
        bytesPerRow: probe.stride, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info,
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
        let dest = CGImageDestinationCreateWithURL(
            URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)
    {
        CGImageDestinationAddImage(dest, image, nil)
        print(CGImageDestinationFinalize(dest) ? "wrote \(path)" : "failed to write \(path)")
    }
}
probe.lock.unlock()
return frames
}

var allOK = true
for c in 0..<cycles {
    if cycles > 1 { print("---- cycle \(c + 1) of \(cycles)") }
    probe = Probe()
    let frames = runSession(probe, cycle: c)
    if frames == 0 { allOK = false }
}
if checkFailures > 0 { print("CHECK FAILURES: \(checkFailures)"); allOK = false }
// Leak check aid: threads still alive after every session was freed.
var threadList: thread_act_array_t?
var threadCount: mach_msg_type_number_t = 0
if task_threads(mach_task_self_, &threadList, &threadCount) == KERN_SUCCESS, let list = threadList {
    var named = 0
    for i in 0..<Int(threadCount) {
        var info = thread_extended_info_data_t()
        var n = mach_msg_type_number_t(MemoryLayout<thread_extended_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) {
                thread_info(list[i], thread_flavor_t(THREAD_EXTENDED_INFO), $0, &n)
            }
        }
        if kr == KERN_SUCCESS {
            let name = withUnsafeBytes(of: info.pth_name) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            if name == "naru.rdp" { named += 1 }
        }
        mach_port_deallocate(mach_task_self_, list[i])
    }
    vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(Int(threadCount) * MemoryLayout<thread_act_t>.size))
    print("threads at exit: \(threadCount) (naru.rdp: \(named))")
}
exit(allOK ? 0 : 1)
