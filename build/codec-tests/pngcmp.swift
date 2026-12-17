// Compares two same-size PNGs: identical pixels, per-channel mean abs diff, histogram of the 8 most
// frequent colours in each (flat UI areas), and the max diff among pixels whose colour is one of
// image A's 8 most frequent colours (flat patches; colour accuracy without edges).
import Foundation; import CoreGraphics; import ImageIO
func load(_ p: String) -> (Int, Int, [UInt8]) {
  let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: p) as CFURL, nil)!
  let img = CGImageSourceCreateImageAtIndex(src, 0, nil)!
  let w = img.width, h = img.height; var buf = [UInt8](repeating: 0, count: w*h*4)
  let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
  ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h)); return (w, h, buf) }
let a = load(CommandLine.arguments[1]), b = load(CommandLine.arguments[2])
precondition(a.0 == b.0 && a.1 == b.1)
let n = a.0*a.1; var same = 0; var sum = [0,0,0]; var hist = [UInt32: Int]()
for i in 0..<n { var eq = true; for c in 0..<3 { let d = abs(Int(a.2[i*4+c]) - Int(b.2[i*4+c])); sum[c] += d; if d != 0 { eq = false } }
  if eq { same += 1 }; let k = UInt32(a.2[i*4]) << 16 | UInt32(a.2[i*4+1]) << 8 | UInt32(a.2[i*4+2]); hist[k, default: 0] += 1 }
print(String(format: "identical %.1f%%  mean|d| R %.2f G %.2f B %.2f", Double(same)*100/Double(n), Double(sum[0])/Double(n), Double(sum[1])/Double(n), Double(sum[2])/Double(n)))
let top = hist.sorted { $0.value > $1.value }.prefix(8)
for (k, cnt) in top {
  var md = 0, m = 0, diff = [0,0,0]
  for i in 0..<n where (UInt32(a.2[i*4]) << 16 | UInt32(a.2[i*4+1]) << 8 | UInt32(a.2[i*4+2])) == k {
    m += 1; for c in 0..<3 { let d = Int(b.2[i*4+c]) - Int(a.2[i*4+c]); diff[c] += d; md = max(md, abs(d)) } }
  print(String(format: "A colour (%3d,%3d,%3d) %7d px: B mean offset %+.2f %+.2f %+.2f, max |d| %d", k >> 16, (k >> 8) & 255, k & 255, cnt, Double(diff[0])/Double(m), Double(diff[1])/Double(m), Double(diff[2])/Double(m), md)) }
