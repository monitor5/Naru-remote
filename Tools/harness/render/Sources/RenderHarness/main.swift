// Render harness: a real Naru session window (SessionWindowController / MetalDesktopView /
// MetalRenderer / FrameInterpolator, unchanged app sources) against a local test server.
//
//   RenderHarness port=33970 seconds=5 warmup=2 screen=fast|slow interp=off|auto|x2|x3|x4
//                 exact=N (read back N real + N generated frames and check them bit for bit)
//                 cycles=N (open/close N sessions, then footprint + `leaks`)  toggle=1 (runtime
//                 off->on->off switch during the run)  label=TEXT  codec=auto|avc420|progressive|legacy
//                 size=WxH (window content size in points, default 1000x640)
// Prints one "RESULT {json}" line per measurement.
import AppKit
import Metal
import NaruCore
import NaruEngine
@testable import NaruRender
@testable import NaruSession

setvbuf(stdout, nil, _IOLBF, 0)
var opts: [String: String] = [:]
for a in CommandLine.arguments.dropFirst() {
    let kv = a.split(separator: "=", maxSplits: 1).map(String.init)
    if kv.count == 2 { opts[kv[0]] = kv[1] }
}
func opt(_ k: String, _ d: String) -> String { opts[k] ?? d }
let port = Int(opt("port", "33970"))!
let seconds = Double(opt("seconds", "5"))!
let warmup = Double(opt("warmup", "2"))!
let exactN = Int(opt("exact", "0"))!
let cycles = Int(opt("cycles", "0"))!
let label = opt("label", "run")
func log(_ s: String) { print(String(format: "[%8.3f] ", CACurrentMediaTime().truncatingRemainder(dividingBy: 10000)) + s) }

func pct(_ v: [Double], _ p: Double) -> Double {
    guard !v.isEmpty else { return 0 }
    let s = v.sorted()
    return s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded()))]
}
func cpuSeconds() -> Double {
    var ru = rusage(); getrusage(RUSAGE_SELF, &ru)
    return Double(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) + Double(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) / 1e6
}
func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}
func modeFrom(_ s: String) -> PerformanceSettings.FrameInterpolation {
    PerformanceSettings.FrameInterpolation(rawValue: s) ?? .off
}

/// Everything the hooks collect (protocol thread, main thread, Metal threads).
final class Collector: @unchecked Sendable {
    let lock = NSLock()
    var traces: [MetalRenderer.PresentTrace] = []
    var feeds: [UInt64: CFTimeInterval] = [:]
    struct Frame { let data: [UInt8]; let w: Int; let h: Int; let dirty: [DirtyRect] }
    var frames: [UInt64: Frame] = [:]
    var keepFrames = false
    // exactness
    var checkedReal = 0, checkedGen = 0, pendingChecks = 0
    var realMismatchPx = 0, realFramesBad = 0
    var genOutsideMismatchPx = 0, genFramesBad = 0, genStaticInsideDiffer = 0, genStaticInside = 0
    var genMissingRef = 0
    // translation-aware split of genStaticInsideDiffer (see compare)
    var genStaticCovered = 0, genStaticUnexplained = 0, genTranslated = 0, genNonCopyPx = 0
    var renderer: MetalRenderer?
    let compareQueue = DispatchQueue(label: "harness.compare", attributes: .concurrent)
}
let col = Collector()

/// tracelog=: the display's vsync timeline during a measurement (a second display link on the
/// session view, main thread): `timestamp` (the vsync) and `targetTimestamp` (the next one).
final class VsyncRecorder: NSObject {
    var ticks: [(Double, Double)] = []
    @objc func tick(_ l: CADisplayLink) { ticks.append((l.timestamp, l.targetTimestamp)) }
}

@MainActor final class Driver: NSObject, NSApplicationDelegate {
    func profile(_ interp: PerformanceSettings.FrameInterpolation) -> ConnectionProfile {
        // host= / user= select another server (real host: password from the NARU_PASS environment, never printed)
        var p = ConnectionProfile(name: "Render \(port)", host: opt("host", "127.0.0.1"), port: port, username: opt("user", "test"))
        if opt("udp", "0") == "1" { p.performance.udpTransport = true }
        p.security.certificatePolicy = .ignore
        p.redirection.audioOutput = .off
        p.redirection.clipboard = false
        p.performance.frameInterpolation = interp
        // A fixed remote size, independent of the (small) test window.
        if let f = opts["remote"] {
            let wh = f.split(separator: "x").compactMap { Int($0) }
            p.display.sizing = .fixed
            p.display.fixedWidth = wh[0]; p.display.fixedHeight = wh[1]
        }
        switch opt("codec", "auto") {
        case "avc420": p.performance.codec = .avc420
        case "progressive": p.performance.codec = .progressive
        case "legacy": p.performance.codec = .legacy
        default: break
        }
        return p
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        naru_set_log_level(1)
        MetalRenderer.traceUploadStages = true
        SessionManager.shared.install()
        Task { await self.main() }
    }

    func controllers() -> [SessionWindowController] {
        NSApp.windows.compactMap { $0.windowController as? SessionWindowController }
    }
    func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    func screen(_ which: String = opt("screen", "fast")) -> NSScreen {
        let all = NSScreen.screens
        switch which {
        case "slow": return all.min { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond } ?? all[0]
        default: return all.max { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond } ?? all[0]
        }
    }

    /// Small, dimmed, bottom-right, never activated: the test window must not get in the way of
    /// the user (no NSApp.activate; SessionManager.open would activate the app, so the controller
    /// is created directly).
    func place(_ win: NSWindow, on which: String) {
        let sc = screen(which)
        let parts = opt("size", "480x300").split(separator: "x").compactMap { Double($0) }
        var f = win.frameRect(forContentRect: NSRect(x: 0, y: 0, width: parts[0], height: parts[1]))
        f.origin = NSPoint(x: sc.visibleFrame.maxX - f.width - 8, y: sc.visibleFrame.minY + 8)
        win.setFrame(f, display: true)
        win.alphaValue = CGFloat(Double(opt("alpha", "0.2"))!)
        win.orderFrontRegardless()
    }

    var live: [SessionWindowController] = []
    func open(_ interp: PerformanceSettings.FrameInterpolation, on which: String = opt("screen", "fast")) async -> SessionWindowController? {
        guard let c = SessionWindowController(request: SessionRequest(profile: profile(interp), password: ProcessInfo.processInfo.environment["NARU_PASS"] ?? "pw")),
              let win = c.window else { log("FAIL: no controller"); return nil }
        live.append(c)
        place(win, on: which)
        c.start()
        place(win, on: which)
        for _ in 0..<200 { if c.phase == .connected { break }; await sleep(0.05) }
        guard c.phase == .connected else { log("FAIL: not connected"); return nil }
        place(win, on: which)
        return c
    }

    func close(_ c: SessionWindowController) async {
        c.closeSession()
        c.window?.orderOut(nil)
        live.removeAll { $0 === c }
        _ = SessionManager.waitForTeardown(timeout: 5)
        await sleep(0.2)
    }

    func installHooks(_ r: MetalRenderer, exact: Bool) {
        col.lock.lock()
        col.traces.removeAll(); col.feeds.removeAll(); col.frames.removeAll(); col.keepFrames = exact
        col.lock.unlock()
        r.presentTrace = { t in col.lock.lock(); col.traces.append(t); col.lock.unlock() }
        r.interpolatorFeedHook = { seq, base, stride, w, h, dirty in
            let now = CACurrentMediaTime()
            col.lock.lock()
            col.feeds[seq] = now
            let keep = col.keepFrames
            col.lock.unlock()
            guard keep else { return }
            var data = [UInt8](repeating: 0, count: w * h * 4)
            data.withUnsafeMutableBytes { raw in
                let dst = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                for y in 0..<h { memcpy(dst + y * w * 4, base + y * stride, w * 4) }
            }
            col.lock.lock()
            col.frames[seq] = Collector.Frame(data: data, w: w, h: h, dirty: dirty)
            col.frames.removeValue(forKey: seq &- 16)
            col.lock.unlock()
        }
        if let n = Int(opt("gpustall", "0")), n > 0 {
            // Stress (present-latency.md): every draw also copies 256 MB n times on the GPU, so
            // the drawn buffer stays in flight for many milliseconds.
            let dev = r.device
            let a = dev.makeBuffer(length: 256 << 20, options: .storageModePrivate)!
            let b = dev.makeBuffer(length: 256 << 20, options: .storageModePrivate)!
            r.drawSourceHook = { _, _, _, cb in
                guard let blit = cb.makeBlitCommandEncoder() else { return }
                for _ in 0..<n { blit.copy(from: a, sourceOffset: 0, to: b, destinationOffset: 0, size: 256 << 20) }
                blit.endEncoding()
            }
            return
        }
        guard exact else { r.drawSourceHook = nil; return }
        col.lock.lock(); col.renderer = r; col.lock.unlock()
        let device = r.device
        r.drawSourceHook = { tex, seq, phase, cb in
            guard seq != 0 else { return }
            col.lock.lock()
            let want = phase == nil ? col.checkedReal < exactN : col.checkedGen < exactN
            if want { if phase == nil { col.checkedReal += 1 } else { col.checkedGen += 1 }; col.pendingChecks += 1 }
            col.lock.unlock()
            guard want, let buf = device.makeBuffer(length: tex.width * tex.height * 4, options: .storageModeShared),
                  let blit = cb.makeBlitCommandEncoder() else { return }
            blit.copy(from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                      sourceSize: MTLSize(width: tex.width, height: tex.height, depth: 1),
                      to: buf, destinationOffset: 0, destinationBytesPerRow: tex.width * 4,
                      destinationBytesPerImage: tex.width * tex.height * 4)
            blit.endEncoding()
            let w = tex.width, h = tex.height
            cb.addCompletedHandler { _ in
                col.compareQueue.async { Driver.compare(buf: buf, w: w, h: h, seq: seq, phase: phase) }
            }
        }
    }

    nonisolated static func compare(buf: MTLBuffer, w: Int, h: Int, seq: UInt64, phase: Double?) {
        col.lock.lock()
        let cur = col.frames[seq], prev = col.frames[seq &- 1]
        col.lock.unlock()
        let g = buf.contents().assumingMemoryBound(to: UInt8.self)
        defer { col.lock.lock(); col.pendingChecks -= 1; col.lock.unlock() }
        guard let cur, cur.w == w, cur.h == h else { col.lock.lock(); col.genMissingRef += 1; col.lock.unlock(); return }
        if phase == nil {
            var bad = 0
            cur.data.withUnsafeBufferPointer { c in
                for i in stride(from: 0, to: w * h * 4, by: 4) where c[i] != g[i] || c[i + 1] != g[i + 1] || c[i + 2] != g[i + 2] { bad += 1 }
            }
            col.lock.lock(); col.realMismatchPx += bad; if bad > 0 { col.realFramesBad += 1 }; col.lock.unlock()
            return
        }
        guard let prev else { col.lock.lock(); col.genMissingRef += 1; col.lock.unlock(); return }
        // Pixels outside the dirty rects of the pair must be the real pixels; inside, the static ones
        // (prev == cur) must be the real pixel too, except on the exact translation path where moving
        // content covers them: then the pixel must be an exact copy of the shifted real pixel
        // ("covered"); anything else is "unexplained" (must be 0).
        col.lock.lock(); let rend = col.renderer; col.lock.unlock()
        let motion = rend?.interpolationStats()?.recentPaths.first { $0.seq == seq }?.motion
        let ph = phase ?? 0.5
        let ux = motion.map { Int((Double($0.dx) * ph).rounded()) } ?? 0, uy = motion.map { Int((Double($0.dy) * ph).rounded()) } ?? 0
        let vx = motion?.dx ?? 0, vy = motion?.dy ?? 0
        var covered = 0, unexplained = 0, nonCopy = 0
        var mask = [Bool](repeating: false, count: w * h)
        for r in cur.dirty {
            for y in Int(r.y)..<min(h, Int(r.y + r.h)) { for x in Int(r.x)..<min(w, Int(r.x + r.w)) { mask[y * w + x] = true } }
        }
        var outside = 0, staticIn = 0, staticInDiff = 0
        cur.data.withUnsafeBufferPointer { c in
            prev.data.withUnsafeBufferPointer { p in
                for i in 0..<(w * h) {
                    let o = i * 4
                    let same = c[o] == p[o] && c[o + 1] == p[o + 1] && c[o + 2] == p[o + 2]
                    let genEq = g[o] == p[o] && g[o + 1] == p[o + 1] && g[o + 2] == p[o + 2]
                    if !mask[i] {
                        if !genEq { outside += 1 }
                        continue
                    }
                    let genCur = g[o] == c[o] && g[o + 1] == c[o + 1] && g[o + 2] == c[o + 2]
                    var copy = genEq || genCur
                    if motion != nil, !copy {
                        let x = i % w, y = i / w
                        func at(_ b: UnsafeBufferPointer<UInt8>, _ xx: Int, _ yy: Int) -> Bool {
                            guard xx >= 0, yy >= 0, xx < w, yy < h else { return false }
                            let q = (yy * w + xx) * 4
                            return g[o] == b[q] && g[o + 1] == b[q + 1] && g[o + 2] == b[q + 2]
                        }
                        copy = at(p, x - ux, y - uy) || at(c, x + vx - ux, y + vy - uy) || at(c, x + vx, y + vy) || at(p, x - vx, y - vy)
                        if !copy { nonCopy += 1 }
                    }
                    if same {
                        staticIn += 1
                        if !genEq { staticInDiff += 1; if motion != nil && copy { covered += 1 } else { unexplained += 1 } }
                    }
                }
            }
        }
        col.lock.lock()
        col.genOutsideMismatchPx += outside; if outside > 0 { col.genFramesBad += 1 }
        col.genStaticInside += staticIn; col.genStaticInsideDiffer += staticInDiff
        col.genStaticCovered += covered; col.genStaticUnexplained += unexplained; col.genNonCopyPx += nonCopy
        if motion != nil { col.genTranslated += 1 }
        col.lock.unlock()
    }

    func measure(_ c: SessionWindowController, mode: String, seconds: Double, exact: Bool = exactN > 0,
                 extra: [String: Any] = [:]) async -> [String: Any] {
        let r = c.renderer
        installHooks(r, exact: exact)
        let s0 = r.stats.snapshot(), i0 = r.interpolationStats(), w0 = r.uploadWaitStats()
        let cpu0 = cpuSeconds(), t0 = CACurrentMediaTime()
        var vsyncRec: VsyncRecorder?, vsyncLink: CADisplayLink?
        if opts["tracelog"] != nil {
            let rec = VsyncRecorder()
            let l = c.desktopView.displayLink(target: rec, selector: #selector(VsyncRecorder.tick(_:)))
            l.add(to: .main, forMode: .common)
            vsyncRec = rec; vsyncLink = l
        }
        var toggled: [String] = []
        if opt("toggle", "0") == "1" {
            await sleep(seconds / 3); r.setFrameInterpolation(.auto); toggled.append("auto@\(String(format: "%.1f", CACurrentMediaTime() - t0))")
            await sleep(seconds / 3); r.setFrameInterpolation(.off); toggled.append("off@\(String(format: "%.1f", CACurrentMediaTime() - t0))")
            await sleep(seconds / 3)
        } else {
            await sleep(seconds)
        }
        let dt = CACurrentMediaTime() - t0, cpu = cpuSeconds() - cpu0
        vsyncLink?.invalidate()
        r.presentTrace = nil; r.interpolatorFeedHook = nil; r.drawSourceHook = nil
        for _ in 0..<100 { col.lock.lock(); let p = col.pendingChecks; col.lock.unlock(); if p == 0 { break }; await sleep(0.05) }
        await sleep(0.2)   // late presented handlers
        let s1 = r.stats.snapshot(), i1 = r.interpolationStats()
        let hz = Double(c.window?.screen?.maximumFramesPerSecond ?? 60)
        let refresh = 1 / hz
        col.lock.lock()
        let traces = col.traces.filter { $0.presented > 0 }.sorted { $0.presented < $1.presented }
        let feeds = col.feeds
        col.lock.unlock()
        if let path = opts["tracelog"] {
            // tracelog=PATH: every presented draw, raw stage stamps (s), appended as JSON lines
            // (scripts/bench/baseline/render_stages.py splits them per stage).
            var lines = ""
            for (ts, tt) in vsyncRec?.ticks ?? [] {
                lines += String(format: "{\"label\":\"%@\",\"vsync\":%.9f,\"next\":%.9f}\n", "\(label) \(mode)", ts, tt)
            }
            for t in traces {
                let row: [String: Any] = [
                    "label": "\(label) \(mode)", "hz": hz, "seq": t.seq, "gen": t.phase != nil,
                    "uploadStart": t.uploadStart, "copyStart": t.copyStart, "arrival": t.arrival,
                    "drawStart": t.drawStart, "gotDrawable": t.gotDrawable, "committed": t.committed,
                    "scheduled": t.scheduled, "gpuStart": t.gpuStart, "gpuEnd": t.gpuEnd,
                    "presented": t.presented, "link": t.linkTimestamp, "target": t.target,
                    "onArrival": t.onArrival, "jit": t.jit, "jitDue": t.jitDue]
                let d = try! JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
                lines += String(decoding: d, as: UTF8.self) + "\n"
            }
            if let h = FileHandle(forWritingAtPath: path) ?? {
                FileManager.default.createFile(atPath: path, contents: nil); return FileHandle(forWritingAtPath: path) }() {
                h.seekToEndOfFile(); h.write(Data(lines.utf8)); try? h.close()
            }
        }
        let intervals = zip(traces.dropFirst(), traces).map { ($0.presented - $1.presented) * 1000 }
        // on-time of generated frames: offset from plan, relative to the real frames' constant offset
        let realOff = traces.filter { $0.phase == nil && $0.planned > 0 }.map { $0.presented - $0.planned }
        let c0 = pct(realOff, 0.5)
        let gens = traces.filter { $0.phase != nil }
        let onTime = gens.filter { abs($0.presented - $0.planned - c0) <= refresh / 2 }.count
        var hist: [Int: Int] = [:]
        for g in gens { hist[Int(((g.presented - g.planned - c0) / refresh).rounded()), default: 0] += 1 }
        var rhist: [Int: Int] = [:]
        for t in traces where t.phase == nil && t.planned > 0 { rhist[Int(((t.presented - t.planned - c0) / refresh).rounded()), default: 0] += 1 }
        // real-frame latency: arrival (published by upload) -> first time on glass
        var firstShown: [String: Double] = [:]
        var lat: [Double] = []
        // Stage split of the first presentation of each real frame (present-latency.md).
        var stWait: [Double] = [], stDrawable: [Double] = [], stEncode: [Double] = [], stSched: [Double] = []
        var stGpu: [Double] = [], stGlass: [Double] = [], stTickPhase: [Double] = [], stTargetToGlass: [Double] = []
        var stCommitToGlass: [Double] = []
        var onArrivalDraws = 0
        for t in traces where t.phase == nil {
            let key: String, arrival: Double
            if t.seq != 0 { key = "s\(t.seq)"; arrival = feeds[t.seq] ?? 0 } else { key = "a\(t.arrival)"; arrival = t.arrival }
            guard arrival > 0, firstShown[key] == nil else { continue }
            firstShown[key] = t.presented
            lat.append((t.presented - arrival) * 1000)
            guard t.drawStart > 0, t.committed > 0 else { continue }
            if t.onArrival { onArrivalDraws += 1 }
            stWait.append((t.drawStart - arrival) * 1000)
            stDrawable.append((t.gotDrawable - t.drawStart) * 1000)
            stEncode.append((t.committed - t.gotDrawable) * 1000)
            if t.scheduled > 0 { stSched.append((t.scheduled - t.committed) * 1000) }
            if t.gpuEnd > 0 { stGpu.append((t.gpuEnd - t.committed) * 1000) }
            stGlass.append((t.presented - (t.gpuEnd > 0 ? t.gpuEnd : t.committed)) * 1000)
            stCommitToGlass.append((t.presented - t.committed) * 1000)
            if t.linkTimestamp > 0 { stTickPhase.append((t.drawStart - t.linkTimestamp) * 1000) }
            if t.target > 0 { stTargetToGlass.append((t.presented - t.target) * 1000) }
        }
        func p3(_ v: [Double]) -> String { v.isEmpty ? "-" : String(format: "%.2f/%.2f/%.2f", pct(v, 0.5), pct(v, 0.95), pct(v, 0.99)) }
        let stages: [String: Any] = [
            "a_arrival_to_draw": p3(stWait), "b_nextDrawable": p3(stDrawable), "c_encode_commit": p3(stEncode),
            "d_commit_to_scheduled": p3(stSched), "e_commit_to_gpu_end": p3(stGpu), "f_gpu_end_to_glass": p3(stGlass),
            "g_commit_to_glass": p3(stCommitToGlass),
            "tick_phase_after_vsync": p3(stTickPhase), "target_to_glass": p3(stTargetToGlass),
            "on_arrival_draws": onArrivalDraws, "n": stWait.count,
        ]
        var res: [String: Any] = [
            "label": label, "mode": mode, "hz": hz, "seconds": dt,
            "remote": "\(s1.remoteWidth)x\(s1.remoteHeight)",
            "source_fps": Double(s1.remoteUpdates - s0.remoteUpdates) / dt,
            "presented_fps": Double(traces.count) / dt,
            "draws_fps": Double(s1.presentedFrames - s0.presentedFrames) / dt,
            "interval_p50": pct(intervals, 0.5), "interval_p95": pct(intervals, 0.95), "interval_p99": pct(intervals, 0.99),
            "interval_max": intervals.max() ?? 0,
            "intervals_one_refresh_pct": intervals.isEmpty ? 0 : 100 * Double(intervals.filter { abs($0 - refresh * 1000) < 1.5 }.count) / Double(intervals.count),
            "interval_hist_refreshes": {
                var hh: [Int: Int] = [:]
                for iv in intervals { hh[Int((iv / (refresh * 1000)).rounded()), default: 0] += 1 }
                return hh.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " ")
            }(),
            "gen_offset_hist_refreshes": hist.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " "),
            "real_offset_hist_refreshes": rhist.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " "),
            "generated_shown": gens.count, "generated_on_time_pct": gens.isEmpty ? 0 : 100 * Double(onTime) / Double(gens.count),
            "latency_p50": pct(lat, 0.5), "latency_p95": pct(lat, 0.95), "latency_p99": pct(lat, 0.99),
            "latency_mean": lat.isEmpty ? 0 : lat.reduce(0, +) / Double(lat.count),
            "real_frames_shown": lat.count, "stages": stages,
            "source_frames_not_shown": max(0, Int(s1.remoteUpdates - s0.remoteUpdates) - lat.count),
            "cpu_pct": 100 * cpu / dt, "footprint_mb": footprintMB(),
            "metal_allocated_mb": Double(r.device.currentAllocatedSize) / 1_048_576,
            "screen": c.window?.screen?.localizedName ?? "?",
            "link_paused_at_end": c.desktopView.isDisplayLinkPaused,
            "layer_colorspace": (c.desktopView.layer as? CAMetalLayer)?.colorspace?.name as String? ?? "nil",
        ]
        if !toggled.isEmpty { res["toggled"] = toggled.joined(separator: ",") }
        let w1 = r.uploadWaitStats()
        res["upload_gpu_waits"] = Int(w1.waits - w0.waits)
        res["upload_gpu_wait_ms"] = w1.waitMs - w0.waitMs
        res["upload_inflight_writes"] = Int(w1.inFlightWrites - w0.inFlightWrites)
        res["upload_deferred"] = Int(w1.deferred - w0.deferred)
        if let a = i0, let b = i1 {
            res["interp_generated"] = Int(b.generatedFrames) - Int(a.generatedFrames)
            res["interp_shown"] = Int(b.generatedShown) - Int(a.generatedShown)
            res["interp_dropped"] = Int(b.generatedDropped) - Int(a.generatedDropped)
            res["interp_proc_ms"] = b.avgProcessingMs
            res["interp_model_ms"] = b.avgModelMs
            res["interp_size"] = "\(b.processingWidth)x\(b.processingHeight)@\(String(format: "%.2f", b.processingScale))"
            res["interp_delay_ms"] = b.realFrameDelayMs
            res["interp_source_fps"] = b.sourceFPS
            res["interp_translated_pairs"] = Int(b.translatedPairs) - Int(a.translatedPairs)
            res["interp_model_pairs"] = Int(b.modelPairs) - Int(a.modelPairs)
            if let m = b.lastMotion { res["interp_last_motion"] = "\(m.dx),\(m.dy)" }
            res["interp_skips"] = InterpSkipReason.allCases.filter { b.skipped($0) > 0 }.map { "\($0.label):\(b.skipped($0) - (a.skipped($0)))" }.joined(separator: ",")
            if let e = b.lastError { res["interp_error"] = e }
        }
        if exact {
            col.lock.lock()
            res["exact_real_checked"] = col.checkedReal; res["exact_real_bad_frames"] = col.realFramesBad
            res["exact_real_mismatch_px"] = col.realMismatchPx
            res["exact_gen_checked"] = col.checkedGen; res["exact_gen_bad_frames"] = col.genFramesBad
            res["exact_gen_outside_dirty_mismatch_px"] = col.genOutsideMismatchPx
            res["exact_gen_static_inside_px"] = col.genStaticInside
            res["exact_gen_static_inside_differ_px"] = col.genStaticInsideDiffer
            res["exact_missing_ref"] = col.genMissingRef
            res["exact_gen_translated"] = col.genTranslated
            res["exact_gen_static_covered_px"] = col.genStaticCovered
            res["exact_gen_static_unexplained_px"] = col.genStaticUnexplained
            res["exact_gen_translated_noncopy_px"] = col.genNonCopyPx
            col.lock.unlock()
        }
        for (k, v) in extra { res[k] = v }
        return res
    }

    func emit(_ res: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: res, options: [.sortedKeys])
        print("RESULT " + String(decoding: data, as: UTF8.self))
    }

    /// flash=SECONDS: every draw's source is read back (subsampled mean luma); draws that
    /// presented no source (black clear) after content arrived are counted. resizeAt=T resizes
    /// the window at T s (dynamic resolution). Run against a flapping relay / a restarted server.
    func flashRun(_ secs: Double) async {
        guard let c = await open(.off) else { exit(1) }
        let r = c.renderer
        let lk = NSLock()
        var samples: [(t: Double, luma: Double, w: Int, h: Int)] = []
        var hookDraws = 0
        let t0 = CACurrentMediaTime()
        let device = r.device
        r.drawSourceHook = { tex, _, _, cb in
            lk.lock(); hookDraws += 1; lk.unlock()
            guard let buf = device.makeBuffer(length: tex.width * tex.height * 4, options: .storageModeShared),
                  let blit = cb.makeBlitCommandEncoder() else { return }
            blit.copy(from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                      sourceSize: MTLSize(width: tex.width, height: tex.height, depth: 1), to: buf,
                      destinationOffset: 0, destinationBytesPerRow: tex.width * 4,
                      destinationBytesPerImage: tex.width * tex.height * 4)
            blit.endEncoding()
            let w = tex.width, h = tex.height
            cb.addCompletedHandler { _ in
                let p = buf.contents().assumingMemoryBound(to: UInt8.self)
                var sum = 0.0, n = 0.0
                for y in stride(from: 0, to: h, by: 8) { for x in stride(from: 0, to: w, by: 8) {
                    let o = (y * w + x) * 4
                    sum += 0.0722 * Double(p[o]) + 0.7152 * Double(p[o + 1]) + 0.2126 * Double(p[o + 2]); n += 1 } }
                lk.lock(); samples.append((CACurrentMediaTime() - t0, sum / max(1, n), w, h)); lk.unlock()
            }
        }
        var black: [Double] = []
        var lastP = r.stats.snapshot().presentedFrames, lastH = 0
        let resizeAt = Double(opt("resizeAt", "-1"))!
        var resized = false
        while CACurrentMediaTime() - t0 < secs {
            await sleep(0.1)
            let t = CACurrentMediaTime() - t0
            if resizeAt >= 0, !resized, t >= resizeAt, let w = c.window {
                resized = true; var f = w.frame; f.size.width += 120; f.size.height += 60; w.setFrame(f, display: true)
                log("resized window at \(String(format: "%.1f", t)) s")
            }
            let p = r.stats.snapshot().presentedFrames
            lk.lock(); let h = hookDraws; lk.unlock()
            if Int(p - lastP) > h - lastH { black.append(t) }   // a draw without a source (black)
            lastP = p; lastH = h
        }
        r.drawSourceHook = nil
        await sleep(0.3)
        lk.lock(); let ss = samples.sorted { $0.t < $1.t }; lk.unlock()
        let lumas = ss.map(\.luma)
        let med = pct(lumas, 0.5)
        let outliers = ss.filter { abs($0.luma - med) > 25 }
        let sizes = Set(ss.map { "\($0.w)x\($0.h)" })
        emit(["label": label, "mode": "flash", "draws_read": ss.count, "luma_median": med,
              "luma_min": lumas.min() ?? 0, "luma_max": lumas.max() ?? 0,
              "luma_outliers_gt25": outliers.count,
              "outlier_times": outliers.prefix(12).map { String(format: "%.2f:%.0f", $0.t, $0.luma) }.joined(separator: " "),
              "black_draw_windows_100ms": black.count,
              "black_times": black.prefix(12).map { String(format: "%.1f", $0) }.joined(separator: " "),
              "sizes": sizes.sorted().joined(separator: ","), "phase_end": c.phase.rawValue])
        await close(c)
    }

    func main() async {
        if cycles > 0 { await leakCycles(); exit(0) }
        if let f = opts["flash"] { await flashRun(Double(f)!); exit(0) }
        // batch=mode@screen,mode@screen,... : one session, one window for all of them; the mode is
        // switched at runtime (renderer.setFrameInterpolation, the same call the app makes).
        let batch = opt("batch", "\(opt("interp", "off"))@\(opt("screen", "fast"))").split(separator: ",").map(String.init)
        let first = batch[0].split(separator: "@").map(String.init)
        guard let c = await open(modeFrom(first[0]), on: first.count > 1 ? first[1] : "fast") else { exit(1) }
        c.toggleHUD()
        // Items: mode@screen[@exact] (exact readback for that item only, needs exact=N), or
        // until:T (wait until T seconds after the harness started: a timed phase of the motion source).
        let tStart = CACurrentMediaTime()
        for item in batch {
            if item.hasPrefix("until:") {
                let t = Double(item.dropFirst(6))!
                let w = t - (CACurrentMediaTime() - tStart)
                log("waiting \(String(format: "%.1f", w)) s for the next phase")
                if w > 0 { await sleep(w) }
                continue
            }
            let p = item.split(separator: "@").map(String.init)
            let mode = p[0], scr = p.count > 1 ? p[1] : "fast"
            let itemExact = exactN > 0 && (p.count > 2 ? p[2] == "exact" : !batch.contains { $0.hasSuffix("@exact") })
            if let w = c.window { place(w, on: scr) }
            c.renderer.setFrameInterpolation(InterpolationMode(multiplier: modeFrom(mode).multiplier))
            await sleep(warmup)
            col.lock.lock(); col.checkedReal = 0; col.checkedGen = 0; col.realMismatchPx = 0; col.realFramesBad = 0
            col.genOutsideMismatchPx = 0; col.genFramesBad = 0; col.genStaticInside = 0; col.genStaticInsideDiffer = 0
            col.genMissingRef = 0; col.genStaticCovered = 0; col.genStaticUnexplained = 0; col.genTranslated = 0
            col.genNonCopyPx = 0; col.lock.unlock()
            var res = await measure(c, mode: mode, seconds: seconds, exact: itemExact)
            res["label"] = "\(label) \(item)"
            res["t_start_s"] = CACurrentMediaTime() - tStart - seconds
            emit(res)
            log("HUD: " + c.hudModelRowsForTest().joined(separator: " | "))
        }
        if opt("idle", "0") != "0" {
            // idle cost: the caller stops the server's motion (or uses a --fps 1 server)
            let cpu0 = cpuSeconds(), s0 = c.renderer.stats.snapshot()
            await sleep(Double(opt("idle", "3"))!)
            let s1 = c.renderer.stats.snapshot()
            emit(["label": "\(label) idle", "cpu_pct": 100 * (cpuSeconds() - cpu0) / Double(opt("idle", "3"))!,
                  "draws": Int(s1.presentedFrames - s0.presentedFrames), "updates": Int(s1.remoteUpdates - s0.remoteUpdates),
                  "link_paused": c.desktopView.isDisplayLinkPaused])
        }
        await close(c)
        exit(0)
    }

    func leakCycles() async {
        let mode = modeFrom(opt("interp", "auto"))
        var fp: [Double] = []
        for i in 0..<cycles {
            guard let c = await open(mode) else { exit(1) }
            await sleep(2.5)
            let s = c.renderer.interpolationStats()
            log("cycle \(i): generated \(s?.generatedFrames ?? 0) shown \(s?.generatedShown ?? 0) footprint \(String(format: "%.1f", footprintMB())) MB")
            await close(c)
            await sleep(0.5)
            fp.append(footprintMB())
        }
        await sleep(1.0)
        let pid = ProcessInfo.processInfo.processIdentifier
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/leaks")
        p.arguments = ["\(pid)"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        try? p.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        let summary = out.split(separator: "\n").filter { $0.contains("leaks for") || $0.contains("total leaked") }.joined(separator: " ")
        try? out.write(toFile: opt("leakslog", "/dev/null"), atomically: true, encoding: .utf8)
        emit(["label": label, "mode": "cycles", "cycles": cycles, "footprint_after_each_mb": fp.map { ($0 * 10).rounded() / 10 },
              "live_engines": SessionManager.liveEngineSessions, "windows": controllers().count, "leaks": summary])
    }
}

let app = NSApplication.shared
let driver = MainActor.assumeIsolated { Driver() }
app.delegate = driver
app.setActivationPolicy(.accessory)
app.run()
