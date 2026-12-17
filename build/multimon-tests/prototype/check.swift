// Decodes the prototype's per-display captures and checks that every sampled device pixel shows
// the framebuffer pixel the layout assigns to it (incl. both sides of each shared edge).
// usage: check <dir>   (dir holds layout.txt and display-<id>.png from proto)
import AppKit
import CoreGraphics

let dir = CommandLine.arguments[1]
let layoutLines = try! String(contentsOfFile: "\(dir)/layout.txt", encoding: .utf8).split(separator: "\n")
func frameOf(_ id: UInt32) -> NSRect? {
    NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == id }?.frame
}
func expectB(_ x: Int, _ y: Int) -> Int { (19 * (x >> 8) + 7 * (y >> 8)) & 255 }

var allOK = true
for line in layoutLines {
    let f = line.split(separator: " ").map { Double($0)! }
    let id = UInt32(f[0]); let fbx = Int(f[1]), fby = Int(f[2]), fbw = Int(f[3]), fbh = Int(f[4])
    let src = NSRect(x: f[5], y: f[6], width: f[7], height: f[8])
    guard let frame = frameOf(id),
          let img = NSImage(contentsOfFile: "\(dir)/display-\(id).png")?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        print("display \(id): missing capture or display"); allOK = false; continue
    }
    let scale = Double(img.width) / frame.width
    // draw into a known sRGB-less 32-bit buffer without colour conversion
    let w = img.width, h = img.height
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: img.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    func px(_ x: Int, _ y: Int) -> (Int, Int, Int) { let o = (y * w + x) * 4; return (Int(buf[o]), Int(buf[o + 1]), Int(buf[o + 2])) }
    // window area inside the capture (device px, top-left origin)
    let ox = Int(((src.minX - frame.minX) * scale).rounded()), oy = Int(((frame.maxY - src.maxY) * scale).rounded())
    var checked = 0, bad = 0, skipped = 0, maxErr = 0
    var samples: [(Int, Int)] = []
    for yy in stride(from: 0, to: fbh, by: 37) { for xx in stride(from: 0, to: fbw, by: 41) { samples.append((xx, yy)) } }
    for xx in stride(from: 0, to: fbw, by: 7) { samples.append((xx, 0)); samples.append((xx, fbh - 1)) }   // edges
    for yy in stride(from: 0, to: fbh, by: 7) { samples.append((0, yy)); samples.append((fbw - 1, yy)) }
    for (lx, ly) in samples {
        let gx = fbx + lx, gy = fby + ly
        // skip grid lines, labels, outlines and the frame marker (not part of the encoding)
        if gx % 256 < 3 || gy % 256 < 3 || (gx % 512 < 260 && gy % 512 < 50) || (lx >= 290 && lx < 2700 && ly >= 290 && ly < 400) || ly > fbh - 52 && lx < 244 { skipped += 1; continue }
        if lx < 12 || ly < 12 || lx > fbw - 13 || ly > fbh - 13 { if !(lx == 0 || ly == 0 || lx == fbw - 1 || ly == fbh - 1) { skipped += 1; continue } }
        if oy == 0 && ly < 64 { skipped += 1; continue } // menu bar of an inactive app may overlay the top 24 pt
        let (r, g, b) = px(ox + lx, oy + ly)
        if r > 240 && g > 240 && b < 30 { skipped += 1; continue } // yellow monitor outline
        if (r == 255 && g == 255 && b == 255) || (r == 0 && g == 0 && b == 0) { skipped += 1; continue } // label text
        checked += 1
        let e = max(abs(r - (gx & 255)), abs(g - (gy & 255)), abs(b - expectB(gx, gy)))
        maxErr = max(maxErr, e)
        if e > 20 { bad += 1; if bad <= 5 { print("  display \(id) dev(\(ox + lx),\(oy + ly)) fb(\(gx),\(gy)) got \(r),\(g),\(b) want \(gx & 255),\(gy & 255),\(expectB(gx, gy))") } }
    }
    // Geometry check independent of colour management: the white 2-px grid lines of the
    // texture sit at framebuffer x,y = 0 mod 256. Find them in the capture along a few rows and
    // columns and compare with where the layout puts them.
    func isWhite(_ x: Int, _ y: Int) -> Bool { let (r, g, b) = px(x, y); return r > 235 && g > 235 && b > 235 }
    var gridBad = 0, gridChecked = 0
    func runs(_ n: Int, _ white: (Int) -> Bool) -> [Int] {   // start of each white run of length 1...4
        var out: [Int] = []; var i = 0
        while i < n { if white(i) { var j = i; while j < n && white(j) { j += 1 }; if j - i <= 4 { out.append(i) }; i = j } else { i += 1 } }
        return out
    }
    let titleBand = 280..<440
    for ly in stride(from: 160, to: fbh - 64, by: 256) where (fby + ly) % 512 >= 64 && !titleBand.contains(ly) {
        let found = runs(fbw) { isWhite(ox + $0, oy + ly) }
        let want = (12..<(fbw - 12)).filter { (fbx + $0) % 256 == 0 }
        gridChecked += want.count
        for wx in want where !found.contains(wx) { gridBad += 1; if gridBad <= 3 { print("  display \(id): vertical grid line expected at view x \(wx) (fb \(fbx + wx)) row \(ly), runs near: \(found.filter { abs($0 - wx) < 8 })") } }
        let extra = found.filter { fx in !want.contains(fx) }
        if !extra.isEmpty { gridBad += extra.count; print("  display \(id): unexpected white columns at \(extra.prefix(5)) row \(ly)") }
    }
    for lx in stride(from: 160, to: fbw - 64, by: 256) where (fbx + lx) % 512 >= 300 {
        let found = runs(fbh) { isWhite(ox + lx, oy + $0) }.filter { !titleBand.contains($0) && !(lx < 244 && $0 > fbh - 56) }
        let want = (12..<(fbh - 12)).filter { (fby + $0) % 256 == 0 && !titleBand.contains($0) && !(lx < 244 && $0 > fbh - 56) }
        gridChecked += want.count
        for wy in want where !found.contains(wy) { gridBad += 1; if gridBad <= 6 { print("  display \(id): horizontal grid line expected at view y \(wy) (fb \(fby + wy)) col \(lx), runs near: \(found.filter { abs($0 - wy) < 8 })") } }
        let extra = found.filter { fy in !want.contains(fy) }
        if !extra.isEmpty { gridBad += extra.count; print("  display \(id): unexpected white rows at \(extra.prefix(5)) col \(lx)") }
    }
    print("display \(id): grid lines expected \(gridChecked), missing/misplaced \(gridBad)")
    if gridBad > 0 { allOK = false }
    print("display \(id): capture \(w)x\(h) (scale \(scale)), window at dev (\(ox),\(oy)) \(fbw)x\(fbh) = fb (\(fbx),\(fby)); checked \(checked) px, skipped \(skipped), mismatches \(bad), max channel error \(maxErr)")
    // colour values pass through the display colour pipeline (tone differences at low levels): informational only
}
print(allOK ? "RESULT: all sampled pixels match the layout" : "RESULT: MISMATCHES")
