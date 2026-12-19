// UploadBench: cost of MetalRenderer.upload per frame for typical rectangle patterns, and an exact
// check (published buffer == framebuffer after every upload). Prints one RESULT line per pattern.
import Foundation
import CoreVideo
import Metal
import QuartzCore
import NaruCore
import NaruEngine
@testable import NaruRender
@testable import NaruSession

func threadCPU() -> Double {
    var info = thread_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
    let port = mach_thread_self()
    defer { mach_port_deallocate(mach_task_self_, port) }
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(port, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
    }
    return Double(info.user_time.seconds + info.system_time.seconds) * 1e3
        + Double(info.user_time.microseconds + info.system_time.microseconds) / 1e3
}
func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

let args = Dictionary(uniqueKeysWithValues: CommandLine.arguments.dropFirst().compactMap { a -> (String, String)? in
    let p = a.split(separator: "=", maxSplits: 1); return p.count == 2 ? (String(p[0]), String(p[1])) : nil })
let W = Int(args["w"] ?? "3840")!, H = Int(args["h"] ?? "2160")!
let frames = Int(args["frames"] ?? "200")!
let check = (args["check"] ?? "1") == "1"
let patterns = (args["patterns"] ?? "full,video,small,mixed,random").split(separator: ",").map(String.init)

func rects(_ p: String, _ t: Int) -> [DirtyRect] {
    func r(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> DirtyRect { DirtyRect(x: Int32(x), y: Int32(y), w: Int32(w), h: Int32(h)) }
    switch p {
    case "full": return [r(0, 0, W, H)]
    case "video":   // 1280x720 window at (200,150) as 64x64 tiles (GFX tile grid), every frame
        var out: [DirtyRect] = []
        for ty in stride(from: 128, to: 128 + 768, by: 64) { for tx in stride(from: 192, to: 192 + 1280, by: 64) { out.append(r(tx, ty, 64, 64)) } }
        return out
    case "small":
        let a = (t * 37) % (W - 400), b = (t * 23) % (H - 300)
        return [r(a, b, 2, 18), r(40, b + 30, 700, 18), r(a + 50, b + 60, 300, 200)]
    case "mixed":   // alternate video tiles and small updates (the catch-up is not covered half the time)
        return t % 2 == 0 ? rects("video", t) : rects("small", t)
    default:        // random, overlapping
        var g = LCG(seed: UInt64(t) &* 2654435761 &+ 1)
        return (0..<Int.random(in: 1...90, using: &g)).map { _ in
            let w = Int.random(in: 1...600, using: &g), h = Int.random(in: 1...400, using: &g)
            return r(Int.random(in: 0..<(W - w), using: &g), Int.random(in: 0..<(H - h), using: &g), w, h)
        }
    }
}

struct LCG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state ^ (state >> 29) }
}

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return Double(info.phys_footprint) / 1_048_576
}

// mode=interp-release: footprint of an interpolator at work, after shutdown, and after a restart.
if args["mode"] == "interp-release", #available(macOS 26.0, *) {
    guard let dev = MTLCreateSystemDefaultDevice() else { exit(1) }
    let m0 = footprintMB()
    let fi = FrameInterpolator(device: dev)
    fi.setMode(.auto)
    fi.configure(width: W, height: H)
    let ready = fi.waitUntilReady(timeout: 20)
    fi.setView(1, refreshRate: 120)
    // 90 frames of a moving block at 30 fps so pairs run and the pools fill as in a session
    let st = W * 4
    let px = UnsafeMutableRawPointer.allocate(byteCount: st * H, alignment: 64)
    memset(px, 0x30, st * H)
    let t0 = CACurrentMediaTime()
    for f in 0..<90 {
        let x = 100 + f * 12, y = 200 + f * 4
        for row in y..<(y + 300) { memset(px + row * st + x * 4, Int32(0x80 + f), 400 * 4) }
        let dirty = [InterpRect(x: x - 12, y: y - 4, width: 412, height: 304)]
        _ = fi.ingest(base: px, stride: st, dirty: dirty, time: t0 + Double(f) / 30)
        var tt = 0.0
        while tt < 1.0 / 30 { _ = fi.frame(view: 1, at: CACurrentMediaTime(), refreshInterval: 1.0 / 120); Thread.sleep(forTimeInterval: 1.0 / 120); tt += 1.0 / 120 }
    }
    fi.drain()
    let st1 = fi.snapshot()
    print("pairs/generated:", st1.generatedFrames, "errors:", st1.lastError ?? "-")
    let m1 = footprintMB()
    fi.shutdown()
    Thread.sleep(forTimeInterval: 3)
    print(String(format: "footprint 3 s after shutdown : %.0f MB", footprintMB()))
    Thread.sleep(forTimeInterval: Double(args["wait"] ?? "5")!)
    let m2 = footprintMB()
    // a new user starts it again
    let fi2 = FrameInterpolator(device: dev); fi2.setMode(.auto); fi2.configure(width: W, height: H)
    let ready2 = fi2.waitUntilReady(timeout: 20)
    let m3 = footprintMB()
    print(String(format: "RESULT interp-memory %dx%d ready=%d base=%.0f MB in_use=%.0f MB after_shutdown+wait=%.0f MB restarted_ready=%d %.0f MB",
                 W, H, ready ? 1 : 0, m0, m1, m2, ready2 ? 1 : 0, m3))
    exit(0)
}

if args["mode"] == "catchup" {
    var tot = 0.0, kept = 0
    for t in 0..<200 {
        let a = rects("random", t), b = rects("random", t + 1)
        let s0 = now()
        kept += MetalRenderer.catchUp(Array(a.prefix(64)), coveredBy: b).count
        tot += now() - s0
    }
    print(String(format: "RESULT catchUp mean %.4f ms kept=%d", tot / 200, kept))
    exit(0)
}
guard let renderer = MetalRenderer() else { print("FAIL no renderer"); exit(1) }
// multi=1: two side-by-side "monitors" of W/2 x H kept as separate textures (multimon.md §14 path)
let multi = args["multi"] == "1"
if multi {
    MetalRenderer.forcePerMonitorTextures = true
    renderer.setMultiMonitor(true)
    renderer.planMonitors([1: PixelRect(x: 0, y: 0, width: W / 2, height: H),
                           2: PixelRect(x: W / 2, y: 0, width: W - W / 2, height: H)], primaryKey: 1)
}
let fbStride = W * 4
let fb = UnsafeMutablePointer<UInt8>.allocate(capacity: fbStride * H)
memset(fb, 0x40, fbStride * H)
let owner = renderer.beginOwner()
let token = renderer.setFramebuffer(owner: owner, pixels: fb, width: W, height: H, stride: fbStride)
var failures = 0
for p in patterns {
    var wall = 0.0, cpu = 0.0, mism = 0, n = 0
    for t in 0..<frames {
        let rs = rects(p, t)
        // paint the frame into the framebuffer (outside the timed part)
        for q in rs {
            let v = UInt8(truncatingIfNeeded: t &* 31 &+ Int(q.x))
            for y in Int(q.y)..<Int(q.y + q.h) { memset(fb + y * fbStride + Int(q.x) * 4, Int32(v), Int(q.w) * 4) }
        }
        let w0 = now(), c0 = threadCPU()
        rs.withUnsafeBufferPointer { renderer.upload(token: token, base: fb, stride: fbStride, rects: $0.baseAddress!, count: rs.count) }
        let w1 = now(), c1 = threadCPU()
        if t >= 5 { wall += w1 - w0; cpu += c1 - c0; n += 1 }
        if check, multi {
            for (rr, pb) in renderer.publishedRegionsForTest() {
                CVPixelBufferLockBaseAddress(pb, .readOnly)
                let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
                let bpr = CVPixelBufferGetBytesPerRow(pb)
                for y in 0..<rr.height where memcmp(base + y * bpr, fb + (rr.y + y) * fbStride + rr.x * 4, rr.width * 4) != 0 { mism += 1 }
                CVPixelBufferUnlockBaseAddress(pb, .readOnly)
            }
        } else if check, let h = renderer.frameHistory() {
            let pb = h.current.pixelBuffer
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<H where memcmp(base + y * bpr, fb + y * fbStride, W * 4) != 0 { mism += 1 }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        }
    }
    if mism > 0 { failures += 1 }
    #if COPY_COUNT
    print(String(format: "  copied %.2f MB/frame, parallel copies %d", Double(MetalRenderer.copiedBytesForTest) / Double(frames) / 1e6, MetalRenderer.copiedParallelForTest))
    MetalRenderer.copiedBytesForTest = 0; MetalRenderer.copiedParallelForTest = 0
    #endif
    print(String(format: "RESULT %@%@ %dx%d frames=%d upload_wall_ms=%.3f upload_cpu_ms=%.3f mismatched_rows=%d",
                 p, multi ? "(2 regions)" : "", W, H, n, wall / Double(n), cpu / Double(n), mism))
}
print(failures == 0 ? "PASS" : "FAIL")
exit(failures == 0 ? 0 : 2)
