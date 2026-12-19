// Renderer bench: drives the app's MetalRenderer (Sources/NaruSession/MetalRenderer.swift, compiled in
// unchanged) the way RDPSession / MetalDesktopView do: a producer thread plays the protocol thread
// (setFramebuffer once, then upload(rects) per frame at RATE Hz), the main thread runs an
// NSView.displayLink at the screen's maximum rate and calls renderer.draw when the FrameSignal is
// dirty (MetalDesktopView.tick). Measures upload cost per frame, draw CPU, presented frame rate.
//
//   renderbench WIDTH HEIGHT SECONDS RATE MODE SCREEN
//     MODE: full (one full-frame rect per frame) | band (a 256-row band per frame)
//     SCREEN: fast (the screen with the highest maximumFramesPerSecond) | main
import AppKit
import Metal
import NaruEngine
import QuartzCore

let args = CommandLine.arguments
let W = Int(args.count > 1 ? args[1] : "1920")!
let H = Int(args.count > 2 ? args[2] : "1080")!
let SECONDS = Double(args.count > 3 ? args[3] : "6")!
let RATE = Double(args.count > 4 ? args[4] : "120")!
let MODE = args.count > 5 ? args[5] : "full"
let SCREEN = args.count > 6 ? args[6] : "fast"

func percentile(_ v: [Double], _ p: Double) -> Double {
    guard !v.isEmpty else { return 0 }
    let s = v.sorted()
    return s[min(s.count - 1, Int(Double(s.count - 1) * p))]
}

final class Results: @unchecked Sendable {
    let lock = NSLock()
    var uploadMs: [Double] = []
    var produced = 0
    var ticks: [CFTimeInterval] = []
    var draws = 0
    var drawCpuMs: [Double] = []
    var presented: [CFTimeInterval] = []
    var gpuMs: [Double] = []
}
let results = Results()

final class BenchView: NSView {
    let renderer: MetalRenderer
    let metalLayer = CAMetalLayer()
    var link: CADisplayLink?
    init(renderer: MetalRenderer, frame: NSRect) {
        self.renderer = renderer
        super.init(frame: frame)
        // MetalDesktopView's layer configuration
        metalLayer.device = renderer.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.allowsNextDrawableTimeout = true
        metalLayer.maximumDrawableCount = 3
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }
    required init?(coder: NSCoder) { fatalError() }
    override func makeBackingLayer() -> CALayer { metalLayer }

    func start() {
        let scale = window?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        let l = displayLink(target: self, selector: #selector(tick(_:)))
        let maxFPS = Float(max(60, window?.screen?.maximumFramesPerSecond ?? 120))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, maxFPS), maximum: maxFPS, preferred: maxFPS)
        l.add(to: .main, forMode: .common)
        link = l
    }

    @objc func tick(_ l: CADisplayLink) {
        results.lock.lock(); results.ticks.append(l.timestamp); results.lock.unlock()
        if renderer.signal.dirty.exchange(false) {
            let t0 = CACurrentMediaTime()
            let ok = renderer.draw(in: metalLayer, synchronous: false)
            let dt = (CACurrentMediaTime() - t0) * 1000
            results.lock.lock(); results.draws += ok ? 1 : 0; results.drawCpuMs.append(dt); results.lock.unlock()
            if !ok { renderer.signal.dirty.value = true }
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
guard let renderer = MetalRenderer() else { print("no renderer"); exit(1) }
#if RENDER_HOOKS
renderer.presentedHandler = { t, gpu in
    results.lock.lock(); if t > 0 { results.presented.append(t) }; if gpu > 0 { results.gpuMs.append(gpu) }; results.lock.unlock()
}
#endif
let screen: NSScreen = (SCREEN == "fast" ? NSScreen.screens.max(by: { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond }) : NSScreen.main) ?? NSScreen.main!
let vf = screen.visibleFrame
let size = NSSize(width: min(1200, vf.width - 40), height: min(760, vf.height - 40))
let window = NSWindow(contentRect: NSRect(x: vf.minX + 20, y: vf.minY + 20, width: size.width, height: size.height),
                      styleMask: [.titled], backing: .buffered, defer: false, screen: screen)
window.title = "naru renderbench (test window)"
let view = BenchView(renderer: renderer, frame: NSRect(origin: .zero, size: size))
window.contentView = view
window.orderFrontRegardless()

let owner = renderer.beginOwner()
let stride = W * 4 + 64
let fb = UnsafeMutablePointer<UInt8>.allocate(capacity: stride * H)
fb.initialize(repeating: 0x40, count: stride * H)

DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
    view.start()
    let screenName = window.screen?.localizedName ?? "?"
    let maxFPS = window.screen?.maximumFramesPerSecond ?? 0
    Thread.detachNewThread {
        var token = renderer.setFramebuffer(owner: owner, pixels: fb, width: W, height: H, stride: stride)
        let reallocEvery = Int(ProcessInfo.processInfo.environment["RENDERBENCH_REALLOC_EVERY"] ?? "0") ?? 0
        var info = mach_timebase_info_data_t(); mach_timebase_info(&info)
        let period = UInt64(1e9 / RATE) * UInt64(info.denom) / UInt64(info.numer)
        var next = mach_absolute_time()
        let end = CACurrentMediaTime() + SECONDS
        var frame = 0
        var rect = naru_rect(x: 0, y: 0, w: Int32(W), h: Int32(H))
        while CACurrentMediaTime() < end {
            // content changes a little each frame (a moving bar); the upload covers MODE's rect
            let y0 = (frame * 7) % max(1, H - 16)
            for y in y0..<(y0 + 16) { memset(fb + y * stride, Int32(frame & 0xFF), W * 4) }
            if MODE == "band" {
                let by = (frame * 37) % max(1, H - 256)
                rect = naru_rect(x: 0, y: Int32(by), w: Int32(W), h: 256)
            }
            if reallocEvery > 0, frame > 0, frame % reallocEvery == 0 {
                // a desktop reallocation (resize) mid-stream: the pending-desktop path
                token = renderer.setFramebuffer(owner: owner, pixels: fb, width: W, height: H, stride: stride)
                DispatchQueue.main.async { _ = renderer.copyDisplayedImage(); _ = renderer.frameHistory() }
            }
            let t0 = CACurrentMediaTime()
            withUnsafePointer(to: &rect) { r in
                renderer.upload(token: token, base: UnsafePointer(fb), stride: stride, rects: r, count: 1)
            }
            let dt = (CACurrentMediaTime() - t0) * 1000
            results.lock.lock(); results.uploadMs.append(dt); results.produced += 1; results.lock.unlock()
            frame += 1
            next += period
            mach_wait_until(next)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            results.lock.lock()
            let warm = 0.5
            let t0 = results.ticks.first ?? 0
            let ticks = results.ticks.filter { $0 > t0 + warm }
            let tickRate = Double(ticks.count) / max(0.001, (ticks.last ?? 0) - (ticks.first ?? 0))
            let pres = results.presented.filter { $0 > t0 + warm }
            let presRate = Double(max(0, pres.count - 1)) / max(0.001, (pres.last ?? 0) - (pres.first ?? 0))
            var ivals: [Double] = []
            for i in 1..<max(1, pres.count) { ivals.append((pres[i] - pres[i - 1]) * 1000) }
            let up = Array(results.uploadMs.dropFirst(10))
            let line = String(format: "%dx%d mode=%@ rate=%.0f screen=\"%@\" maxFPS=%d drawable=%dx%d | upload p50 %.3f p95 %.3f max %.3f ms | produced %.1f/s | link ticks %.1f/s | draws %d | draw wall p50 %.3f ms | presented %.1f/s interval p50 %.2f p95 %.2f ms | draw GPU p50 %.3f p95 %.3f ms",
                              W, H, MODE, RATE, screenName, maxFPS, Int(view.metalLayer.drawableSize.width), Int(view.metalLayer.drawableSize.height),
                              percentile(up, 0.5), percentile(up, 0.95), up.max() ?? 0,
                              Double(results.produced) / SECONDS, tickRate, results.draws,
                              percentile(results.drawCpuMs, 0.5), presRate, percentile(ivals, 0.5), percentile(ivals, 0.95),
                              percentile(results.gpuMs, 0.5), percentile(results.gpuMs, 0.95))
            results.lock.unlock()
            print(line)
            fflush(stdout)
            exit(0)
        }
    }
}
app.run()
