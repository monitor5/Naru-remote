// Multi-monitor window-management prototype for Naru (no RDP).
//
// Builds one synthetic "remote desktop" texture of the layout's union size, opens one borderless
// window per Mac display (covering that display's remote-monitor source rect), and lets each
// window's CAMetalLayer sample its own sub-rect of the ONE shared texture, driven by its OWN
// display link (NSView.displayLink: 120 Hz on the built-in, 60 Hz on the externals).
//
// The texture encodes the framebuffer coordinate in every pixel (R = x & 255, G = y & 255,
// B = (19*(x>>8) + 7*(y>>8)) & 255), plus a white 256-px grid with labels for humans. After a
// warm-up each display is captured with `screencapture -D n` and the captures are decoded:
// every sampled pixel must show the framebuffer pixel the layout says it should, including the
// rows/columns on both sides of each shared edge. Presented frame rates are measured per view.
// Runs ~6 s, then closes every window and exits.
//
// build: swiftc -O -parse-as-library proto.swift ../geom/Sources/NaruMultiMon/MultiMonitorLayout.swift -o proto
// run:   ./proto [seconds] [outdir]

import AppKit
import CoreGraphics
import Metal
import QuartzCore

// MARK: - display enumeration (the AppKit side of the geometry module)

func localDisplays() -> [LocalDisplay] {
    NSScreen.screens.map { s in
        let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! CGDirectDisplayID
        let uuid = CGDisplayCreateUUIDFromDisplayID(id).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String } ?? ""
        let mm = CGDisplayScreenSize(id)
        let f = s.frame
        return LocalDisplay(id: id, uuid: uuid, frame: MMRect(x: f.minX, y: f.minY, width: f.width, height: f.height),
                            topInset: s.safeAreaInsets.top, backingScale: s.backingScaleFactor,
                            physicalWidthMM: mm.width, physicalHeightMM: mm.height,
                            rotation: Int(CGDisplayRotation(id)), isMain: CGDisplayIsMain(id) != 0, name: s.localizedName)
    }
}

func screen(for id: UInt32) -> NSScreen? {
    NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == id }
}

// MARK: - synthetic desktop

func makeDesktopTexture(device: MTLDevice, layout: RemoteLayout) -> MTLTexture {
    let w = layout.bounds.width, h = layout.bounds.height
    var px = [UInt8](repeating: 0, count: w * h * 4) // BGRA
    px.withUnsafeMutableBufferPointer { p in
        DispatchQueue.concurrentPerform(iterations: 64) { chunk in
            let y0 = h * chunk / 64, y1 = h * (chunk + 1) / 64
            for y in y0..<y1 {
                var o = y * w * 4
                for x in 0..<w {
                    p[o + 0] = UInt8((19 * (x >> 8) + 7 * (y >> 8)) & 255) // B
                    p[o + 1] = UInt8(y & 255)                              // G
                    p[o + 2] = UInt8(x & 255)                              // R
                    p[o + 3] = 255
                    o += 4
                }
            }
        }
    }
    // human-readable overlay: white grid every 256 px, labels, monitor outlines
    let cs = CGColorSpaceCreateDeviceRGB()
    px.withUnsafeMutableBytes { raw in
        let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        ctx.translateBy(x: 0, y: CGFloat(h)); ctx.scaleBy(x: 1, y: -1) // y down like the framebuffer
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        for x in stride(from: 0, to: w, by: 256) { ctx.fill(CGRect(x: x, y: 0, width: 2, height: h)) }
        for y in stride(from: 0, to: h, by: 256) { ctx.fill(CGRect(x: 0, y: y, width: w, height: 2)) }
        for m in layout.monitors {
            let r = layout.framebufferRect(of: m)
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 0, alpha: 1)); ctx.setLineWidth(8)
            ctx.stroke(CGRect(x: r.x, y: r.y, width: r.width, height: r.height).insetBy(dx: 4, dy: 4))
            let title = "\(m.isPrimary ? "PRIMARY " : "")display \(m.displayID)  remote (\(m.rect.x),\(m.rect.y)) \(m.rect.width)x\(m.rect.height)  fb (\(r.x),\(r.y))"
            drawText(ctx, title, at: CGPoint(x: r.x + 300, y: r.y + 300), size: 64)
        }
        for x in stride(from: 0, to: w, by: 512) {
            for y in stride(from: 0, to: h, by: 512) { drawText(ctx, "\(x),\(y)", at: CGPoint(x: x + 6, y: y + 6), size: 28) }
        }
    }
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
    desc.usage = .shaderRead
    desc.storageMode = .shared
    let tex = device.makeTexture(descriptor: desc)!
    px.withUnsafeBytes { tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 4) }
    return tex
}

func drawText(_ ctx: CGContext, _ s: String, at p: CGPoint, size: CGFloat) {
    let attr: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: size, weight: .bold),
                                               .foregroundColor: NSColor.black, .backgroundColor: NSColor.white]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attr))
    ctx.saveGState()
    ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    ctx.textPosition = CGPoint(x: p.x, y: p.y + size)
    CTLineDraw(line, ctx)
    ctx.restoreGState()
}

// MARK: - per-display view

let shaderSource = """
#include <metal_stdlib>
using namespace metal;
struct VOut { float4 pos [[position]]; float2 uv; };
vertex VOut vmain(uint vid [[vertex_id]], constant float4& src [[buffer(0)]]) {
    float2 c = float2(vid & 1, vid >> 1);            // 0,0 1,0 0,1 1,1
    VOut o; o.pos = float4(c.x * 2 - 1, 1 - c.y * 2, 0, 1);
    o.uv = src.xy + c * src.zw;                       // texel coordinates of the monitor's sub-rect
    return o;
}
fragment float4 fmain(VOut in [[stage_in]], texture2d<float> t [[texture(0)]], constant float4& marker [[buffer(0)]]) {
    constexpr sampler s(coord::pixel, filter::nearest, address::clamp_to_edge);
    // marker: a bar that moves every frame in the bottom-left 240x48 px of the view
    if (in.pos.x < 240 && in.pos.y > marker.y - 48) {
        return (fmod(in.pos.x - marker.x, 240.0) < 24) ? float4(1, 0, 1, 1) : float4(0, 0, 0, 1);
    }
    return t.sample(s, in.uv);
}
"""

final class MonitorView: NSView {
    let monitor: RemoteMonitor
    let fbRect: PixelRect
    let texture: MTLTexture
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let metalLayer = CAMetalLayer()
    var link: CADisplayLink?
    var frames = 0
    var measuring = false
    var firstTS: CFTimeInterval = 0, lastTS: CFTimeInterval = 0
    var durations: [Double] = []

    init(frame: NSRect, monitor: RemoteMonitor, fbRect: PixelRect, texture: MTLTexture, queue: MTLCommandQueue, pipeline: MTLRenderPipelineState) {
        self.monitor = monitor; self.fbRect = fbRect; self.texture = texture; self.queue = queue; self.pipeline = pipeline
        super.init(frame: frame)
        wantsLayer = true
        metalLayer.device = texture.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.colorspace = nil       // no colour matching: values reach the framebuffer as written
        metalLayer.framebufferOnly = true
        metalLayer.displaySyncEnabled = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func makeBackingLayer() -> CALayer { metalLayer }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, link == nil else { return }
        metalLayer.contentsScale = window.backingScaleFactor
        // tag drawables with the display's own colour space: values reach the panel unchanged
        metalLayer.colorspace = window.screen?.colorSpace?.cgColorSpace
        // the drawable is exactly the remote monitor: 1 remote px = 1 device px
        metalLayer.drawableSize = CGSize(width: fbRect.width, height: fbRect.height)
        let l = displayLink(target: self, selector: #selector(tick(_:)))
        let maxFPS = Float(window.screen?.maximumFramesPerSecond ?? 60)
        l.preferredFrameRateRange = CAFrameRateRange(minimum: maxFPS, maximum: maxFPS, preferred: maxFPS)
        l.add(to: .main, forMode: .common)
        link = l
    }

    @objc func tick(_ l: CADisplayLink) {
        if measuring {
            if frames == 0 { firstTS = l.timestamp }
            lastTS = l.timestamp
            durations.append(l.targetTimestamp - l.timestamp)
            frames += 1
        }
        guard let drawable = metalLayer.nextDrawable(), let cb = queue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        let enc = cb.makeRenderCommandEncoder(descriptor: pass)!
        enc.setRenderPipelineState(pipeline)
        var src = SIMD4<Float>(Float(fbRect.x), Float(fbRect.y), Float(fbRect.width), Float(fbRect.height))
        enc.setVertexBytes(&src, length: 16, index: 0)
        var marker = SIMD4<Float>(Float(Int(l.timestamp * 240) % 240), Float(fbRect.height), 0, 0)
        enc.setFragmentBytes(&marker, length: 16, index: 0)
        enc.setFragmentTexture(texture, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        cb.present(drawable)
        cb.commit()
    }

    func stop() { link?.invalidate(); link = nil }
}

final class KeyableWindow: NSWindow { override var canBecomeKey: Bool { true } }

// MARK: - app

@main
final class Proto: NSObject, NSApplicationDelegate {
    static func main() {
        let app = NSApplication.shared
        let d = Proto()
        app.delegate = d
        app.setActivationPolicy(.regular)
        app.run()
    }

    var windows: [NSWindow] = []
    var views: [MonitorView] = []
    let seconds = Double(CommandLine.arguments.dropFirst().first ?? "") ?? 6
    let outDir = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : FileManager.default.currentDirectoryPath
    var layout: RemoteLayout!

    func applicationDidFinishLaunching(_ n: Notification) {
        let displays = localDisplays()
        layout = MultiMonitorLayout.compute(displays: displays, options: LayoutOptions())
        print("displays:"); displays.forEach { print("  \($0.id) \($0.name) frame \($0.frame) scale \($0.backingScale) inset \($0.topInset)") }
        print("layout bounds \(layout.bounds) warnings \(layout.warnings)")
        layout.monitors.forEach { print("  \($0)  fb \(layout.framebufferRect(of: $0))") }

        let device = MTLCreateSystemDefaultDevice()!
        let queue = device.makeCommandQueue()!
        let lib = try! device.makeLibrary(source: shaderSource, options: nil)
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: "vmain")
        pd.fragmentFunction = lib.makeFunction(name: "fmain")
        pd.colorAttachments[0].pixelFormat = .bgra8Unorm
        let pipeline = try! device.makeRenderPipelineState(descriptor: pd)
        let t0 = CACurrentMediaTime()
        let texture = makeDesktopTexture(device: device, layout: layout)
        print(String(format: "texture %dx%d built in %.0f ms (%.0f MB)", texture.width, texture.height,
                     (CACurrentMediaTime() - t0) * 1000, Double(texture.width * texture.height * 4) / 1e6))

        // Hide the menu bar / Dock while this (frontmost) app shows the session.
        NSApp.presentationOptions = [.autoHideMenuBar, .autoHideDock]
        for m in layout.monitors {
            guard let scr = screen(for: m.displayID) else { continue }
            let src = NSRect(x: m.source.x, y: m.source.y, width: m.source.width, height: m.source.height)
            let w = KeyableWindow(contentRect: src, styleMask: [.borderless], backing: .buffered, defer: false, screen: scr)
            w.isReleasedWhenClosed = false
            w.backgroundColor = .black
            w.collectionBehavior = [.fullScreenNone, .ignoresCycle]
            w.hasShadow = false
            w.setFrame(src, display: false)          // global coordinates: exactly the monitor's source rect
            let v = MonitorView(frame: NSRect(origin: .zero, size: src.size), monitor: m, fbRect: layout.framebufferRect(of: m),
                                texture: texture, queue: queue, pipeline: pipeline)
            w.contentView = v
            w.orderFrontRegardless()
            windows.append(w); views.append(v)
            print("window for \(m.displayID): frame \(w.frame) on screen \(w.screen?.localizedName ?? "?") backing \(w.backingScaleFactor)")
        }
        NSApp.activate(ignoringOtherApps: true)
        windows.first?.makeKeyAndOrderFront(nil)
        // warm-up, then measure; capture in the middle; close at the end
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.views.forEach { $0.measuring = true } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { self.capture() }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(3.5, seconds)) { self.finish() }
    }

    func capture() {
        // screencapture -D n numbers displays in CGGetActiveDisplayList order.
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        for (i, id) in ids.prefix(Int(count)).enumerated() {
            let path = "\(outDir)/display-\(id).png"
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-D", "\(i + 1)", "-t", "png", path]
            try? p.run()
            p.waitUntilExit()
            print("captured display \(id) (-D \(i + 1)) -> \(path) status \(p.terminationStatus)")
        }
    }

    func finish() {
        for v in views {
            let span = v.lastTS - v.firstTS
            let fps = span > 0 ? Double(v.frames - 1) / span : 0
            let med = v.durations.sorted()[v.durations.count / 2]
            print(String(format: "RATE display %u: %d ticks in %.2f s = %.1f fps (link interval median %.2f ms, screen max %d)",
                         v.monitor.displayID, v.frames, span, fps, med * 1000, v.window?.screen?.maximumFramesPerSecond ?? 0))
            v.stop()
        }
        windows.forEach { $0.orderOut(nil); $0.close() }
        NSApp.presentationOptions = []
        // write the layout for the checker
        var lines: [String] = []
        for m in layout.monitors {
            let r = layout.framebufferRect(of: m)
            lines.append("\(m.displayID) \(r.x) \(r.y) \(r.width) \(r.height) \(m.source.x) \(m.source.y) \(m.source.width) \(m.source.height)")
        }
        try? lines.joined(separator: "\n").write(toFile: "\(outDir)/layout.txt", atomically: true, encoding: .utf8)
        print("closed \(windows.count) windows")
        exit(0)
    }
}
