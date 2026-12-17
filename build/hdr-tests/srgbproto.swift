// 3a prototype: an sRGB test image in a bgra8Unorm CAMetalLayer, tagged sRGB (what Naru's MetalDesktopView does)
// vs untagged (colorspace nil), on the built-in P3 panel. Each test window is captured with
// `screencapture -l` and its pixels are converted to Display P3 to compare with the colorimetric expectation.
import AppKit
import Metal
import QuartzCore

setvbuf(stdout, nil, _IOLBF, 0)
let device = MTLCreateSystemDefaultDevice()!
let queue = device.makeCommandQueue()!
// sRGB 8-bit test colours (what the remote desktop sends)
let swatches: [(String, (UInt8, UInt8, UInt8))] = [("red", (255, 0, 0)), ("green", (0, 255, 0)), ("blue", (0, 0, 255)),
                                                   ("grey128", (128, 128, 128)), ("white", (255, 255, 255)), ("orange", (255, 128, 0))]
let tw = 6 * 64, th = 64
var bgra = [UInt8](repeating: 0, count: tw * th * 4)
for y in 0..<th { for x in 0..<tw { let c = swatches[x / 64].1; let i = (y * tw + x) * 4; bgra[i] = c.2; bgra[i + 1] = c.1; bgra[i + 2] = c.0; bgra[i + 3] = 255 } }
let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: tw, height: th, mipmapped: false)
let tex = device.makeTexture(descriptor: td)!
tex.replace(region: MTLRegionMake2D(0, 0, tw, th), mipmapLevel: 0, withBytes: bgra, bytesPerRow: tw * 4)

final class Win {
    let window: NSWindow; let layer = CAMetalLayer()
    init(tagged: Bool, origin: NSPoint, screen: NSScreen) {
        window = NSWindow(contentRect: NSRect(x: origin.x, y: origin.y, width: CGFloat(tw), height: CGFloat(th)), styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
        window.isReleasedWhenClosed = false
        let v = NSView(frame: NSRect(x: 0, y: 0, width: tw, height: th)); v.wantsLayer = true; v.layer = layer
        window.contentView = v
        layer.device = device; layer.pixelFormat = .bgra8Unorm; layer.framebufferOnly = false; layer.isOpaque = true
        layer.colorspace = tagged ? CGColorSpace(name: CGColorSpace.sRGB) : nil
        layer.contentsScale = screen.backingScaleFactor
        layer.drawableSize = CGSize(width: tw, height: th)
        window.setFrameOrigin(origin)
        window.orderFrontRegardless()
    }
    func draw() {
        guard let d = layer.nextDrawable() else { return }
        let cb = queue.makeCommandBuffer()!
        let bl = cb.makeBlitCommandEncoder()!
        // drawable is 1x (flat swatches, the layer scales it to the window)
        bl.copy(from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: tw, height: th, depth: 1),
                to: d.texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        bl.endEncoding(); cb.present(d); cb.commit(); cb.waitUntilCompleted()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let xdr = NSScreen.screens.first { $0.maximumPotentialExtendedDynamicRangeColorComponentValue > 1 } ?? NSScreen.screens[0]
let sdr = NSScreen.screens.first { $0.maximumPotentialExtendedDynamicRangeColorComponentValue <= 1 }

func analyse(_ path: String, label: String, scale: Int) {
    guard let srcI = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(srcI, 0, nil) else { print("no capture \(path)"); return }
    let name = (img.colorSpace?.name as String?) ?? (img.colorSpace?.copyICCData() != nil ? "ICC profile (display)" : "none")
    // convert to Display P3 8-bit and to sRGB 8-bit for reading
    func sample(in spaceName: CFString) -> [(Int, Int, Int)] {
        let cs = CGColorSpace(name: spaceName)!
        let w = img.width, h = img.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (0..<swatches.count).map { i in
            let x = (i * 64 + 32) * w / tw, y = h / 2
            let o = (y * w + x) * 4
            return (Int(buf[o]), Int(buf[o + 1]), Int(buf[o + 2]))
        }
    }
    let p3 = sample(in: CGColorSpace.displayP3), s = sample(in: CGColorSpace.sRGB)
    print("\(label): capture \(img.width)x\(img.height), embedded colour space: \(name)")
    for (i, sw) in swatches.enumerated() {
        print(String(format: "   %-8@ sent sRGB (%3d,%3d,%3d)  ->  on screen as Display-P3 (%3d,%3d,%3d)  = sRGB (%3d,%3d,%3d)", sw.0 as NSString,
                     sw.1.0, sw.1.1, sw.1.2, p3[i].0, p3[i].1, p3[i].2, s[i].0, s[i].1, s[i].2))
    }
}

DispatchQueue.main.async {
    var runs: [(NSScreen, String)] = [(xdr, "built-in")]
    if let sdr { runs.append((sdr, "external")) }
    for (screen, sname) in runs {
        let f = screen.visibleFrame
        let a = Win(tagged: true, origin: NSPoint(x: f.maxX - CGFloat(tw) - 20, y: f.minY + 200), screen: screen)
        let b = Win(tagged: false, origin: NSPoint(x: f.maxX - CGFloat(tw) - 20, y: f.minY + 300), screen: screen)
        for _ in 0..<5 { a.draw(); b.draw(); RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1)) }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
        for (w, tag) in [(a, "tagged-sRGB"), (b, "untagged")] {
            let path = "/private/tmp/claude-501/s/040464070820/scratchpad/hdr/proto/srgb-\(sname)-\(tag).png"
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture"); p.arguments = ["-x", "-o", "-l", "\(w.window.windowNumber)", path]
            try? p.run(); p.waitUntilExit()
            analyse(path, label: "\(sname) display '\(screen.localizedName)' (\(screen.colorSpace?.localizedName ?? "?")), layer \(tag)", scale: Int(screen.backingScaleFactor))
        }
        a.window.close(); b.window.close()
    }
    app.terminate(nil)
}
app.run()
