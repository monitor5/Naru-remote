// `regionbench pixels [dump=FILE ...]`: end-to-end copy check, headless. A real MetalRenderer
// (no window, no draws) is fed frame after frame — the frame rectangle lists of recorded sessions
// (NARU_REGION_DUMP: the `mine` side of each frame's first catchUp call) and synthetic scrolling /
// video tile sequences — while a CPU framebuffer gets fresh random pixels in exactly those
// rectangles. After every upload the published buffer must equal the framebuffer pixel for pixel
// (the double-buffer catch-up is what keeps the alternate buffer current), with
// catchUpRegion (NARU_REGION_V2=1) and with catchUpReference (=0).
import CoreVideo
import Foundation
import NaruEngine
@testable import NaruRender
@testable import NaruSession

func pixelSequences(_ dumps: [String]) -> [(String, [[DirtyRect]])] {
    var out: [(String, [[DirtyRect]])] = []
    for path in dumps {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
        let lines = text.split(separator: "\n")
        var frames: [[DirtyRect]] = []
        for (i, line) in lines.enumerated() where i % 2 == 0 {        // first call: stale | mine
            let mine = line.split(separator: "|", omittingEmptySubsequences: false)[1]
            frames.append(mine.split(separator: ";").map { p in
                let v = p.split(separator: ",").map { Int32($0)! }
                return DirtyRect(x: v[0], y: v[1], w: v[2], h: v[3])
            })
        }
        out.append(((path as NSString).lastPathComponent, frames))
    }
    var g = RNG(s: 7)
    // scrolling: a 64-px-tile band 6 tiles high moving down one tile row per frame, 30 tiles wide
    var scroll: [[DirtyRect]] = []
    for f in 0..<240 {
        var fr: [DirtyRect] = []
        for r in 0..<6 { for c in 0..<30 { fr.append(DirtyRect(x: Int32(c * 64), y: Int32(((f + r) % 17) * 64), w: 64, h: 64)) } }
        scroll.append(fr)
    }
    out.append(("synthetic scroll (180 tiles/frame)", scroll))
    // video: a 16×9-tile window, 0–20 % of its tiles unchanged per frame, mixed orders,
    // plus an occasional repeated tile (overlapping input)
    var video: [[DirtyRect]] = []
    for f in 0..<240 {
        var fr: [DirtyRect] = []
        let skip = g.int(5)
        for r in 0..<9 { for c in 0..<16 where g.int(10) >= skip {
            fr.append(DirtyRect(x: Int32(256 + c * 64), y: Int32(128 + r * 64), w: 64, h: 64))
        } }
        if f % 3 == 1 { fr.reverse() }
        if f % 3 == 2 { for i in stride(from: fr.count - 1, to: 0, by: -1) { fr.swapAt(i, g.int(i + 1)) } }
        if f % 7 == 0, let t = fr.first { fr.append(t) }
        if f % 11 == 0 { fr.append(DirtyRect(x: 0, y: 0, w: 1920, h: 1080)) }   // full refresh
        video.append(fr)
    }
    out.append(("synthetic video (≤144 tiles/frame)", video))
    // missing tiles across the whole screen (stale bounding boxes after > 64 rectangles)
    var sparse: [[DirtyRect]] = []
    for _ in 0..<240 {
        var fr: [DirtyRect] = []
        for r in 0..<17 { for c in 0..<30 where g.int(4) == 0 { fr.append(DirtyRect(x: Int32(c * 64), y: Int32(r * 64), w: 64, h: r == 16 ? 56 : 64)) } }
        sparse.append(fr)
    }
    out.append(("synthetic sparse (~25 % of 510 tiles)", sparse))
    return out
}

/// Forced in-flight replay (deferred-upload flush, architecture.md §6 bug 6): every `holdEvery`
/// frames a simulated draw holds the shown buffer across two uploads, so the second one finds its
/// back buffer in flight and is deferred; the hold is then released through the GPU-completion
/// path and nothing else is uploaded until the flush has published the deferred frame. 0: off.
nonisolated(unsafe) var holdEvery = 0
nonisolated(unsafe) var holdStats = (deferred: UInt64(0), flushed: UInt64(0), inFlightWrites: UInt64(0), waitMs: [Double]())

/// Returns (frames, differing pixels summed over all frames, final buffer checksum).
func replay(_ frames: [[DirtyRect]], v2: Bool, seed: UInt64) -> (Int, Int, UInt64) {
    MetalRenderer.regionV2 = v2
    guard let r = MetalRenderer() else { print("no Metal device"); exit(1) }
    var w = 1920, h = 1080
    for f in frames { for q in f { w = max(w, Int(q.x + q.w)); h = max(h, Int(q.y + q.h)) } }
    let stride = w * 4
    let fb = UnsafeMutablePointer<UInt8>.allocate(capacity: stride * h)
    defer { fb.deallocate() }
    var g = RNG(s: seed)
    for i in 0..<(stride * h) { fb[i] = UInt8(truncatingIfNeeded: g.next()) }
    let owner = r.beginOwner()
    let token = r.setFramebuffer(owner: owner, pixels: fb, width: w, height: h, stride: stride)
    var bad = 0
    var sum: UInt64 = 0
    var held: MetalRenderer.Slot?
    for (i, f) in frames.enumerated() {
        if holdEvery > 0, i % holdEvery == 0, held == nil {
            pthread_mutex_lock(r.mutex)
            let d = r.desktop!
            held = d.regions[0].slots[d.front]
            held!.inFlight += 1
            pthread_mutex_unlock(r.mutex)
        }
        for q in f {
            let v = UInt8(truncatingIfNeeded: g.next())
            for y in Int(q.y)..<Int(q.y + q.h) {
                let row = fb + y * stride
                for x in Int(q.x)..<Int(q.x + q.w) { row[x * 4] = v; row[x * 4 + 1] = UInt8(truncatingIfNeeded: x); row[x * 4 + 2] = UInt8(truncatingIfNeeded: y); row[x * 4 + 3] = 255 }
            }
        }
        let deferred0 = r.uploadWaitStats().deferred
        f.withUnsafeBufferPointer { r.upload(token: token, base: fb, stride: stride, rects: $0.baseAddress!, count: f.count) }
        if let h = held, i % holdEvery == 1 {
            // this upload was deferred: the GPU lets go, the server stays quiet until the flush
            let wasDeferred = r.uploadWaitStats().deferred > deferred0
            pthread_mutex_lock(r.mutex); let flushed0 = r.deferredFlushes; pthread_mutex_unlock(r.mutex)
            let t0 = DispatchTime.now().uptimeNanoseconds
            r.releaseInFlight(h)
            held = nil
            if wasDeferred {
                holdStats.deferred += 1
                while true {
                    pthread_mutex_lock(r.mutex); let fl = r.deferredFlushes; pthread_mutex_unlock(r.mutex)
                    if fl > flushed0 { holdStats.flushed += 1; break }
                    if DispatchTime.now().uptimeNanoseconds - t0 > 1_000_000_000 { break }   // not flushed: counted as differing px below
                    usleep(100)
                }
                holdStats.waitMs.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
            }
        }
        guard let cur = r.frameHistory()?.current else { print("no frame"); exit(1) }
        let pb = cur.pixelBuffer
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        sum = 0
        for y in 0..<h {
            let a = base + y * bpr, b = fb + y * stride
            if memcmp(a, b, stride) != 0 {
                for x in 0..<w where memcmp(a + 4 * x, b + 4 * x, 4) != 0 { bad += 1 }
            }
            for x in Swift.stride(from: 0, to: stride, by: 64) { sum = sum &* 31 &+ UInt64(a[x]) }
        }
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)
    }
    if let h = held { r.releaseInFlight(h) }
    holdStats.inFlightWrites += r.uploadWaitStats().inFlightWrites
    return (frames.count, bad, sum)
}

func runPixels(_ dumps: [String]) {
    var allZero = true
    for (name, frames) in pixelSequences(dumps) where !frames.isEmpty {
        let a = replay(frames, v2: true, seed: 99)
        let b = replay(frames, v2: false, seed: 99)
        if a.1 != 0 || b.1 != 0 || a.2 != b.2 { allZero = false }
        print(name.padding(toLength: 40, withPad: " ", startingAt: 0)
              + " frames \(a.0)  differing px: V2=1 \(a.1)  V2=0 \(b.1)  buffers equal: \(a.2 == b.2)")
    }
    // The same sequences with a simulated draw holding the shown buffer every 5th frame.
    holdEvery = 5
    for (name, frames) in pixelSequences(dumps) where !frames.isEmpty {
        holdStats = (0, 0, 0, [])
        let a = replay(frames, v2: true, seed: 99)
        let ok = a.1 == 0 && holdStats.deferred > 0 && holdStats.flushed == holdStats.deferred && holdStats.inFlightWrites == 0
        if !ok { allZero = false }
        let w = holdStats.waitMs.sorted()
        print(("held " + name).padding(toLength: 40, withPad: " ", startingAt: 0)
              + " frames \(a.0)  differing px: \(a.1)  deferred \(holdStats.deferred) flushed \(holdStats.flushed)"
              + String(format: " (release→flush p50 %.2f ms max %.2f)", w.isEmpty ? 0 : w[w.count / 2], w.last ?? 0)
              + "  inFlightWrites \(holdStats.inFlightWrites)")
    }
    holdEvery = 0
    print(allZero ? "PIXELS OK" : "PIXELS MISMATCH")
}
