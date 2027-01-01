import Foundation
import Metal
import QuartzCore

// interp-harness: measurements for docs/handoff/interpolation.md.
//   exact   <w> <h> <scenario> <mult> <outdir>
//   timing  <w> <h> <scenario> <srcfps> <hz> <mode:off|auto|2|3|4> <seconds> [jitter]
//   cycles  <n>
//   resize
//   window  <srcfps> <mode> <seconds>   (AppKit, real display link on the fastest screen)

setvbuf(stdout, nil, _IOLBF, 0)
let device = MTLCreateSystemDefaultDevice()!
let args = CommandLine.arguments

func parseMode(_ s: String) -> InterpolationMode {
    switch s { case "off": return .off; case "auto": return .auto; default: return .fixed(Int(s) ?? 2) }
}

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

func threadCount() -> Int {
    var list: thread_act_array_t?
    var n: mach_msg_type_number_t = 0
    task_threads(mach_task_self_, &list, &n)
    if let list { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(Int(n) * MemoryLayout<thread_t>.stride)) }
    return Int(n)
}

func cpuSeconds() -> Double {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6 + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
}

func sleepUntil(_ t: Double) {
    let d = t - CACurrentMediaTime()
    if d > 0 { usleep(useconds_t(d * 1e6)) }
}

func readTexture(_ t: MTLTexture) -> UnsafeMutablePointer<UInt8> {
    let p = UnsafeMutablePointer<UInt8>.allocate(capacity: t.width * t.height * 4)
    t.getBytes(p, bytesPerRow: t.width * 4, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0)
    return p
}

// MARK: - exactness

/// Runs 40 frames of a scenario through the interpolator (fixed multiple), reads back every
/// generated frame and checks it pixel by pixel:
///  - outside the dirty rects: must equal the real frame;
///  - inside, pixels identical in both real frames ("static"): must equal the real pixel, except
///    on the translation path where moving content covers them (then the pixel must be an exact
///    copy of the shifted real pixel: "covered by shifted content");
///  - translation frames: every pixel must be a copy of a real pixel (no synthesized values);
///  - vs the ground-truth in-between frame (when the source can render one): luma MAE and edge
///    energy (sum of |∇Y|, generated / truth: < 1 = blur, ghosting adds energy > 1).
func exact(w: Int, h: Int, scenario: Scenario, mult: Int, outDir: String) {
    let env = ProcessInfo.processInfo.environment
    let fps = Double(env["INTERP_SRC_FPS"] ?? "30")!
    try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    let src = SyntheticSource(width: w, height: h, scenario: scenario)
    let hasTruth = !(scenario == .smallFast || scenario == .sceneCut || scenario == .consoleFlood)
    let truth = hasTruth ? SyntheticSource(width: w, height: h, scenario: scenario) : nil
    truth?.smoothTruth = true
    var tn = InterpolationTuning()
    if env["INTERP_NOGUARD"] != nil { tn.exactStaticGuard = false }
    if env["INTERP_LEGACY"] != nil { tn.legacyTileGuard = true }
    if env["INTERP_NOTRANSLATE"] != nil { tn.translationPath = false }
    if let l = env["INTERP_MAXPIX"] { tn.maxProcessingPixels = Int(l)! }
    let interp = FrameInterpolator(device: device, tuning: tn)
    interp.setMode(.fixed(mult))
    interp.setView(0, refreshRate: fps * Double(mult))
    interp.configure(width: w, height: h)
    guard interp.waitUntilReady(timeout: 20) else { print("exact: backend not ready \(interp.snapshot().lastError ?? "")"); return }
    let prev = UnsafeMutablePointer<UInt8>.allocate(capacity: w * h * 4)
    var t = CACurrentMediaTime()
    var checked = 0, translated = 0
    var outsideBad = 0, staticIn = 0, staticBad = 0, covered = 0, nonCopy = 0, inRect = 0
    var maeGen = 0.0, maeHold = 0.0, maeN = 0.0, edgeGen = 0.0, edgeTruth = 0.0, edgeHold = 0.0
    var shots = env["INTERP_SHOTS"] != nil ? 1 : 0
    for k in 0..<40 {
        memcpy(prev, src.fb, w * h * 4)
        t += 1.0 / fps
        sleepUntil(t)
        let rects = src.next(time: Double(k) / fps)
        _ = truth?.next(time: Double(k) / fps)
        interp.ingest(base: src.fb, stride: src.stride, dirty: rects, time: t)
        interp.drain()
        guard k > 3 else { continue }
        var mask = [Bool](repeating: false, count: w * h)
        var box = InterpRect.zero
        for r in rects {
            let c = r.clamped(width: w, height: h)
            box = box.union(c)
            for y in c.y..<c.maxY { for x in c.x..<c.maxX { mask[y * w + x] = true } }
        }
        let items = interp.scheduledItems().filter {
            if case .generated = $0.kind { return $0.ready && $0.seq == UInt64(k + 1) } else { return false }
        }
        let path = interp.snapshot().recentPaths.first { $0.seq == UInt64(k + 1) }
        for it in items {
            guard let f = interp.frame(view: 99, at: it.time, refreshInterval: 1.0 / 240), f.isGenerated, f.seq == it.seq,
                  let ph = f.phase else { continue }
            let out = readTexture(f.texture)
            checked += 1
            let mv = path?.motion
            if mv != nil { translated += 1 }
            let ux = mv.map { Int((Double($0.dx) * ph).rounded()) } ?? 0, uy = mv.map { Int((Double($0.dy) * ph).rounded()) } ?? 0
            let wx = (mv?.dx ?? 0) - ux, wy = (mv?.dy ?? 0) - uy
            let cur = src.fb
            func eq(_ a: UnsafePointer<UInt8>, _ o: Int, _ b: UnsafePointer<UInt8>, _ q: Int) -> Bool {
                a[o] == b[q] && a[o + 1] == b[q + 1] && a[o + 2] == b[q + 2]
            }
            for y in 0..<h {
                for x in 0..<w {
                    let o = (y * w + x) * 4
                    let outIsPrev = eq(out, o, prev, o)
                    if !mask[y * w + x] { if !outIsPrev { outsideBad += 1 }; continue }
                    inRect += 1
                    var isCopy = outIsPrev || eq(out, o, cur, o)
                    var shifted = false
                    if mv != nil, !isCopy {
                        let x1 = x - ux, y1 = y - uy, x2 = x + wx, y2 = y + wy
                        if x1 >= 0, y1 >= 0, x1 < w, y1 < h, eq(out, o, prev, (y1 * w + x1) * 4) { shifted = true }
                        if x2 >= 0, y2 >= 0, x2 < w, y2 < h, eq(out, o, cur, (y2 * w + x2) * 4) { shifted = true }
                        // Edges of a moved object: background from the other side.
                        let x3 = x + (mv!.dx), y3 = y + (mv!.dy), x4 = x - (mv!.dx), y4 = y - (mv!.dy)
                        if x3 >= 0, y3 >= 0, x3 < w, y3 < h, eq(out, o, cur, (y3 * w + x3) * 4) { shifted = true }
                        if x4 >= 0, y4 >= 0, x4 < w, y4 < h, eq(out, o, prev, (y4 * w + x4) * 4) { shifted = true }
                        isCopy = shifted
                    }
                    if mv != nil, !isCopy { nonCopy += 1 }
                    if eq(prev, o, cur, o) {
                        staticIn += 1
                        if !outIsPrev { if shifted { covered += 1 } else { staticBad += 1 } }
                    }
                }
            }
            if let truth {
                _ = truth.next(time: (Double(k - 1) + ph) / fps)
                func Y(_ p: UnsafePointer<UInt8>, _ x: Int, _ y: Int) -> Double {
                    let o = (y * w + x) * 4
                    return 0.0722 * Double(p[o]) + 0.7152 * Double(p[o + 1]) + 0.2126 * Double(p[o + 2])
                }
                for y in box.y..<(box.maxY - 1) {
                    for x in box.x..<(box.maxX - 1) {
                        let yt = Y(truth.fb, x, y), yg = Y(out, x, y), yh = Y(prev, x, y)
                        maeGen += abs(yg - yt); maeHold += abs(yh - yt); maeN += 1
                        edgeGen += abs(Y(out, x + 1, y) - yg) + abs(Y(out, x, y + 1) - yg)
                        edgeTruth += abs(Y(truth.fb, x + 1, y) - yt) + abs(Y(truth.fb, x, y + 1) - yt)
                        edgeHold += abs(Y(prev, x + 1, y) - yh) + abs(Y(prev, x, y + 1) - yh)
                    }
                }
                if shots > 0, k >= 8 {
                    shots -= 1
                    let crop = InterpRect(x: box.x, y: box.y + box.height / 3, width: min(box.width, 640), height: min(box.height, 240))
                    let tag = "\(scenario.rawValue)-\(w)x\(h)-x\(mult)" + (tn.translationPath ? "" : "-vt") + (tn.legacyTileGuard ? "-legacy" : "")
                    writePNG(out, width: w, height: h, stride: w * 4, crop: crop, to: "\(outDir)/\(tag)-gen\(String(format: "%.2f", ph)).png")
                    writePNG(truth.fb, width: w, height: h, stride: w * 4, crop: crop, to: "\(outDir)/\(tag)-truth.png")
                }
                _ = truth.next(time: Double(k) / fps)
            }
            out.deallocate()
        }
    }
    let s = interp.snapshot()
    var line = "exact \(scenario.rawValue) \(w)x\(h) x\(mult) @\(Int(fps))fps" + (tn.translationPath ? "" : " [no translation]") + (tn.legacyTileGuard ? " [legacy guard]" : "")
    line += ": gen checked \(checked) (translated \(translated), model pairs \(s.modelPairs), translated pairs \(s.translatedPairs))"
    line += " | outside-rect ≠ real \(outsideBad) | static-in-rect px \(staticIn): ≠ real \(staticBad), covered by shifted content \(covered)"
    if translated > 0 { line += " | translated px not a real-pixel copy \(nonCopy) of \(inRect)" }
    if maeN > 0 {
        line += String(format: " | vs truth luma MAE gen %.2f hold %.2f | edge energy gen/truth %.3f hold/truth %.3f",
                       maeGen / maeN, maeHold / maeN, edgeGen / max(1, edgeTruth), edgeHold / max(1, edgeTruth))
    }
    if let m = s.lastMotion { line += " | last motion (\(m.dx),\(m.dy))" }
    line += String(format: " | proc %.2f ms", s.avgProcessingMs)
    line += " | skipped \(InterpSkipReason.allCases.filter { s.skipped($0) > 0 }.map { "\($0.label):\(s.skipped($0))" })"
    if let e = s.lastError { line += " | lastError \(e)" }
    print(line)
    interp.shutdown()
    prev.deallocate()
}

// MARK: - timing

struct TimingResult {
    var line: String
}

func timing(w: Int, h: Int, scenario: Scenario, fps: Double, hz: Double, mode: InterpolationMode, seconds: Double,
            jitter: Double, quiet: Bool = false) -> String {
    let src = SyntheticSource(width: w, height: h, scenario: scenario)
    var tn = InterpolationTuning()
    if let l = ProcessInfo.processInfo.environment["INTERP_MAXLEVEL"] { tn.maxLevel = Int(l)! }
    if ProcessInfo.processInfo.environment["INTERP_NOTRANSLATE"] != nil { tn.translationPath = false }
    if ProcessInfo.processInfo.environment["INTERP_LEGACY"] != nil { tn.legacyTileGuard = true }
    let interp = FrameInterpolator(device: device, tuning: tn)
    interp.setMode(mode)
    interp.setView(0, refreshRate: hz)
    let mem0 = footprintMB()
    interp.configure(width: w, height: h)
    if mode != .off { _ = interp.waitUntilReady(timeout: 20) }
    var arrivals: [Double] = []
    var planned: [UInt64: Double] = [:]
    let lockA = NSLock()
    let t0 = CACurrentMediaTime() + 0.05
    let end = t0 + seconds
    let cpu0 = cpuSeconds()
    var memPeak = 0.0
    let srcThread = Thread {
        var k = 0
        var rng = SystemRandomNumberGenerator()
        while true {
            var due = t0 + Double(k) / fps
            if jitter > 0 { due += Double.random(in: -jitter...jitter, using: &rng) / fps }
            if due > end { break }
            sleepUntil(due)
            let t = CACurrentMediaTime()
            let rects = src.next(time: t - t0)
            let seq = interp.ingest(base: src.fb, stride: src.stride, dirty: rects, time: t)
            let pt = interp.scheduledItems().first { $0.seq == seq && $0.kind == .real }?.time
            lockA.lock(); arrivals.append(t); if let pt { planned[seq] = pt }; lockA.unlock()
            k += 1
        }
    }
    srcThread.qualityOfService = .userInteractive
    srcThread.start()
    // Display: callback one refresh before each target, like CADisplayLink.targetTimestamp.
    var shown: [(target: Double, seq: UInt64, phase: Double?, isNew: Bool)] = []
    var j = 1
    while true {
        let target = t0 + Double(j) / hz
        if target > end + 0.2 { break }
        sleepUntil(target - Double(ProcessInfo.processInfo.environment["INTERP_LEAD"] ?? "1")! / hz)
        if let f = interp.frame(view: 0, at: target, refreshInterval: 1 / hz) {
            shown.append((target, f.seq, f.phase, f.isNew))
        }
        if j % 30 == 0 { memPeak = max(memPeak, footprintMB()) }
        j += 1
    }
    interp.drain()
    let cpu = (cpuSeconds() - cpu0) / (end + 0.2 - t0) * 100
    let s = interp.snapshot()
    // Real-frame latency: first target at which this frame (or anything newer) is on screen.
    var lat: [Double] = []
    lockA.lock(); let arr = arrivals; lockA.unlock()
    for (i, a) in arr.enumerated() {
        let seq = UInt64(i + 1)
        if let first = shown.first(where: { $0.seq > seq || ($0.seq == seq && $0.phase == nil) }) { lat.append(first.target - a) }
    }
    lat = Array(lat.dropFirst(5))
    let avgLat = lat.isEmpty ? 0 : lat.reduce(0, +) / Double(lat.count) * 1000
    let ls = lat.sorted()
    let p50 = ls.isEmpty ? 0 : ls[ls.count / 2] * 1000, p95 = ls.isEmpty ? 0 : ls[min(ls.count - 1, Int(Double(ls.count) * 0.95))] * 1000
    // Real frames vs their planned time: refreshes late (the frame's own seq first on screen).
    var lateHist: [Int: Int] = [:]
    lockA.lock(); let plan = planned; lockA.unlock()
    for (seq, pt) in plan {
        if let first = shown.first(where: { $0.seq > seq || ($0.seq == seq && $0.phase == nil) }) {
            lateHist[Int(((first.target - pt) * hz).rounded()), default: 0] += 1
        }
    }
    // Evenness: refreshes between consecutive new images on screen.
    var ivHist: [Int: Int] = [:]
    let newT = shown.filter(\.isNew).map(\.target)
    for (a, b) in zip(newT, newT.dropFirst()) { ivHist[Int(((b - a) * hz).rounded()), default: 0] += 1 }
    let ivN = max(1, ivHist.values.reduce(0, +))
    let ivText = ivHist.sorted { $0.key < $1.key }.map { "\($0.key):\(Int((Double($0.value) * 100 / Double(ivN)).rounded()))%" }.joined(separator: " ")
    let lateText = lateHist.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " ")
    // Real frames that reached the glass: each real frame due before the last pull must be shown
    // under its own seq at least once (a generated frame never takes its place).
    let lastTarget = shown.last?.target ?? 0
    let realShownSeqs = Set(shown.filter { $0.phase == nil }.map(\.seq))
    let realDue = plan.filter { $0.value < lastTarget - 1 / hz }.map(\.key)
    let realMissed = realDue.filter { !realShownSeqs.contains($0) }.count
    let changes = shown.filter(\.isNew).count
    let outFPS = Double(changes) / seconds
    let genShownByTimeline = Set(shown.filter { $0.phase != nil }.map { "\($0.seq)-\($0.phase!)" }).count
    let made = s.generatedFrames > 0 ? Double(genShownByTimeline) / Double(s.generatedFrames) * 100 : 0
    let skipped = InterpSkipReason.allCases.filter { s.skipped($0) > 0 }.map { "\($0.label):\(s.skipped($0))" }.joined(separator: ",")
    let line = String(format: "%-13@ %4dx%-4d src %4.1f→%3.0fHz %-5@ | srcfps %5.1f out %5.1f fps | pairs %3d (transl %d) gen %4d shown %4d (%5.1f%% made slot) | proc %5.2f ms (model %5.2f) %@ s=%.2f | latency avg %5.1f p50 %5.1f p95 %5.1f ms | real vs plan (refr) %@ | intervals (refr) %@ | real shown %d/%d | cpu %4.0f%% | mem +%4.0f MB | %@",
                      scenario.rawValue, w, h, fps, hz, "\(mode)", s.sourceFPS, outFPS, Int(s.pairsInterpolated), Int(s.translatedPairs),
                      Int(s.generatedFrames), genShownByTimeline, made, s.avgProcessingMs, s.avgModelMs,
                      "\(s.processingWidth)x\(s.processingHeight)", s.processingScale, avgLat, p50, p95, lateText, ivText, realDue.count - realMissed, realDue.count, cpu, max(0, memPeak - mem0), skipped)
    if !quiet { print(line) }
    interp.shutdown()
    return line
}

// MARK: - start/stop cycles

func cycles(_ n: Int) {
    func settle() { Thread.sleep(forTimeInterval: 2) }
    // Warm up allocations once.
    do {
        let i = FrameInterpolator(device: device); i.setMode(.auto); i.configure(width: 1920, height: 1080)
        _ = i.waitUntilReady(timeout: 20); i.shutdown()
    }
    settle()
    let m0 = footprintMB(), th0 = threadCount()
    let src = SyntheticSource(width: 1920, height: 1080, scenario: .movingWindow)
    var interpolatedSomething = 0
    var weakRefs: [WeakBox] = []
    let t0 = CACurrentMediaTime()
    for k in 0..<n {
        autoreleasepool {
            let noVT = ProcessInfo.processInfo.environment["INTERP_NOBACKEND"] != nil
            let i = noVT ? FrameInterpolator(device: device, backend: nil) : FrameInterpolator(device: device)
            i.setMode(.auto)
            i.setView(0, refreshRate: 60)
            i.configure(width: 1920, height: 1080)
            if k % 4 == 0 { _ = i.waitUntilReady(timeout: 5) }   // every 4th: close with a pair in flight
            var t = CACurrentMediaTime()
            for f in 0..<4 {
                t += 1.0 / 30
                i.ingest(base: src.fb, stride: src.stride, dirty: src.next(time: Double(f) / 30), time: t)
                usleep(2_000)
            }
            _ = i.frame(view: 0, at: t, refreshInterval: 1.0 / 60)
            if i.isProcessing { interpolatedSomething += 1 }
            i.shutdown()   // possibly while the job / session start is in flight
            weakRefs.append(WeakBox(i))
        }
    }
    let dt = CACurrentMediaTime() - t0
    settle()
    print("  interpolators still alive after settle: \(weakRefs.filter { $0.obj != nil }.count) of \(weakRefs.count)")
    print(String(format: "cycles %d in %.1f s: footprint %.0f → %.0f MB (Δ %+.1f MB), threads %d → %d, cycles with an in-flight pair at close: %d",
                 n, dt, m0, footprintMB(), footprintMB() - m0, th0, threadCount(), interpolatedSomething))
}

// MARK: - resize

func resizeTest() {
    let interp = FrameInterpolator(device: device)
    interp.setMode(.auto)
    interp.setView(0, refreshRate: 60)
    for (w, h) in [(1920, 1080), (2560, 1440), (1280, 720), (3840, 2160)] {
        let src = SyntheticSource(width: w, height: h, scenario: .movingWindow)
        let before = interp.snapshot()
        interp.configure(width: w, height: h)
        let tc = CACurrentMediaTime()
        var firstPairAfter: Double = -1
        var t = CACurrentMediaTime()
        for f in 0..<45 {
            t += 1.0 / 30
            sleepUntil(t)
            interp.ingest(base: src.fb, stride: src.stride, dirty: src.next(time: Double(f) / 30), time: t)
            _ = interp.frame(view: 0, at: t + 1.0 / 60, refreshInterval: 1.0 / 60)
            if firstPairAfter < 0, interp.snapshot().pairsInterpolated > before.pairsInterpolated { firstPairAfter = CACurrentMediaTime() - tc }
        }
        interp.drain()
        let s = interp.snapshot()
        print(String(format: "resize → %dx%d: pairs +%d, first interpolated pair %.0f ms after configure, warming skips %d, proc %dx%d",
                     w, h, Int(s.pairsInterpolated - before.pairsInterpolated), firstPairAfter * 1000,
                     s.skipped(.backendWarming) - before.skipped(.backendWarming), s.processingWidth, s.processingHeight))
    }
    interp.shutdown()
}

// MARK: - dispatch

switch args.count > 1 ? args[1] : "" {
case "exact":
    exact(w: Int(args[2])!, h: Int(args[3])!, scenario: Scenario(rawValue: args[4])!, mult: Int(args[5])!, outDir: args[6])
case "timing":
    _ = timing(w: Int(args[2])!, h: Int(args[3])!, scenario: Scenario(rawValue: args[4])!, fps: Double(args[5])!,
               hz: Double(args[6])!, mode: parseMode(args[7]), seconds: Double(args[8])!,
               jitter: args.count > 9 ? Double(args[9])! : 0)
case "cycles":
    cycles(Int(args[2]) ?? 200)
case "resize":
    resizeTest()
case "window":
    runWindowTest(fps: Double(args[2])!, mode: parseMode(args[3]), seconds: Double(args[4])!,
                  width: args.count > 5 ? Int(args[5])! : 2560, height: args.count > 6 ? Int(args[6])! : 1600,
                  scenario: args.count > 7 ? Scenario(rawValue: args[7])! : .movingWindow)
default:
    print("usage: see main.swift")
}

final class WeakBox { weak var obj: FrameInterpolator?; init(_ o: FrameInterpolator) { obj = o } }
