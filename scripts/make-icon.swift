// Draws the Naru app icon (a screen floating on water — "나루" is a river crossing)
// and writes an .iconset directory. Usage: swift scripts/make-icon.swift <out.iconset>
import AppKit

func draw(_ px: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let s = CGFloat(px)
    ctx.clear(CGRect(x: 0, y: 0, width: s, height: s))

    // macOS icon grid: 824/1024 rounded square, centred.
    let inset = s * 100 / 1024
    let body = CGRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let radius = body.width * 0.225
    let shape = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.03, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    ctx.addPath(shape)
    ctx.setFillColor(NSColor.black.cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let colors = [
        NSColor(srgbRed: 0.10, green: 0.19, blue: 0.42, alpha: 1).cgColor,
        NSColor(srgbRed: 0.07, green: 0.47, blue: 0.67, alpha: 1).cgColor,
        NSColor(srgbRed: 0.24, green: 0.78, blue: 0.76, alpha: 1).cgColor,
    ]
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: body.minX, y: body.maxY), end: CGPoint(x: body.maxX, y: body.minY), options: [])

    // Water: two soft waves across the lower third.
    func wave(_ baseY: CGFloat, _ amp: CGFloat, _ alpha: CGFloat, _ phase: CGFloat) {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: body.minX, y: body.minY))
        p.addLine(to: CGPoint(x: body.minX, y: baseY))
        let steps = 48
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let x = body.minX + t * body.width
            let y = baseY + sin(t * .pi * 3 + phase) * amp
            p.addLine(to: CGPoint(x: x, y: y))
        }
        p.addLine(to: CGPoint(x: body.maxX, y: body.minY))
        p.closeSubpath()
        ctx.addPath(p)
        ctx.setFillColor(NSColor.white.withAlphaComponent(alpha).cgColor)
        ctx.fillPath()
    }
    wave(body.minY + body.height * 0.30, body.height * 0.022, 0.16, 0.4)
    wave(body.minY + body.height * 0.22, body.height * 0.020, 0.20, 2.2)
    ctx.restoreGState()

    // Screen.
    let sw = body.width * 0.60
    let sh = sw * 0.64
    let screen = CGRect(x: body.midX - sw / 2, y: body.minY + body.height * 0.36, width: sw, height: sh)
    let sr = sw * 0.07
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.008), blur: s * 0.025, color: NSColor.black.withAlphaComponent(0.3).cgColor)
    ctx.addPath(CGPath(roundedRect: screen, cornerWidth: sr, cornerHeight: sr, transform: nil))
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    let glassInset = sw * 0.045
    let glass = screen.insetBy(dx: glassInset, dy: glassInset)
    ctx.saveGState()
    ctx.addPath(CGPath(roundedRect: glass, cornerWidth: sr * 0.55, cornerHeight: sr * 0.55, transform: nil))
    ctx.clip()
    let glassColors = [
        NSColor(srgbRed: 0.09, green: 0.16, blue: 0.36, alpha: 1).cgColor,
        NSColor(srgbRed: 0.13, green: 0.36, blue: 0.62, alpha: 1).cgColor,
    ]
    let gg = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: glassColors as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gg, start: CGPoint(x: glass.minX, y: glass.maxY), end: CGPoint(x: glass.maxX, y: glass.minY), options: [])
    // A cursor arrow on the glass.
    let u = glass.width * 0.05
    let o = CGPoint(x: glass.midX - u * 1.2, y: glass.midY + u * 2.4)
    let arrow = CGMutablePath()
    arrow.move(to: o)
    arrow.addLine(to: CGPoint(x: o.x, y: o.y - u * 5.2))
    arrow.addLine(to: CGPoint(x: o.x + u * 1.25, y: o.y - u * 4.0))
    arrow.addLine(to: CGPoint(x: o.x + u * 2.15, y: o.y - u * 5.9))
    arrow.addLine(to: CGPoint(x: o.x + u * 2.95, y: o.y - u * 5.5))
    arrow.addLine(to: CGPoint(x: o.x + u * 2.1, y: o.y - u * 3.7))
    arrow.addLine(to: CGPoint(x: o.x + u * 3.7, y: o.y - u * 3.7))
    arrow.closeSubpath()
    ctx.addPath(arrow)
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Naru.iconset"
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let rep = draw(points * scale)
    let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out).appendingPathComponent(name))
}
print("wrote \(out)")
