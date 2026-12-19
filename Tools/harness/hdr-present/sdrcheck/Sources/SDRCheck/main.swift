// SDR presentation regression for the HDR step (hdr.md §6.7). One deterministic synthetic desktop
// (gradients, sRGB patches, 1-px lines, noise) through MetalRenderer + MetalDesktopView into hidden
// windows at 1:1, downscaled (smooth and nearest) and upscaled; every drawable is read back and
// hashed. Built twice: against the renderer before the HDR step (sdrcheck-base) and the tree
// (sdrcheck-new); the hash lines must be identical. Also checks the 1:1 drawable equals the
// framebuffer and the layer is bgra8Unorm tagged sRGB.
import AppKit
@preconcurrency import Metal
import NaruCore
import NaruEngine
@testable import NaruRender
@testable import NaruSession

setvbuf(stdout, nil, _IOLBF, 0)
Thread.detachNewThread { Thread.sleep(forTimeInterval: 60); print("WATCHDOG"); _exit(3) }

@MainActor final class Driver: NSObject, NSApplicationDelegate {
    let W = 1600, H = 1000
    var renderer: MetalRenderer!
    var images: [Int: [UInt32]] = [:]
    var want = Set<Int>()
    var failures = 0

    func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    func capture(_ v: MetalDesktopView) async -> [UInt32]? {
        images[v.interpolationViewID] = nil
        want.insert(v.interpolationViewID)
        v.requestRedraw()
        let end = ProcessInfo.processInfo.systemUptime + 4
        while images[v.interpolationViewID] == nil, ProcessInfo.processInfo.systemUptime < end { await sleep(0.02) }
        return images[v.interpolationViewID]
    }

    func view(_ dw: Int, _ dh: Int) -> MetalDesktopView {
        let v = MetalDesktopView(renderer: renderer, keyboard: KeyboardSettings())
        let screen = NSScreen.screens.first { $0.backingScaleFactor == 2 } ?? NSScreen.main!
        let s = screen.backingScaleFactor
        let w = NSWindow(contentRect: NSRect(x: screen.frame.minX + 30, y: screen.frame.minY + 30,
                                             width: CGFloat(dw) / s, height: CGFloat(dh) / s),
                         styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
        w.isReleasedWhenClosed = false
        w.alphaValue = 0.02
        w.contentView = v
        w.orderFrontRegardless()
        v.remoteDesktopResized(width: W, height: H)
        return v
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)
        MetalDesktopView.readbackForTests = true
        MetalDesktopView.drawWhenHiddenForTests = true
        Task { await run(); print("RESULT \(failures) failure(s)"); exit(failures == 0 ? 0 : 1) }
    }

    func run() async {
        renderer = MetalRenderer()!
        let device = renderer.device
        renderer.drawableHook = { [weak self] tex, id, cb in
            MainActor.assumeIsolated {
                guard let self, self.want.contains(id) else { return }
                self.want.remove(id)
                let bpr = tex.width * 4
                let buf = device.makeBuffer(length: bpr * tex.height, options: .storageModeShared)!
                let blit = cb.makeBlitCommandEncoder()!
                blit.copy(from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: tex.width, height: tex.height, depth: 1), to: buf,
                          destinationOffset: 0, destinationBytesPerRow: bpr, destinationBytesPerImage: bpr * tex.height)
                blit.endEncoding()
                let n = tex.width * tex.height
                cb.addCompletedHandler { _ in
                    let w = Array(UnsafeBufferPointer(start: buf.contents().assumingMemoryBound(to: UInt32.self), count: n))
                    DispatchQueue.main.async { MainActor.assumeIsolated { self.images[id] = w } }
                }
            }
        }
        // deterministic desktop
        let stride = W * 4
        let fb = UnsafeMutablePointer<UInt8>.allocate(capacity: stride * H)
        var seed: UInt32 = 12345
        for y in 0..<H { for x in 0..<W {
            let p = fb + y * stride + x * 4
            seed = seed &* 1664525 &+ 1013904223
            var r = UInt8((x * 255) / W), g = UInt8((y * 255) / H), b = UInt8(((x + y) * 3) & 255)
            if y < 120 { let i = x / 80; r = UInt8((i * 37) & 255); g = UInt8((i * 91) & 255); b = UInt8((i * 53) & 255) }
            if x % 97 == 0 || y % 61 == 0 { r = 255; g = 255; b = 255 }
            if y > 800 { r = UInt8(seed >> 24); g = UInt8((seed >> 16) & 255); b = UInt8((seed >> 8) & 255) }
            p[0] = b; p[1] = g; p[2] = r; p[3] = 0
        } }
        let owner = renderer.beginOwner()
        let token = renderer.setFramebuffer(owner: owner, pixels: fb, width: W, height: H, stride: stride)
        var rects = [DirtyRect(x: 0, y: 0, w: Int32(W), h: Int32(H)), DirtyRect(x: 13, y: 17, w: 301, h: 199)]
        renderer.upload(token: token, base: fb, stride: stride, rects: &rects, count: 2)
        await sleep(0.2)

        let cases: [(String, Int, Int, Bool)] = [("1:1", W, H, true), ("down 0.6 smooth", W * 3 / 5, H * 3 / 5, true),
                                                 ("down 0.6 nearest", W * 3 / 5, H * 3 / 5, false),
                                                 ("up 1.25 smooth", W * 5 / 4, H * 5 / 4, true),
                                                 ("letterbox smooth", 1500, 1100, true)]
        for (name, dw, dh, smooth) in cases {
            renderer.setSmoothScaling(smooth)
            let v = view(dw, dh)
            await sleep(0.15)
            guard let img = await capture(v), let layer = v.layer as? CAMetalLayer else { print("FAIL \(name): no readback"); failures += 1; continue }
            var h: UInt64 = 0xcbf29ce484222325
            for w in img { h = (h ^ UInt64(w)) &* 0x100000001b3 }
            let fmt = layer.pixelFormat == .bgra8Unorm && layer.colorspace?.name == CGColorSpace.sRGB && !layer.wantsExtendedDynamicRangeContent
            print(String(format: "hash %-18@ %dx%d %016llx layer bgra8Unorm+sRGB=%@", name, dw, dh, h, fmt ? "yes" : "NO"))
            if !fmt { failures += 1 }
            if name == "1:1" {
                var same = true
                for y in 0..<H { for x in 0..<W {
                    let p = fb + y * stride + x * 4
                    let want = UInt32(p[0]) | UInt32(p[1]) << 8 | UInt32(p[2]) << 16 | 0xFF00_0000
                    if img[y * W + x] != want { same = false }
                } }
                print("1:1 drawable == framebuffer: \(same)")
                if !same { failures += 1 }
            }
            v.teardown()
            v.window?.orderOut(nil)
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let d = Driver()
    app.delegate = d
    withExtendedLifetime(d) { app.run() }
}
