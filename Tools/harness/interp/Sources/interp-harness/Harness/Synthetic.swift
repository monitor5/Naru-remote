import CoreGraphics
import CoreText
import ImageIO
import Foundation

/// Synthetic RDP-like sources: a CPU BGRA framebuffer plus dirty rects per frame.
enum Scenario: String, CaseIterable {
    case movingWindow, scrollingText, video, caret, sceneCut, smallFast
    /// Terminal scrolling by whole lines (18 px at 1080p), `INTERP_LINES_PER_S` lines/s (default 60).
    case consoleScroll
    /// Terminal flooded with new lines every frame (more lines per frame than fit): content
    /// changes in place, no coherent motion (the real-Windows `for /l … echo` console).
    case consoleFlood
}

final class SyntheticSource {
    let width: Int
    let height: Int
    let stride: Int
    let scenario: Scenario
    private(set) var fb: UnsafeMutablePointer<UInt8>
    private let background: UnsafeMutablePointer<UInt8>
    private let background2: UnsafeMutablePointer<UInt8>
    private var win: (pix: UnsafeMutablePointer<UInt8>, w: Int, h: Int)
    private var tall: (pix: UnsafeMutablePointer<UInt8>, w: Int, h: Int)?
    private var frameIndex = 0
    private var lastWin = InterpRect.zero
    private let ui: Double   // UI scale relative to 1080p
    /// Ground truth for line-quantised scrolling: the same content scrolled smoothly.
    var smoothTruth = false
    static let env = ProcessInfo.processInfo.environment
    /// scrollingText speed (pt/s at 1080p), default 400.
    static let scrollSpeed = Double(env["INTERP_SCROLL_SPEED"] ?? "400")!
    static let linesPerSecond = Double(env["INTERP_LINES_PER_S"] ?? "60")!

    init(width: Int, height: Int, scenario: Scenario) {
        self.width = width
        self.height = height
        self.scenario = scenario
        stride = width * 4
        ui = Double(height) / 1080
        fb = .allocate(capacity: stride * height)
        background = SyntheticSource.render(width, height) { ctx in
            SyntheticSource.drawPage(ctx, width, height, scale: Double(height) / 1080, dark: false, seed: 0)
        }
        background2 = SyntheticSource.render(width, height) { ctx in
            SyntheticSource.drawPage(ctx, width, height, scale: Double(height) / 1080, dark: true, seed: 7)
        }
        let s = Double(height) / 1080
        let ww = Int(640 * s), wh = Int(420 * s)
        let wp = SyntheticSource.render(ww, wh) { ctx in SyntheticSource.drawWindow(ctx, ww, wh, scale: s) }
        win = (wp, ww, wh)
        if scenario == .smallFast {
            let iw = Int(48 * s)
            let ip = SyntheticSource.render(iw, iw) { ctx in
                ctx.setFillColor(CGColor(red: 0.9, green: 0.3, blue: 0.1, alpha: 1))
                ctx.fillEllipse(in: CGRect(x: 0, y: 0, width: iw, height: iw))
                ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                ctx.fill(CGRect(x: iw / 3, y: iw / 3, width: iw / 3, height: iw / 3))
            }
            win = (ip, iw, iw)
        }
        if scenario == .scrollingText || scenario == .consoleScroll {
            let pw = width * 3 / 5, ph = height * (scenario == .consoleScroll ? 8 : 3)
            let tp = SyntheticSource.render(pw, ph) { ctx in
                SyntheticSource.drawPage(ctx, pw, ph, scale: s, dark: scenario == .consoleScroll, seed: 3)
            }
            tall = (tp, pw, ph)
        }
        if scenario == .video {
            // Wider-than-frame "footage" panned horizontally.
            let vw = width * 2
            let vp = SyntheticSource.render(vw, height) { ctx in SyntheticSource.drawFootage(ctx, vw, height) }
            tall = (vp, vw, height)
        }
        memcpy(fb, background, stride * height)
    }

    deinit {
        fb.deallocate(); background.deallocate(); background2.deallocate(); win.pix.deallocate(); tall?.pix.deallocate()
    }

    /// Region the motion happens in (for latency/exactness checks).
    var pane: InterpRect {
        InterpRect(x: width / 5, y: height / 10, width: width * 3 / 5, height: height * 8 / 10)
    }

    /// Advances to the next frame (time-based so motion speed is independent of fps).
    /// Returns the dirty rects.
    func next(time: Double) -> [InterpRect] {
        frameIndex += 1
        switch scenario {
        case .movingWindow, .sceneCut:
            if scenario == .sceneCut, frameIndex % 12 == 0 {
                let src = (frameIndex / 12) % 2 == 1 ? background2 : background
                memcpy(fb, src, stride * height)
                lastWin = .zero
                return [InterpRect(x: 0, y: 0, width: width, height: height)]
            }
            // 600 pt/s diagonal, bouncing (Lissajous-ish).
            let speed = 600 * ui
            let travelX = Double(width - win.w), travelY = Double(height - win.h)
            let px = tri(time * speed / travelX) * travelX
            let py = tri(time * speed * 0.6 / travelY) * travelY
            let r = InterpRect(x: Int(px), y: Int(py), width: win.w, height: win.h)
            let bg = (scenario == .sceneCut && (frameIndex / 12) % 2 == 1) ? background2 : background
            var dirty: [InterpRect] = []
            if !lastWin.isEmpty { blit(from: bg, srcStride: stride, rect: lastWin, dx: lastWin.x, dy: lastWin.y); dirty.append(lastWin) }
            blitImage(win.pix, win.w, win.h, at: r)
            dirty.append(r)
            lastWin = r
            return dirty
        case .smallFast:
            let r = InterpRect(x: (frameIndex * Int(120 * ui)) % (width - win.w), y: height / 2, width: win.w, height: win.h)
            var dirty: [InterpRect] = []
            if !lastWin.isEmpty { blit(from: background, srcStride: stride, rect: lastWin, dx: lastWin.x, dy: lastWin.y); dirty.append(lastWin) }
            blitImage(win.pix, win.w, win.h, at: r)
            dirty.append(r)
            lastWin = r
            return dirty
        case .consoleFlood:
            // A dark terminal pane, redrawn every frame with the next ~200 lines' last screenful.
            let p = pane
            let lh = Int(18 * ui)
            let rows = p.height / lh
            let first = frameIndex * 200
            let img = SyntheticSource.render(p.width, p.height) { ctx in
                ctx.setFillColor(CGColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: p.width, height: p.height))
                for r in 0..<rows {
                    let n = first + r
                    let line = "NARU-FPS-TEST \(n) \(n) \(n) \(n) \(n) \(n) \(n)"
                    SyntheticSource.drawText(ctx, line, x: 6 * self.ui, y: Double(r * lh + lh - 4), size: 14 * self.ui,
                                             color: CGColor(red: 0.8, green: 0.8, blue: 0.8, alpha: 1))
                }
            }
            for y in 0..<p.height { memcpy(fb + (p.y + y) * stride + p.x * 4, img + y * p.width * 4, p.width * 4) }
            img.deallocate()
            return [p]
        case .scrollingText, .consoleScroll:
            guard let tall else { return [] }
            let p = pane
            var off: Int
            if scenario == .consoleScroll {
                let lh = 18 * ui
                off = smoothTruth ? Int(time * Self.linesPerSecond * lh) : Int(Double(Int(time * Self.linesPerSecond)) * lh)
            } else {
                off = Int(time * Self.scrollSpeed * ui)
            }
            off %= (tall.h - p.height)
            for y in 0..<p.height {
                memcpy(fb + (p.y + y) * stride + p.x * 4, tall.pix + (off + y) * tall.w * 4, min(tall.w, p.width) * 4)
            }
            return [p]
        case .video:
            guard let tall else { return [] }
            let off = Int(time * 300 * ui) % (tall.w - width)
            for y in 0..<height {
                memcpy(fb + y * stride, tall.pix + y * tall.w * 4 + off * 4, width * 4)
            }
            return [InterpRect(x: 0, y: 0, width: width, height: height)]
        case .caret:
            let on = Int(time * 2) % 2 == 0
            let r = InterpRect(x: width / 3, y: height / 3, width: max(2, Int(2 * ui)), height: Int(22 * ui))
            for y in r.y..<r.maxY {
                let row = fb + y * stride + r.x * 4
                if on { memset(row, 0, r.width * 4) } else { memcpy(row, background + y * stride + r.x * 4, r.width * 4) }
            }
            return [r]
        }
    }

    private func tri(_ x: Double) -> Double { let f = x.truncatingRemainder(dividingBy: 2); return f < 1 ? f : 2 - f }

    private func blit(from src: UnsafeMutablePointer<UInt8>, srcStride: Int, rect r: InterpRect, dx: Int, dy: Int) {
        for y in 0..<r.height {
            memcpy(fb + (dy + y) * stride + dx * 4, src + (r.y + y) * srcStride + r.x * 4, r.width * 4)
        }
    }

    private func blitImage(_ p: UnsafeMutablePointer<UInt8>, _ w: Int, _ h: Int, at r: InterpRect) {
        for y in 0..<h { memcpy(fb + (r.y + y) * stride + r.x * 4, p + y * w * 4, w * 4) }
    }

    // MARK: drawing

    static func render(_ w: Int, _ h: Int, _ body: (CGContext) -> Void) -> UnsafeMutablePointer<UInt8> {
        let p = UnsafeMutablePointer<UInt8>.allocate(capacity: w * h * 4)
        let ctx = CGContext(data: p, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        // Top-left origin like the framebuffer.
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        body(ctx)
        return p
    }

    static let words = "the quick brown fox jumps over lazy dog RDP frame interpolation keeps static text exact while windows move 0123456789 Naru session renderer Metal VideoToolbox".split(separator: " ")

    static func drawText(_ ctx: CGContext, _ s: String, x: Double, y: Double, size: Double, color: CGColor) {
        let font = CTFontCreateWithName("Menlo" as CFString, size, nil)
        let attr = NSAttributedString(string: s, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ])
        let line = CTLineCreateWithAttributedString(attr)
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    static func drawPage(_ ctx: CGContext, _ w: Int, _ h: Int, scale s: Double, dark: Bool, seed: Int) {
        ctx.setFillColor(dark ? CGColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1) : CGColor(red: 0.98, green: 0.98, blue: 0.97, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let size = 14 * s, lh = 18 * s
        var y = lh * 1.5, n = seed
        let color = dark ? CGColor(red: 0.85, green: 0.85, blue: 0.8, alpha: 1) : CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1)
        while y < Double(h) {
            var line = "\(String(format: "%04d", n % 10000))  "
            for k in 0..<18 { line += words[(n * 7 + k * 3) % words.count] + " " }
            drawText(ctx, line, x: 12 * s, y: y, size: size, color: color)
            y += lh; n += 1
        }
    }

    static func drawWindow(_ ctx: CGContext, _ w: Int, _ h: Int, scale s: Double) {
        ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.75, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 4 * s, y: 30 * s, width: Double(w) - 8 * s, height: Double(h) - 34 * s))
        drawText(ctx, "Notepad - interpolation.txt", x: 10 * s, y: 21 * s, size: 14 * s, color: CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        var y = 52 * s, n = 0
        while y < Double(h) - 8 * s {
            var line = ""
            for k in 0..<7 { line += words[(n * 5 + k) % words.count] + " " }
            // Every third line coloured (syntax-highlight / ClearType-like chroma detail).
            let colors = [CGColor(red: 0, green: 0, blue: 0, alpha: 1), CGColor(red: 0.8, green: 0.1, blue: 0.1, alpha: 1),
                          CGColor(red: 0, green: 0, blue: 0, alpha: 1), CGColor(red: 0.1, green: 0.5, blue: 0.1, alpha: 1)]
            drawText(ctx, line, x: 12 * s, y: y, size: 14 * s, color: colors[n % 4])
            y += 18 * s; n += 1
        }
    }

    static func drawFootage(_ ctx: CGContext, _ w: Int, _ h: Int) {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let g = CGGradient(colorsSpace: cs, colors: [CGColor(red: 0.1, green: 0.3, blue: 0.6, alpha: 1),
                                                     CGColor(red: 0.9, green: 0.6, blue: 0.3, alpha: 1)] as CFArray,
                           locations: [0, 1])!
        ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: w, y: h), options: [])
        var seed: UInt64 = 42
        func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 33) / Double(1 << 31) }
        for _ in 0..<(w * h / 40000) {
            ctx.setFillColor(CGColor(red: rnd(), green: rnd(), blue: rnd(), alpha: 0.8))
            let r = 10 + rnd() * Double(h) / 8
            ctx.fillEllipse(in: CGRect(x: rnd() * Double(w), y: rnd() * Double(h), width: r, height: r))
        }
    }
}

/// PNG writer for BGRX buffers.
func writePNG(_ p: UnsafeRawPointer, width: Int, height: Int, stride: Int, crop: InterpRect? = nil, to path: String) {
    let c = crop ?? InterpRect(x: 0, y: 0, width: width, height: height)
    let data = NSMutableData(length: c.width * c.height * 4)!
    let dst = data.mutableBytes.assumingMemoryBound(to: UInt8.self)
    for y in 0..<c.height { memcpy(dst + y * c.width * 4, p + (c.y + y) * stride + c.x * 4, c.width * 4) }
    let provider = CGDataProvider(data: data)!
    let img = CGImage(width: c.width, height: c.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: c.width * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let url = URL(fileURLWithPath: path) as CFURL
    let dest = CGImageDestinationCreateWithURL(url, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, img, nil)
    CGImageDestinationFinalize(dest)
}
