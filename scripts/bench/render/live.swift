// Live client bench: Naru's engine (NaruEngine facade + staged FreeRDP) feeding the app's
// MetalRenderer exactly as RDPSession does (desktop_resized -> setFramebuffer, frame_updated ->
// upload on the protocol thread), presented by an NSView.displayLink at the screen's maximum
// rate (MetalDesktopView.tick). Measures what reaches the screen, end to end.
//
//   livebench SECONDS SCREEN(fast|main) -- /v:127.0.0.1:PORT [FreeRDP options]
import AppKit
import Metal
import NaruEngine
import QuartzCore

let argv = CommandLine.arguments
let SECONDS = Double(argv[1])!
let SCREEN = argv[2]
let rdpArgs = Array(argv.drop(while: { $0 != "--" }).dropFirst())

final class Live: @unchecked Sendable {
    let renderer: MetalRenderer
    var owner: UInt64 = 0
    var token: UInt64 = 0
    var base: UnsafePointer<UInt8>?
    var stride = 0
    let lock = NSLock()
    var frames: [CFTimeInterval] = []
    var uploadMs: [Double] = []
    var presented: [CFTimeInterval] = []
    var ticks: [CFTimeInterval] = []
    var connected = false
    init(renderer: MetalRenderer) { self.renderer = renderer }
}

guard let renderer = MetalRenderer() else { exit(1) }
let live = Live(renderer: renderer)
renderer.presentedHandler = { t, _ in
    if t > 0 { live.lock.lock(); live.presented.append(t); live.lock.unlock() }
}

final class View: NSView {
    let metalLayer = CAMetalLayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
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
    }
    @objc func tick(_ l: CADisplayLink) {
        live.lock.lock(); live.ticks.append(l.timestamp); live.lock.unlock()
        if renderer.signal.dirty.exchange(false) {
            if !renderer.draw(in: metalLayer, synchronous: false) { renderer.signal.dirty.value = true }
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let screen: NSScreen = (SCREEN == "fast" ? NSScreen.screens.max(by: { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond }) : NSScreen.main) ?? NSScreen.main!
let vf = screen.visibleFrame
let size = NSSize(width: min(1200, vf.width - 40), height: min(760, vf.height - 40))
let window = NSWindow(contentRect: NSRect(x: vf.minX + 20, y: vf.minY + 20, width: size.width, height: size.height),
                      styleMask: [.titled], backing: .buffered, defer: false, screen: screen)
window.title = "naru livebench (test window)"
let view = View(frame: NSRect(origin: .zero, size: size))
window.contentView = view
window.orderFrontRegardless()
live.owner = renderer.beginOwner()

var cb = naru_callbacks()
cb.user = Unmanaged.passUnretained(live).toOpaque()
cb.state_changed = { u, s, _ in
    let l = Unmanaged<Live>.fromOpaque(u!).takeUnretainedValue()
    if s == NARU_STATE_CONNECTED { l.connected = true }
}
cb.desktop_resized = { u, px, w, h, st in
    let l = Unmanaged<Live>.fromOpaque(u!).takeUnretainedValue()
    guard let px else { l.base = nil; return }
    l.base = px
    l.stride = Int(st)
    l.token = l.renderer.setFramebuffer(owner: l.owner, pixels: px, width: Int(w), height: Int(h), stride: Int(st))
}
cb.frame_updated = { u, rects, count in
    let l = Unmanaged<Live>.fromOpaque(u!).takeUnretainedValue()
    guard let base = l.base, let rects, count > 0, l.token != 0 else { return }
    let t0 = CACurrentMediaTime()
    l.renderer.upload(token: l.token, base: base, stride: l.stride, rects: rects, count: Int(count))
    let t1 = CACurrentMediaTime()
    l.lock.lock(); l.frames.append(t1); l.uploadMs.append((t1 - t0) * 1000); l.lock.unlock()
}
cb.verify_certificate = { _, _ in NARU_CERT_TRUST_ONCE }
cb.authenticate = { _, _ in false }

guard let session = naru_session_new(&cb) else { exit(1) }
var err = [CChar](repeating: 0, count: 256)
let cargs = rdpArgs.map { strdup($0) }
let ok = cargs.withUnsafeBufferPointer { buf -> Bool in
    buf.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buf.count) {
        naru_session_apply_args(session, Int32(buf.count), $0, &err, err.count)
    }
}
guard ok else { print("bad args", String(cString: err)); exit(2) }

func pct(_ v: [Double], _ p: Double) -> Double {
    guard !v.isEmpty else { return 0 }
    let s = v.sorted(); return s[min(s.count - 1, Int(Double(s.count - 1) * p))]
}
func rate(_ v: [CFTimeInterval], after: CFTimeInterval) -> (Double, Double, Double) {
    let x = v.filter { $0 > after }
    guard x.count > 2 else { return (0, 0, 0) }
    var iv: [Double] = []
    for i in 1..<x.count { iv.append((x[i] - x[i - 1]) * 1000) }
    return (Double(x.count - 1) / (x.last! - x.first!), pct(iv, 0.5), pct(iv, 0.95))
}

DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
    view.start()
    _ = naru_session_connect(session)
    let start = CACurrentMediaTime()
    DispatchQueue.main.asyncAfter(deadline: .now() + SECONDS) {
        let warm = start + 3
        live.lock.lock()
        let f = rate(live.frames, after: warm), p = rate(live.presented, after: warm), t = rate(live.ticks, after: warm)
        let up = live.uploadMs
        live.lock.unlock()
        print(String(format: "screen=\"%@\" maxFPS=%d | frames in %.1f/s (interval p50 %.2f p95 %.2f ms) | presented %.1f/s (p50 %.2f p95 %.2f ms) | link %.1f/s | upload p50 %.3f p95 %.3f ms",
                     window.screen?.localizedName ?? "?", window.screen?.maximumFramesPerSecond ?? 0,
                     f.0, f.1, f.2, p.0, p.1, p.2, t.0, pct(up, 0.5), pct(up, 0.95)))
        fflush(stdout)
        naru_session_disconnect(session)
        DispatchQueue.global().async {
            naru_session_free(session)
            exit(0)
        }
    }
}
app.run()
