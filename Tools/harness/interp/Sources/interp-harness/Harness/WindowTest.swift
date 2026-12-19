import AppKit
import Metal
import QuartzCore

/// Real on-screen test: a window on the fastest display, CAMetalLayer + NSView.displayLink,
/// drawing whatever the interpolator picks, with presentedTime feedback per drawable.
@MainActor
final class InterpTestView: NSView {
    let interp: FrameInterpolator
    let metalLayer = CAMetalLayer()
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    var link: CADisplayLink?
    var records: [(planned: Double, target: Double, seq: UInt64, phase: Double?, presented: Double)] = []
    let recLock = NSLock()
    var ticks = 0
    var refreshSeen: [Double] = []

    init(interp: FrameInterpolator, frame: NSRect) {
        self.interp = interp
        queue = device.makeCommandQueue()!
        let src = """
        #include <metal_stdlib>
        using namespace metal;
        struct V { float4 p [[position]]; float2 uv; };
        vertex V vtx(uint vid [[vertex_id]]) { float2 p = float2(float((vid << 1) & 2), float(vid & 2)); V o; o.p = float4(p * 2.0 - 1.0, 0, 1); o.uv = float2(p.x, 1.0 - p.y); return o; }
        fragment float4 frag(V in [[stage_in]], texture2d<float> t [[texture(0)]]) { constexpr sampler s(filter::linear); return float4(t.sample(s, in.uv).rgb, 1); }
        """
        let lib = try! device.makeLibrary(source: src, options: nil)
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "vtx")
        d.fragmentFunction = lib.makeFunction(name: "frag")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try! device.makeRenderPipelineState(descriptor: d)
        super.init(frame: frame)
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 3
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func makeBackingLayer() -> CALayer { metalLayer }

    func start() {
        let scale = window?.backingScaleFactor ?? 2
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        let l = displayLink(target: self, selector: #selector(tick(_:)))
        let maxFPS = Float(window?.screen?.maximumFramesPerSecond ?? 60)
        l.preferredFrameRateRange = CAFrameRateRange(minimum: maxFPS, maximum: maxFPS, preferred: maxFPS)
        l.add(to: .main, forMode: .common)
        link = l
    }

    @objc func tick(_ l: CADisplayLink) {
        let refresh = l.targetTimestamp - l.timestamp
        refreshSeen.append(refresh)
        ticks += 1
        guard let f = interp.frame(view: 1, at: l.targetTimestamp, refreshInterval: refresh),
              let drawable = metalLayer.nextDrawable(),
              let cb = queue.makeCommandBuffer() else { return }
        let pd = MTLRenderPassDescriptor()
        pd.colorAttachments[0].texture = drawable.texture
        pd.colorAttachments[0].loadAction = .dontCare
        pd.colorAttachments[0].storeAction = .store
        let enc = cb.makeRenderCommandEncoder(descriptor: pd)!
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(f.texture, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        let planned = f.presentTime, target = l.targetTimestamp, seq = f.seq, phase = f.phase
        drawable.addPresentedHandler { [weak self] d in
            guard let self else { return }
            self.recLock.lock()
            self.records.append((planned, target, seq, phase, d.presentedTime))
            self.recLock.unlock()
        }
        f.hold(until: cb)
        cb.present(drawable)
        cb.commit()
    }
}

func runWindowTest(fps: Double, mode: InterpolationMode, seconds: Double, width: Int, height: Int, scenario: Scenario) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    MainActor.assumeIsolated {
        guard let screen = NSScreen.screens.max(by: { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond }) else { return }
        let hz = Double(screen.maximumFramesPerSecond)
        let vf = screen.visibleFrame
        let rect = NSRect(x: vf.minX + 40, y: vf.minY + 40, width: min(1000, vf.width - 80), height: min(625, vf.height - 80))
        let win = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false, screen: screen)
        win.title = "naru interp test (\(Int(hz)) Hz)"
        win.isReleasedWhenClosed = false
        let interp = FrameInterpolator(device: device)
        interp.setMode(mode)
        interp.setView(1, refreshRate: hz)
        interp.configure(width: width, height: height)
        if mode != .off { _ = interp.waitUntilReady(timeout: 20) }
        let view = InterpTestView(interp: interp, frame: NSRect(origin: .zero, size: rect.size))
        win.contentView = view
        win.orderFrontRegardless()
        view.start()
        let src = SyntheticSource(width: width, height: height, scenario: scenario)
        var arrivals: [Double] = []
        let al = NSLock()
        let t0 = CACurrentMediaTime() + 0.5
        let end = t0 + seconds
        let th = Thread {
            var k = 0
            while true {
                let due = t0 + Double(k) / fps
                if due > end { break }
                sleepUntil(due)
                let t = CACurrentMediaTime()
                interp.ingest(base: src.fb, stride: src.stride, dirty: src.next(time: t - t0), time: t)
                al.lock(); arrivals.append(t); al.unlock()
                k += 1
            }
        }
        th.qualityOfService = .userInteractive
        th.start()
        let cpu0 = cpuSeconds()
        while CACurrentMediaTime() < end + 0.3 { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
        let cpu = (cpuSeconds() - cpu0) / (end + 0.3 - t0) * 100
        view.link?.invalidate()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        win.orderOut(nil)
        interp.drain()
        let s = interp.snapshot()
        view.recLock.lock(); let recs = view.records.filter { $0.presented > 0 }.sorted { $0.presented < $1.presented }; view.recLock.unlock()
        let refresh = view.refreshSeen.sorted()[view.refreshSeen.count / 2]
        // Distinct images presented, generated ones, and how far each was from its planned time.
        var distinct: [(seq: UInt64, phase: Double?, presented: Double, planned: Double)] = []
        for r in recs where r.presented >= t0 + 0.3 && r.presented <= end {
            if let l = distinct.last, l.seq == r.seq, l.phase == r.phase { continue }
            distinct.append((r.seq, r.phase, r.presented, r.planned))
        }
        let gens = distinct.filter { $0.phase != nil }
        // presentedTime trails the planned time by a constant compositor pipeline delay; a frame
        // is late when it trails by more than half a refresh beyond the median offset of real frames.
        let realOffsets = distinct.filter { $0.phase == nil }.map { $0.presented - $0.planned }.sorted()
        let base = realOffsets.isEmpty ? 0 : realOffsets[realOffsets.count / 2]
        let late = gens.filter { $0.presented - $0.planned - base > refresh * 0.5 }.count
        let errs = gens.map { abs($0.presented - $0.planned - base) * 1000 }
        let meanErr = errs.isEmpty ? 0 : errs.reduce(0, +) / Double(errs.count)
        // Refreshes in which the image did not change while motion was running.
        var repeats = 0
        for i in 1..<max(1, distinct.count) { let d = distinct[i].presented - distinct[i - 1].presented; if d > refresh * 1.5 { repeats += Int((d / refresh).rounded()) - 1 } }
        al.lock(); let arr = arrivals; al.unlock()
        var lat: [Double] = []
        for (i, a) in arr.enumerated() where a > t0 + 0.3 {
            let seq = UInt64(i + 1)
            if let f = recs.first(where: { $0.seq > seq || ($0.seq == seq && $0.phase == nil) }) { lat.append(f.presented - a) }
        }
        let avgLat = lat.isEmpty ? 0 : lat.reduce(0, +) / Double(lat.count) * 1000
        let span = end - t0 - 0.3
        let skipped = InterpSkipReason.allCases.filter { s.skipped($0) > 0 }.map { "\($0.label):\(s.skipped($0))" }.joined(separator: ",")
        print(String(format: "window %@ %.0f Hz (link %.2f ms) %dx%d src %.0f fps %@ | distinct images %.1f/s, generated presented %.1f/s, late gens %d, |Δ vs plan| %.2f ms (pipeline offset %.1f ms), repeated refreshes %d | gen %d, VT proc %.2f ms (model %.2f) %dx%d | real-frame latency (arrival→on glass) %.1f ms | cpu %.0f%% | %@",
                     scenario.rawValue, hz, refresh * 1000, width, height, fps, "\(mode)", Double(distinct.count) / span,
                     Double(gens.count) / span, late, meanErr, base * 1000, repeats, Int(s.generatedFrames), s.avgProcessingMs, s.avgModelMs,
                     s.processingWidth, s.processingHeight, avgLat, cpu, skipped))
        interp.shutdown()
        win.close()
    }
}
