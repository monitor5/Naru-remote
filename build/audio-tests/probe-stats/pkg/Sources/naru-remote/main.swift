// naru-remote — keeps one headless session open and executes simple commands read from a
// FIFO, so a remote desktop can be driven step by step (key chords, text, screenshots,
// frame-rate measurement). Test tool for real-host verification; not part of the app.
//
//   NARU_PASS=… naru-remote --user U --fifo /path/cmd.fifo --log /path/out.log
//                           [--size WxH] -- /v:host [FreeRDP options…]
//
// Commands (one per line, written to the FIFO):
//   key win+r | key ctrl+shift+enter | key alt+y | key enter | key esc | key alt+f4 | key tab …
//   type <text>            typed as Unicode (layout independent)
//   png <path>             save the current framebuffer
//   fps <seconds>          count frames for N seconds, print frames/s per second and overall
//   stats                  print the engine statistics line
//   mouse <x> <y>          move the pointer
//   click <x> <y>          left click
//   wait <seconds>
//   quit

import CoreGraphics
import Foundation
import ImageIO
import NaruRDP
import UniformTypeIdentifiers

final class Remote {
    var session: OpaquePointer?
    let lock = NSLock()
    var pixels: UnsafePointer<UInt8>?
    var width = 0, height = 0, stride = 0
    var frames = 0
    var connected = false
    var ended = false
    var logHandle: FileHandle?
    let started = Date()

    func log(_ s: String) {
        let t = String(format: "%7.2f", Date().timeIntervalSince(started))
        let line = "[\(t)] \(s)\n"
        if let h = logHandle { h.write(line.data(using: .utf8)!) } else { FileHandle.standardError.write(line.data(using: .utf8)!) }
    }
}

func box(_ user: UnsafeMutableRawPointer?) -> Remote { Unmanaged<Remote>.fromOpaque(user!).takeUnretainedValue() }
func str(_ p: UnsafePointer<CChar>?) -> String { p.map { String(cString: $0) } ?? "" }

var it = CommandLine.arguments.dropFirst().makeIterator()
var user: String?
var fifoPath = ""
var logPath: String?
var size = (1920, 1080)
var rdpArgs: [String] = []
while let a = it.next() {
    switch a {
    case "--user": user = it.next()
    case "--fifo": fifoPath = it.next() ?? ""
    case "--log": logPath = it.next()
    case "--size":
        let p = (it.next() ?? "").lowercased().split(separator: "x").compactMap { Int($0) }
        if p.count == 2 { size = (p[0], p[1]) }
    case "--": while let r = it.next() { rdpArgs.append(r) }
    default: rdpArgs.append(a)
    }
}
guard !fifoPath.isEmpty, !rdpArgs.isEmpty else {
    print("usage: NARU_PASS=… naru-remote --user U --fifo F [--log L] [--size WxH] -- /v:host …")
    exit(2)
}
let password = ProcessInfo.processInfo.environment["NARU_PASS"]

let r = Remote()
if let lp = logPath {
    FileManager.default.createFile(atPath: lp, contents: nil)
    r.logHandle = FileHandle(forWritingAtPath: lp)
}
naru_set_log_level(Int32(ProcessInfo.processInfo.environment["NARU_LOG"] ?? "1") ?? 1)

var cb = naru_callbacks()
cb.user = Unmanaged.passUnretained(r).toOpaque()
cb.state_changed = { user, state, info in
    let r = box(user)
    switch state {
    case NARU_STATE_CONNECTED:
        r.connected = true
        r.log("state: connected")
    case NARU_STATE_RECONNECTING:
        r.log("state: reconnecting")
    case NARU_STATE_DISCONNECTED:
        r.lock.lock(); r.pixels = nil; r.lock.unlock()
        r.connected = false
        r.ended = true
        if let i = info?.pointee {
            r.log("state: disconnected error=0x\(String(i.error_code, radix: 16)) \(str(i.error_name)) info=0x\(String(i.error_info, radix: 16)) \(str(i.info_text)) byUser=\(i.by_user)")
        }
    default: break
    }
}
cb.desktop_resized = { user, pixels, w, h, stride in
    let r = box(user)
    r.lock.lock()
    r.pixels = pixels; r.width = Int(w); r.height = Int(h); r.stride = Int(stride)
    r.lock.unlock()
    r.log("desktop: \(w)x\(h)")
}
cb.frame_updated = { user, _, _ in
    let r = box(user)
    r.lock.lock(); r.frames += 1; r.lock.unlock()
}
cb.pointer_set = { _, _, _, _, _, _ in }
cb.pointer_hidden = { _ in }
cb.pointer_default = { _ in }
cb.verify_certificate = { _, _ in NARU_CERT_TRUST_ONCE }
cb.authenticate = { _, _ in false }
cb.keyboard_indicators = { _, _ in }
cb.status_message = { user, m in box(user).log("status: \(str(m))") }

guard let session = naru_session_new(&cb) else { exit(1) }
r.session = session
var err = [CChar](repeating: 0, count: 256)
let cArgs = rdpArgs.map { strdup($0) }
let ok = cArgs.withUnsafeBufferPointer { buf -> Bool in
    buf.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buf.count) {
        naru_session_apply_args(session, Int32(buf.count), $0, &err, err.count)
    }
}
cArgs.forEach { free($0) }
guard ok else { print("bad arguments: \(String(cString: err))"); exit(2) }
naru_session_set_credentials(session, user, nil, password)
naru_session_set_display(session, UInt32(size.0), UInt32(size.1), 100, 100)
guard naru_session_connect(session) else { exit(1) }

// RDP scancodes (set 1; 0x100 = extended).
let keyCodes: [String: UInt32] = [
    "esc": 0x01, "tab": 0x0F, "enter": 0x1C, "space": 0x39, "backspace": 0x0E,
    "ctrl": 0x1D, "shift": 0x2A, "alt": 0x38, "win": 0x15B,
    "left": 0x14B, "right": 0x14D, "up": 0x148, "down": 0x150,
    "home": 0x147, "end": 0x14F, "pgup": 0x149, "pgdn": 0x151, "delete": 0x153,
    "f4": 0x3E, "f5": 0x3F, "f11": 0x57,
    "a": 0x1E, "b": 0x30, "c": 0x2E, "d": 0x20, "e": 0x12, "f": 0x21, "g": 0x22, "h": 0x23,
    "i": 0x17, "j": 0x24, "k": 0x25, "l": 0x26, "m": 0x32, "n": 0x31, "o": 0x18, "p": 0x19,
    "q": 0x10, "r": 0x13, "s": 0x1F, "t": 0x14, "u": 0x16, "v": 0x2F, "w": 0x11, "x": 0x2D,
    "y": 0x15, "z": 0x2C,
]

func chord(_ spec: String) {
    let parts = spec.lowercased().split(separator: "+").map(String.init)
    let codes = parts.compactMap { keyCodes[$0] }
    guard codes.count == parts.count, !codes.isEmpty else { r.log("unknown key: \(spec)"); return }
    for c in codes { naru_send_scancode(session, c, true, false); usleep(40_000) }
    for c in codes.reversed() { naru_send_scancode(session, c, false, false); usleep(40_000) }
    r.log("key \(spec)")
}

func typeText(_ text: String) {
    for unit in text.utf16 {
        naru_send_unicode(session, unit, true)
        naru_send_unicode(session, unit, false)
        usleep(12_000)
    }
    r.log("typed \(text.count) characters")
}

func savePNG(_ path: String) {
    r.lock.lock()
    defer { r.lock.unlock() }
    guard let px = r.pixels, r.width > 0 else { r.log("png: no framebuffer"); return }
    var data = Data(bytes: px, count: r.stride * r.height)
    data.withUnsafeMutableBytes { b in
        let p = b.bindMemory(to: UInt8.self)
        var i = 3
        while i < p.count { p[i] = 255; i += 4 }
    }
    let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    guard let provider = CGDataProvider(data: data as CFData),
        let image = CGImage(width: r.width, height: r.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: r.stride, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info,
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
        let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { r.log("png: failed"); return }
    CGImageDestinationAddImage(dest, image, nil)
    r.log(CGImageDestinationFinalize(dest) ? "png \(path)" : "png: write failed")
}

func statsLine() -> String {
    var s = naru_stats()
    guard naru_session_get_stats(session, &s) else { return "stats: not connected" }
    func cs<T>(_ v: T) -> String { withUnsafeBytes(of: v) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) } }
    return "stats: \(cs(s.transport)) | \(cs(s.graphics)) | \(s.desktop_width)x\(s.desktop_height) | fps=\(String(format: "%.1f", s.fps)) | frames=\(s.frames_decoded) | rtt=\(s.rtt_ms)ms"
}

func measureFPS(_ seconds: Int) {
    var perSecond: [Int] = []
    var stats0 = naru_stats(); _ = naru_session_get_stats(session, &stats0)
    for _ in 0..<seconds {
        r.lock.lock(); let a = r.frames; r.lock.unlock()
        usleep(1_000_000)
        r.lock.lock(); let b = r.frames; r.lock.unlock()
        perSecond.append(b - a)
    }
    var stats1 = naru_stats(); _ = naru_session_get_stats(session, &stats1)
    let decoded = Int(stats1.frames_decoded) - Int(stats0.frames_decoded)
    let total = perSecond.reduce(0, +)
    r.log("fps: paint callbacks/s \(perSecond) avg \(String(format: "%.1f", Double(total) / Double(max(1, seconds)))) | gfx frames decoded/s avg \(String(format: "%.1f", Double(decoded) / Double(max(1, seconds)))) max-second \(perSecond.max() ?? 0)")
}

// Wait for the connection (or failure).
var waited = 0
while !r.connected && !r.ended && waited < 200 { usleep(100_000); waited += 1 }
guard r.connected else { r.log("never connected"); naru_session_free(session); exit(1) }

mkfifo(fifoPath, 0o600)
r.log("ready: write commands to \(fifoPath)")
var running = true
while running && !r.ended {
    // Opening a FIFO for reading blocks until a writer appears; each writer = one batch.
    guard let handle = FileHandle(forReadingAtPath: fifoPath) else { usleep(200_000); continue }
    let data = handle.readDataToEndOfFile()
    try? handle.close()
    guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { usleep(50_000); continue }
    for raw in text.split(separator: "\n") {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty { continue }
        let sp = line.firstIndex(of: " ")
        let cmd = sp.map { String(line[..<$0]) } ?? line
        let arg = sp.map { String(line[line.index(after: $0)...]) } ?? ""
        switch cmd {
        case "key": chord(arg)
        case "type": typeText(arg)
        case "png": savePNG(arg)
        case "fps": measureFPS(Int(arg) ?? 5)
        case "stats": r.log(statsLine())
        case "wait": usleep(useconds_t((Double(arg) ?? 1) * 1_000_000))
        case "mouse", "click":
            let p = arg.split(separator: " ").compactMap { Int32($0) }
            if p.count == 2 {
                naru_send_mouse_move(session, p[0], p[1])
                if cmd == "click" {
                    usleep(60_000)
                    naru_send_mouse_button(session, NARU_BUTTON_LEFT, true, p[0], p[1])
                    usleep(60_000)
                    naru_send_mouse_button(session, NARU_BUTTON_LEFT, false, p[0], p[1])
                }
                r.log("\(cmd) \(p[0]) \(p[1])")
            }
        case "quit": running = false
        default: r.log("unknown command: \(line)")
        }
        if r.ended { break }
    }
}
r.log("closing")
naru_session_disconnect(session)
naru_session_free(session)
unlink(fifoPath)
r.log("done")
exit(0)
