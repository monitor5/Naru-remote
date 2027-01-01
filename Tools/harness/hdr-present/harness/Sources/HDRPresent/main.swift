// HDR presentation, offscreen (hdr.md §3.3 / §6.7). The real engine decodes colourtest's synthetic
// 10-bit HEVC streams (PQ, HLG, wide-gamut SDR; `colourtest dump`), the facade's colour hook builds
// the HDR plane for a fake session, and the real MetalRenderer + MetalDesktopView present it into
// hidden windows (the screen may be locked: nothing needs to reach a display). Drawables are read
// back before presentation and compared with colourtest's independent float64 reference.
//   HDRPresent DUMPDIR            (WATCHDOG seconds from the environment, default 120)
import AppKit
import HDRFeed
@preconcurrency import Metal
import NaruCore
import NaruEngine
@testable import NaruRender
@testable import NaruSession

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let dumpDir = args.count > 1 ? args[1] : "."
let t0 = ProcessInfo.processInfo.systemUptime
func now() -> Double { ProcessInfo.processInfo.systemUptime }
func log(_ s: String) { print(String(format: "[%6.2f] ", now() - t0) + s) }
let watchdog = Double(ProcessInfo.processInfo.environment["WATCHDOG"] ?? "120") ?? 120
Thread.detachNewThread { Thread.sleep(forTimeInterval: watchdog); print("WATCHDOG: exiting"); _exit(3) }

// --- reference maths (float64) ------------------------------------------------------------
func pqOETF(_ nits: Double) -> Double {
    let m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875
    let y = pow(min(max(nits / 10000, 0), 1), m1)
    return pow((c1 + c2 * y) / (1 + c3 * y), m2)
}
func pqEOTF(_ e: Double) -> Double {
    let m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875
    let p = pow(min(max(e, 0), 1), 1 / m2)
    return 10000 * pow(max(p - c1, 0) / (c2 - c3 * p), 1 / m1)
}
func srgbDec(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
let m709to2020: [[Double]] = [[0.627403896, 0.329283038, 0.043313066],
                              [0.069097289, 0.919540395, 0.011362316],
                              [0.016391439, 0.088013308, 0.895595253]]
/// SDR BGRX pixel → PQ BT.2020 code values (0…1023, unrounded), SDR white at 203 nits.
func sdrToPQ(r: UInt8, g: UInt8, b: UInt8) -> [Double] {
    let l = [srgbDec(Double(r) / 255), srgbDec(Double(g) / 255), srgbDec(Double(b) / 255)]
    return (0..<3).map { i in 1023 * pqOETF((m709to2020[i][0] * l[0] + m709to2020[i][1] * l[1] + m709to2020[i][2] * l[2]) * 203) }
}
/// ΔE ITP (ITU-R BT.2124) between two PQ BT.2020 R'G'B' code triples (0…1023).
func deltaEITP(_ a: [Double], _ b: [Double]) -> Double {
    func ictcp(_ c: [Double]) -> [Double] {
        let lin = c.map { pqEOTF($0 / 1023) }
        let L = (1688 * lin[0] + 2146 * lin[1] + 262 * lin[2]) / 4096
        let M = (683 * lin[0] + 2951 * lin[1] + 462 * lin[2]) / 4096
        let S = (99 * lin[0] + 309 * lin[1] + 3688 * lin[2]) / 4096
        let (l, m, s) = (pqOETF(L), pqOETF(M), pqOETF(S))
        let I = 0.5 * l + 0.5 * m
        let T = (6610 * l - 13613 * m + 7003 * s) / 4096
        let P = (17933 * l - 17390 * m - 543 * s) / 4096
        return [I, T * 0.5, P]
    }
    let x = ictcp(a), y = ictcp(b)
    return 720 * sqrt(zip(x, y).map { ($0 - $1) * ($0 - $1) }.reduce(0, +))
}

// --- stream dump --------------------------------------------------------------------------
struct Dump {
    var name = "", w = 0, h = 0, path = 0
    var patches: [(name: String, x0: Int, y0: Int, x1: Int, y1: Int)] = []
    var ref: [Float] = []
    var aus: String
    init?(_ i: Int) {
        aus = "\(dumpDir)/s\(i).aus"
        guard let txt = try? String(contentsOfFile: "\(dumpDir)/s\(i).txt", encoding: .utf8),
              let data = FileManager.default.contents(atPath: "\(dumpDir)/s\(i).ref") else { return nil }
        for line in txt.split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            switch f.first {
            case "name": name = f.dropFirst().joined(separator: " ")
            case "size": w = Int(f[1])!; h = Int(f[2])!
            case "path": path = Int(f[1])!
            case "patch": patches.append((f[6...].joined(separator: " "), Int(f[2])!, Int(f[3])!, Int(f[4])!, Int(f[5])!))
            default: break
            }
        }
        ref = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
    func refCode(_ x: Int, _ y: Int) -> [Double] { (0..<3).map { Double(ref[(y * w + x) * 3 + $0]) } }
}

struct Image {
    var w: Int, h: Int, words: [UInt32]
    func pq(_ x: Int, _ y: Int) -> [Double] {
        let v = words[y * w + x]
        return [Double(v & 1023), Double((v >> 10) & 1023), Double((v >> 20) & 1023)]
    }
    /// bgra8Unorm drawable: (r, g, b)
    func rgb(_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
        let v = words[y * w + x]
        return (UInt8((v >> 16) & 255), UInt8((v >> 8) & 255), UInt8(v & 255))
    }
}

@MainActor final class Driver: NSObject, NSApplicationDelegate {
    var passes = 0, failures = 0
    func check(_ ok: Bool, _ what: String) {
        log((ok ? "PASS " : "FAIL ") + what)
        if ok { passes += 1 } else { failures += 1 }
    }
    func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    func until(_ timeout: Double, _ cond: () -> Bool) async -> Bool {
        let end = now() + timeout
        while now() < end { if cond() { return true }; await sleep(0.02) }
        return cond()
    }

    var W = 1312, H = 736
    let ox = 16, oy = 8
    /// on screen: windows visible on a real display (hdr-tests/onscreen/run.sh)
    let onscreen = CommandLine.arguments.contains("onscreen")
    var renderer: MetalRenderer!
    var images: [Int: Image] = [:]
    var want = Set<Int>()
    var windows: [NSWindow] = []

    func installReadback() {
        let device = renderer.device
        renderer.drawableHook = { [weak self] tex, viewID, cb in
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
                    let words = Array(UnsafeBufferPointer(start: buf.contents().assumingMemoryBound(to: UInt32.self), count: w * h))
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.images[viewID] = Image(w: w, h: h, words: words) } }
                }
            }
        }
    }

    func capture(_ v: MetalDesktopView) async -> Image? {
        images[v.interpolationViewID] = nil
        want.insert(v.interpolationViewID)
        v.requestRedraw()
        _ = await until(4) { self.images[v.interpolationViewID] != nil }
        return images[v.interpolationViewID]
    }

    func makeView(drawable: (Int, Int), on target: NSScreen? = nil) -> MetalDesktopView {
        let v = MetalDesktopView(renderer: renderer, keyboard: KeyboardSettings())
        let screen = target ?? NSScreen.screens.first { $0.backingScaleFactor == 2 } ?? NSScreen.main!
        let scale = screen.backingScaleFactor
        let size = NSSize(width: CGFloat(drawable.0) / scale, height: CGFloat(drawable.1) / scale)
        let f = NSRect(x: screen.frame.minX + 40, y: screen.frame.minY + 40, width: size.width, height: size.height)
        let w = NSWindow(contentRect: f, styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
        w.isReleasedWhenClosed = false
        w.alphaValue = onscreen ? 1 : 0.02
        if onscreen { w.level = .floating }
        w.contentView = v
        w.orderFrontRegardless()
        windows.append(w)
        v.remoteDesktopResized(width: W, height: H)
        return v
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        naru_set_log_level(1)
        NSApp.setActivationPolicy(.accessory)
        MetalDesktopView.readbackForTests = true
        MetalDesktopView.drawWhenHiddenForTests = true
        Task {
            defer {
                for w in windows { w.orderOut(nil) }
                log("RESULT \(passes) passed, \(failures) failed")
                exit(failures == 0 ? 0 : 1)
            }
            await run()
        }
    }

    /// Fills the desktop margins with SDR content (the remote desktop around the video).
    func paintMargins(_ fb: UnsafeMutablePointer<UInt8>, stride rb: Int) {
        for y in 0..<H {
            for x in 0..<W where x < ox || y < oy || x >= ox + 1280 || y >= oy + 720 {
                let p = fb + y * rb + x * 4
                p[0] = UInt8((x * 3) & 255); p[1] = UInt8((y * 5) & 255); p[2] = 200; p[3] = 0
            }
        }
    }

    func run() async {
        guard let r = MetalRenderer() else { check(false, "renderer"); return }
        renderer = r
        installReadback()
        if let d = Dump(0) { W = d.w + 32; H = d.h + 16 }
        if onscreen { await onScreen(); return }
        let base0 = r.device.currentAllocatedSize
        let view = makeView(drawable: (W, H))
        view.hdrCapableOverrideForTest = true
        await sleep(0.2)
        check(view.metalLayerForTest.pixelFormat == .bgra8Unorm && !view.hdrActive, "starts SDR (bgra8Unorm, sRGB)")

        for i in 0..<3 {
            guard let d = Dump(i) else { check(false, "dump \(i) missing"); continue }
            await streamTest(d, view: view, base0: base0, extended: i == 0)
        }
        await sleep(0.3)
        let after = r.device.currentAllocatedSize
        log(String(format: "Metal allocated: before %.1f MB, after all streams (HDR off) %.1f MB", Double(base0) / 1e6, Double(after) / 1e6))
    }

    func streamTest(_ d: Dump, view: MetalDesktopView, base0: Int, extended: Bool) async {
        log("== \(d.name) (engine path \(d.path))")
        guard let feed = hdrfeed_open(d.aus, UInt32(d.w), UInt32(d.h), UInt32(W), UInt32(H), UInt32(ox), UInt32(oy)) else {
            check(false, "feed open"); return
        }
        defer { hdrfeed_close(feed) }
        let sess = OpaquePointer(hdrfeed_session(feed)!)
        let fb = hdrfeed_framebuffer(feed)!
        let rb = Int(hdrfeed_stride(feed))
        paintMargins(fb, stride: rb)
        let owner = renderer.beginOwner()
        let token = renderer.setFramebuffer(owner: owner, pixels: fb, width: W, height: H, stride: rb)
        view.hdrAllowed = true
        naru_session_set_hdr_output(sess, renderer.hdrPresentationActive)
        check(view.hdrActive && view.metalLayerForTest.pixelFormat == .rgb10a2Unorm
              && view.metalLayerForTest.colorspace?.name == CGColorSpace.itur_2100_PQ
              && view.metalLayerForTest.wantsExtendedDynamicRangeContent
              && view.metalLayerForTest.edrMetadata != nil,
              "view presents HDR: rgb10a2Unorm, ITU-R 2100 PQ, EDR + HDR10 metadata")
        var all = DirtyRect(x: 0, y: 0, w: Int32(W), h: Int32(H))
        for i in 0..<hdrfeed_frames(feed) {
            guard hdrfeed_decode(feed, i) else { check(false, "decode \(i)"); return }
            renderer.upload(token: token, base: fb, stride: rb, rects: &all, count: 1, hdr: EnginePlane(sess))
        }
        var info = naru_colour_info()
        _ = naru_session_get_colour_info(sess, &info)
        let summary = withUnsafeBytes(of: info.summary) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        check(Int(info.path.rawValue) == d.path && info.hdr_output, "engine: path \(info.path.rawValue), \"\(summary)\", HDR plane produced")
        check(renderer.hdrPlaneShownForTest(), "frame on screen carries its plane copy")
        guard let img = await capture(view), img.w == W, img.h == H else { check(false, "readback"); return }

        // 1. every video pixel against the float64 reference
        var maxD = 0.0, nDiff = 0, n = 0
        for y in 0..<d.h { for x in 0..<d.w {
            let got = img.pq(x + ox, y + oy), want = d.refCode(x, y)
            for c in 0..<3 { let e = abs(got[c] - want[c].rounded()); maxD = max(maxD, e); if e != 0 { nDiff += 1 }; n += 1 }
        } }
        check(maxD <= 1, String(format: "video pixels vs float64: max %.0f PQ code(s), %.3f %% differ", maxD, 100 * Double(nDiff) / Double(n)))
        // 2. per patch (interior means): PQ code error and ΔE ITP
        var worstCode = 0.0, worstDE = 0.0, worstName = ""
        var rows: [String] = []
        for p in d.patches {
            var g = [0.0, 0.0, 0.0], w = [0.0, 0.0, 0.0], k = 0.0
            for y in stride(from: p.y0 + 8, to: p.y1 - 8, by: 2) { for x in stride(from: p.x0 + 8, to: p.x1 - 8, by: 2) {
                let a = img.pq(x + ox, y + oy), b = d.refCode(x, y)
                for c in 0..<3 { g[c] += a[c]; w[c] += b[c] }
                k += 1
            } }
            g = g.map { $0 / k }; w = w.map { $0 / k }
            let code = (0..<3).map { abs(g[$0] - w[$0]) }.max()!
            let de = deltaEITP(g, w)
            if de > worstDE { worstDE = de; worstName = p.name }
            worstCode = max(worstCode, code)
            rows.append(String(format: "%@ %.0f/%.0f/%.0f", p.name, w[0], w[1], w[2]))
        }
        log("   patches (reference PQ codes R/G/B): " + rows.prefix(10).joined(separator: ", "))
        check(worstCode <= 0.6 && worstDE < 1, String(format: "20 patches: worst mean error %.2f PQ code, worst ΔE ITP %.3f (%@)", worstCode, worstDE, worstName))
        // 3. SDR desktop around the video: re-encoded to PQ with white at 203 nits
        var maxS = 0.0
        for y in stride(from: 0, to: H, by: 3) { for x in stride(from: 0, to: W, by: 3) where x < ox || y < oy || x >= ox + d.w || y >= oy + d.h {
            let p = fb + y * rb + x * 4
            let want = sdrToPQ(r: p[2], g: p[1], b: p[0]), got = img.pq(x, y)
            for c in 0..<3 { maxS = max(maxS, abs(got[c] - want[c].rounded())) }
        } }
        check(maxS <= 1, String(format: "SDR desktop pixels around the video → PQ (203 nits white): max %.0f code(s)", maxS))

        guard extended else { await sdrSwitch(view, feed: feed, fb: fb, stride: rb, token: token, sess: sess); return }

        // 4. SDR over HDR: a "window" drawn over the video after it was decoded
        let win = (x: ox + 400, y: oy + 100, w: 300, h: 260)
        for y in win.y..<(win.y + win.h) { for x in win.x..<(win.x + win.w) {
            let p = fb + y * rb + x * 4
            p[0] = UInt8((x * 7) & 255); p[1] = UInt8((y * 3) & 255); p[2] = UInt8((x + y) & 255)
        } }
        var wr = DirtyRect(x: Int32(win.x), y: Int32(win.y), w: Int32(win.w), h: Int32(win.h))
        renderer.upload(token: token, base: fb, stride: rb, rects: &wr, count: 1, hdr: EnginePlane(sess))
        guard let img2 = await capture(view) else { check(false, "readback 2"); return }
        var maxW = 0.0, maxV = 0.0
        for y in 0..<d.h { for x in 0..<d.w {
            let fx = x + ox, fy = y + oy
            let got = img2.pq(fx, fy)
            if fx >= win.x, fx < win.x + win.w, fy >= win.y, fy < win.y + win.h {
                let p = fb + fy * rb + fx * 4
                let want = sdrToPQ(r: p[2], g: p[1], b: p[0])
                for c in 0..<3 { maxW = max(maxW, abs(got[c] - want[c].rounded())) }
            } else {
                let want = d.refCode(x, y)
                for c in 0..<3 { maxV = max(maxV, abs(got[c] - want[c].rounded())) }
            }
        } }
        check(maxW <= 1 && maxV <= 1, String(format: "SDR window over the HDR video: window %.0f code(s) vs SDR→PQ, video around it %.0f vs float64", maxW, maxV))

        // 5. scaled view: bilinear on composited texels
        await scaledTest(feed: feed, fb: fb, stride: rb, sess: sess)

        // 6. a second view on an SDR display: same desktop, plain sRGB
        let sdrView = makeView(drawable: (W, H))
        sdrView.hdrCapableOverrideForTest = false
        sdrView.hdrAllowed = true
        await sleep(0.1)
        let a = await capture(view), b = await capture(sdrView)
        var sdrExact = b != nil && !sdrView.hdrActive && sdrView.metalLayerForTest.pixelFormat == .bgra8Unorm
        if let b { for y in stride(from: 0, to: H, by: 2) { for x in stride(from: 0, to: W, by: 2) {
            let p = fb + y * rb + x * 4
            if b.rgb(x, y) != (p[2], p[1], p[0]) { sdrExact = false }
        } } }
        let hdrSame = a.map { $0.words == img2.words } ?? false
        check(sdrExact && hdrSame, "two views, one renderer: HDR view unchanged, SDR-display view = the tone-mapped framebuffer byte for byte (\(sdrView.hdrStateDescription))")
        sdrView.teardown()
        windows.last?.orderOut(nil)

        // 7. interpolation is off while a view presents HDR
        renderer.setFrameInterpolation(.fixed(2))
        check(renderer.interpolationUnavailableReason() == "off (10-bit / HDR stream)" || !FrameInterpolator.isAvailable,
              "interpolation off while HDR: \(renderer.interpolationUnavailableReason() ?? "running")")

        // 8. idle: nothing changes → the display link stops (HDR adds no idle work)
        _ = await until(2) { view.isDisplayLinkPaused }
        check(view.isDisplayLinkPaused, "idle in HDR mode: display link paused")
        let allocHDR = renderer.device.currentAllocatedSize
        let texHDR = renderer.hdrPlaneTextureCountForTest()

        await sdrSwitch(view, feed: feed, fb: fb, stride: rb, token: token, sess: sess)
        renderer.setFrameInterpolation(.off)
        await sleep(0.3)
        let allocSDR = renderer.device.currentAllocatedSize
        log(String(format: "   Metal allocated: HDR on %.1f MB, after HDR off %.1f MB (plane copies %.1f MB freed)",
                   Double(allocHDR) / 1e6, Double(allocSDR) / 1e6, Double(allocHDR - allocSDR) / 1e6))
        check(texHDR == 2 && renderer.hdrPlaneTextureCountForTest() == 0,
              "plane textures: \(texHDR) while HDR (one per buffer), \(renderer.hdrPlaneTextureCountForTest()) after HDR ends")

        // 9. back to HDR without a reconnect: SDR-in-PQ at once (no flash), HDR again with the next frames
        view.hdrAllowed = true
        naru_session_set_hdr_output(sess, renderer.hdrPresentationActive)
        if let first = await capture(view) {
            var maxF = 0.0
            for y in stride(from: 0, to: H, by: 3) { for x in stride(from: 0, to: W, by: 3) {
                let p = fb + y * rb + x * 4
                let want = sdrToPQ(r: p[2], g: p[1], b: p[0])
                for c in 0..<3 { maxF = max(maxF, abs(first.pq(x, y)[c] - want[c].rounded())) }
            } }
            check(maxF <= 1, String(format: "re-enabled: first frame is the SDR picture in PQ (max %.0f code), no black frame", maxF))
        }
        for i in 0..<hdrfeed_frames(feed) {
            _ = hdrfeed_decode(feed, i)
            renderer.upload(token: token, base: fb, stride: rb, rects: &all, count: 1, hdr: EnginePlane(sess))
        }
        if let again = await capture(view) {
            var maxA = 0.0
            for y in stride(from: 0, to: d.h, by: 2) { for x in stride(from: 0, to: d.w, by: 2) {
                let want = d.refCode(x, y), got = again.pq(x + ox, y + oy)
                for c in 0..<3 { maxA = max(maxA, abs(got[c] - want[c].rounded())) }
            } }
            check(maxA <= 1, String(format: "HDR again after the next frames: max %.0f code vs float64", maxA))
        }
        // 10. profile OFF: the engine never produces the plane, the view stays SDR
        naru_session_set_hdr_mode(sess, NARU_HDR_OFF)
        view.hdrAllowed = false
        naru_session_set_hdr_output(sess, renderer.hdrPresentationActive)
        _ = hdrfeed_decode(feed, 0)
        var lockP = naru_hdr_plane()
        let hasPlane = naru_session_lock_hdr_plane(sess, &lockP, false)
        if hasPlane { naru_session_unlock_hdr_plane(sess) }
        _ = naru_session_get_colour_info(sess, &info)
        let s2 = withUnsafeBytes(of: info.summary) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        check(!hasPlane && !info.hdr_output && !view.hdrActive, "profile off: no plane, view SDR, HUD \"\(s2)\"")
        naru_session_set_hdr_mode(sess, NARU_HDR_AUTO)
    }

    /// On a real display (screen unlocked): the built-in XDR panel grants EDR headroom to the PQ
    /// layer, presented drawables match the reference, the view follows a move to an SDR display
    /// and back. A small window (the stream is dumped at 640×360), ~25 s.
    func onScreen() async {
        guard let xdr = NSScreen.screens.first(where: { $0.maximumPotentialExtendedDynamicRangeColorComponentValue > 1 }),
              let d = Dump(0), let feed = hdrfeed_open(d.aus, UInt32(d.w), UInt32(d.h), UInt32(W), UInt32(H), UInt32(ox), UInt32(oy))
        else { check(false, "needs an EDR display and the dump"); return }
        defer { hdrfeed_close(feed) }
        let sess = OpaquePointer(hdrfeed_session(feed)!)
        let fb = hdrfeed_framebuffer(feed)!, rb = Int(hdrfeed_stride(feed))
        paintMargins(fb, stride: rb)
        var presented = 0
        renderer.presentedHandler = { t, _ in if t > 0 { DispatchQueue.main.async { presented += 1 } } }
        let view = makeView(drawable: (W, H), on: xdr)
        let owner = renderer.beginOwner()
        let token = renderer.setFramebuffer(owner: owner, pixels: fb, width: W, height: H, stride: rb)
        view.hdrAllowed = true
        naru_session_set_hdr_output(sess, renderer.hdrPresentationActive)
        var all = DirtyRect(x: 0, y: 0, w: Int32(W), h: Int32(H))
        for i in 0..<hdrfeed_frames(feed) {
            _ = hdrfeed_decode(feed, i)
            renderer.upload(token: token, base: fb, stride: rb, rects: &all, count: 1, hdr: EnginePlane(sess))
        }
        check(view.hdrActive, "on \(xdr.localizedName): view presents HDR (potential headroom \(xdr.maximumPotentialExtendedDynamicRangeColorComponentValue))")
        var granted: CGFloat = 1
        for _ in 0..<30 {
            view.requestRedraw()
            await sleep(0.1)
            granted = max(granted, xdr.maximumExtendedDynamicRangeColorComponentValue)
        }
        check(granted > 1.05, String(format: "EDR headroom granted by the system: %.2f", granted))
        check(presented > 0, "\(presented) drawables reached the display")
        if let img = await capture(view) {
            var maxD = 0.0
            for y in stride(from: 0, to: d.h, by: 2) { for x in stride(from: 0, to: d.w, by: 2) {
                let got = img.pq(x + ox, y + oy), want = d.refCode(x, y)
                for c in 0..<3 { maxD = max(maxD, abs(got[c] - want[c].rounded())) }
            } }
            check(maxD <= 1, String(format: "presented drawable vs float64: max %.0f PQ code", maxD))
        }
        if let wid = view.window?.windowNumber {
            let shot = "\(dumpDir)/../onscreen-shot.png"
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-o", "-l", "\(wid)", shot]
            try? p.run(); p.waitUntilExit()
            log("screenshot (SDR capture, for eyes only): \(shot)")
        }
        if let sdr = NSScreen.screens.first(where: { $0.maximumPotentialExtendedDynamicRangeColorComponentValue <= 1 }), let w = view.window {
            let home = w.frame
            w.setFrameOrigin(NSPoint(x: sdr.frame.midX - home.width / 2, y: sdr.frame.midY - home.height / 2))
            let moved = await until(3) { !view.hdrActive }
            check(moved && view.metalLayerForTest.pixelFormat == .bgra8Unorm, "moved to \(sdr.localizedName): SDR layer (\(view.hdrStateDescription))")
            w.setFrameOrigin(home.origin)
            let back = await until(3) { view.hdrActive }
            check(back, "moved back to \(xdr.localizedName): HDR again")
        } else {
            log("no SDR display connected: move test skipped")
        }
        log("holding 8 s for a visual check (small HDR patch area: top two rows of the window)")
        await sleep(8)
        view.teardown()
    }

    /// HDR → SDR (display without headroom / profile off): the same desktop as the engine's
    /// tone-mapped SDR, without new frames, byte for byte.
    func sdrSwitch(_ view: MetalDesktopView, feed: OpaquePointer, fb: UnsafeMutablePointer<UInt8>, stride rb: Int,
                   token: UInt64, sess: OpaquePointer) async {
        view.hdrAllowed = false
        naru_session_set_hdr_output(sess, renderer.hdrPresentationActive)
        let l = view.metalLayerForTest
        guard let img = await capture(view) else { check(false, "readback SDR"); return }
        var exact = true
        for y in 0..<H { for x in 0..<W {
            let p = fb + y * rb + x * 4
            if img.rgb(x, y) != (p[2], p[1], p[0]) { exact = false }
        } }
        check(!view.hdrActive && l.pixelFormat == .bgra8Unorm && l.colorspace?.name == CGColorSpace.sRGB
              && !l.wantsExtendedDynamicRangeContent && l.edrMetadata == nil && exact && !renderer.hdrPresentationActive,
              "back to SDR without new frames: bgra8Unorm + sRGB, drawable = framebuffer byte for byte")
    }

    /// A view smaller than the desktop (smooth scaling): bilinear filtering of composited texels.
    func scaledTest(feed: OpaquePointer, fb: UnsafeMutablePointer<UInt8>, stride rb: Int, sess: OpaquePointer) async {
        let dw = W * 3 / 4, dh = H * 3 / 4
        let v = makeView(drawable: (dw, dh))
        v.hdrCapableOverrideForTest = true
        v.hdrAllowed = true
        await sleep(0.1)
        guard let img = await capture(v), img.w == dw, img.h == dh else { check(false, "scaled readback"); return }
        // reference: composite every texel (plane word valid and SDR equal → plane, else SDR→PQ)
        var p = naru_hdr_plane()
        guard naru_session_lock_hdr_plane(sess, &p, false), let texels = p.texels else { check(false, "plane"); return }
        var comp = [[Double]](repeating: [0, 0, 0], count: W * H)
        for y in 0..<H { for x in 0..<W {
            let w0 = texels[y * Int(p.stride) + 2 * x], w1 = texels[y * Int(p.stride) + 2 * x + 1]
            let px = fb + y * rb + x * 4
            let bgrx = UInt32(px[0]) | UInt32(px[1]) << 8 | UInt32(px[2]) << 16
            if w0 >> 30 == 3, w1 & 0xFFFFFF == bgrx {
                comp[y * W + x] = [Double(w0 & 1023), Double((w0 >> 10) & 1023), Double((w0 >> 20) & 1023)]
            } else {
                comp[y * W + x] = sdrToPQ(r: px[2], g: px[1], b: px[0])
            }
        } }
        naru_session_unlock_hdr_plane(sess)
        let fit = FitGeometry.fit(remoteWidth: W, remoteHeight: H, drawableWidth: dw, drawableHeight: dh)
        var maxE = 0.0
        for y in stride(from: fit.y + 1, to: fit.y + fit.height - 1, by: 2) { for x in stride(from: fit.x + 1, to: fit.x + fit.width - 1, by: 2) {
            let tx = (Double(x - fit.x) + 0.5) / Double(fit.width) * Double(W) - 0.5
            let ty = (Double(y - fit.y) + 0.5) / Double(fit.height) * Double(H) - 0.5
            let x0 = Int(tx.rounded(.down)), y0 = Int(ty.rounded(.down))
            let ax = tx - Double(x0), ay = ty - Double(y0)
            func c(_ xx: Int, _ yy: Int) -> [Double] { comp[min(max(yy, 0), H - 1) * W + min(max(xx, 0), W - 1)] }
            let a = c(x0, y0), b = c(x0 + 1, y0), cc = c(x0, y0 + 1), dd = c(x0 + 1, y0 + 1)
            let got = img.pq(x, y)
            for k in 0..<3 {
                let top: Double = a[k] * (1 - ax) + b[k] * ax
                let bottom: Double = cc[k] * (1 - ax) + dd[k] * ax
                let want: Double = top * (1 - ay) + bottom * ay
                maxE = max(maxE, abs(got[k] - want))
            }
        } }
        check(maxE <= 1.5, String(format: "scaled view (%dx%d, bilinear on composited texels): max %.2f PQ code vs reference", dw, dh, maxE))
        v.teardown()
        windows.last?.orderOut(nil)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let driver = Driver()
    app.delegate = driver
    withExtendedLifetime(driver) { app.run() }
}

/// The renderer takes the HDR plane through `HDRPlaneSource` (the app's RDPSession is one);
/// here it wraps the feed's engine session directly.
final class EnginePlane: HDRPlaneSource {
    let h: OpaquePointer
    init(_ h: OpaquePointer) { self.h = h }
    func lockPlane() -> HDRPlaneView? {
        var p = naru_hdr_plane()
        guard naru_session_lock_hdr_plane(h, &p, true) else { return nil }
        return HDRPlaneView(texels: p.texels, width: p.width, height: p.height, stride: p.stride,
                            dirty: DirtyRect(x: p.dirty.x, y: p.dirty.y, w: p.dirty.w, h: p.dirty.h))
    }
    func unlockPlane() { naru_session_unlock_hdr_plane(h) }
}
