// HDR passthrough prototype for Naru (standalone, test-only).
// 1. Synthesises a 1280x720 BT.2020 / PQ test frame with known patches, as 10-bit Y'CbCr 4:2:0.
// 2. Encodes it with VideoToolbox HEVC Main10 (VUI: BT.2020 / PQ / BT.2020 NCL), rebuilds the format
//    description from the raw VPS/SPS/PPS exactly like patch 0001 does, prints the colour extensions.
// 3. Decodes twice: (a) 10-bit 'x420' (HDR path), (b) 8-bit planar like patch 0001 + FreeRDP's
//    full-range BT.709 integer conversion (what Naru shows today).
// 4. Metal compute: Y'CbCr10 -> PQ EOTF -> linear BT.2020 nits -> linear Display P3 relative to an SDR
//    reference white -> tone map to the display's EDR headroom -> rgba16Float. Reads values back.
// 5. Presents in a test window: CAMetalLayer rgba16Float + extendedLinearDisplayP3 + EDR on the built-in
//    XDR display, then on an external SDR display; logs granted headroom and reads back the drawable.
// Usage: hdrproto [--ref 203] [--present linear|pq] [--seconds 4] [--no-window]
import AppKit
import CoreMedia
import CoreVideo
import Metal
import QuartzCore
import VideoToolbox

setvbuf(stdout, nil, _IOLBF, 0)
let W = 1280, H = 720
var refWhite: Float = 203
var presentMode = "linear"
var seconds = 4.0
var showWindow = true
var argi = 1
let args = CommandLine.arguments
while argi < args.count {
    switch args[argi] {
    case "--ref": refWhite = Float(args[argi + 1])!; argi += 1
    case "--present": presentMode = args[argi + 1]; argi += 1
    case "--seconds": seconds = Double(args[argi + 1])!; argi += 1
    case "--no-window": showWindow = false
    default: break
    }
    argi += 1
}

// MARK: - colour maths (reference, CPU)
func pqOETF(_ nits: Double) -> Double { // inverse EOTF: nits -> signal 0..1
    let m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875
    let y = max(nits, 0) / 10000
    let p = pow(y, m1)
    return pow((c1 + c2 * p) / (1 + c3 * p), m2)
}
func pqEOTF(_ e: Double) -> Double {
    let m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875
    let p = pow(max(e, 0), 1 / m2)
    return 10000 * pow(max(p - c1, 0) / (c2 - c3 * p), 1 / m1)
}

struct Patch { let name: String; let x: Int; let y: Int; let w: Int; let h: Int; let rgb: (Double, Double, Double) } // linear BT.2020 nits
var patches: [Patch] = []
let greys: [Double] = [0, 1, 10, 100, 203, 400, 1000, 2000, 4000, 10000]
for (i, n) in greys.enumerated() { patches.append(Patch(name: "grey \(Int(n)) nit", x: i * 128, y: 0, w: 128, h: 144, rgb: (n, n, n))) }
// colour patches (linear BT.2020, nits). sRGB/P3 primaries converted with the standard 3x3 matrices.
let colours: [(String, (Double, Double, Double))] = [
    ("2020 red 100", (100, 0, 0)), ("2020 green 100", (0, 100, 0)), ("2020 blue 100", (0, 0, 100)),
    ("sRGB red 100", (62.74, 6.91, 1.64)), ("P3 red 100", (75.39, 4.57, 0)), ("sRGB green 100", (32.93, 91.95, 8.80)),
    ("2020 red 1000", (1000, 0, 0)), ("yellow 1000", (1000, 1000, 0)), ("white 203", (203, 203, 203)), ("white 600", (600, 600, 600)),
]
for (i, c) in colours.enumerated() { patches.append(Patch(name: c.0, x: i * 128, y: 144, w: 128, h: 144, rgb: c.1)) }

// MARK: - synthesise 10-bit 4:2:0 video-range BT.2020 NCL
func rgbAt(_ x: Int, _ y: Int) -> (Double, Double, Double) {
    if y < 288 {
        let p = patches[(y / 144) * 10 + x / 128]
        return p.rgb
    } else if y < 432 { // PQ signal ramp 0..0.8 (0..~1500 nit) for banding
        let n = pqEOTF(0.8 * Double(x) / Double(W - 1)); return (n, n, n)
    } else if y < 576 { // SDR-style sRGB grey ramp mapped to 0..203 nit
        let v = Double(x) / Double(W - 1); let lin = v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        let n = lin * 203; return (n, n, n)
    } else { return (5, 5, 5) }
}
func ycbcr(_ rgb: (Double, Double, Double)) -> (Double, Double, Double) {
    let r = pqOETF(rgb.0), g = pqOETF(rgb.1), b = pqOETF(rgb.2)
    let y = 0.2627 * r + 0.6780 * g + 0.0593 * b
    return (y, (b - y) / 1.8814, (r - y) / 1.4746)
}
func code10(_ v: Double, luma: Bool) -> UInt16 {
    let c = luma ? 64 + 876 * v : 512 + 896 * v
    return UInt16(max(0, min(1023, (c).rounded())))
}

var srcPB: CVPixelBuffer?
let pbAttrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
precondition(CVPixelBufferCreate(nil, W, H, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, pbAttrs as CFDictionary, &srcPB) == kCVReturnSuccess)
let src = srcPB!
CVPixelBufferLockBaseAddress(src, [])
do {
    let yp = CVPixelBufferGetBaseAddressOfPlane(src, 0)!.assumingMemoryBound(to: UInt16.self)
    let ys = CVPixelBufferGetBytesPerRowOfPlane(src, 0) / 2
    let cp = CVPixelBufferGetBaseAddressOfPlane(src, 1)!.assumingMemoryBound(to: UInt16.self)
    let cs = CVPixelBufferGetBytesPerRowOfPlane(src, 1) / 2
    for y in stride(from: 0, to: H, by: 2) {
        for x in stride(from: 0, to: W, by: 2) {
            var cbS = 0.0, crS = 0.0
            for dy in 0..<2 { for dx in 0..<2 {
                let v = ycbcr(rgbAt(x + dx, y + dy))
                yp[(y + dy) * ys + x + dx] = code10(v.0, luma: true) << 6
                cbS += v.1; crS += v.2
            } }
            cp[(y / 2) * cs + x] = code10(cbS / 4, luma: false) << 6
            cp[(y / 2) * cs + x + 1] = code10(crS / 4, luma: false) << 6
        }
    }
}
CVPixelBufferUnlockBaseAddress(src, [])
CVBufferSetAttachment(src, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
CVBufferSetAttachment(src, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
CVBufferSetAttachment(src, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)

// MARK: - encode HEVC Main10
var enc: VTCompressionSession?
var st = VTCompressionSessionCreate(allocator: nil, width: Int32(W), height: Int32(H), codecType: kCMVideoCodecType_HEVC,
                                    encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
                                    imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &enc)
precondition(st == noErr, "encoder \(st)")
let props: [CFString: Any] = [
    kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_HEVC_Main10_AutoLevel,
    kVTCompressionPropertyKey_RealTime: false,
    kVTCompressionPropertyKey_AllowFrameReordering: false,
    kVTCompressionPropertyKey_Quality: 0.95,
    kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_2020,
    kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
    kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_2020,
]
for (k, v) in props { let s = VTSessionSetProperty(enc!, key: k, value: v as CFTypeRef); if s != noErr { print("set \(k) -> \(s)") } }
var samples: [CMSampleBuffer] = []
let encT0 = CACurrentMediaTime()
for i in 0..<3 {
    VTCompressionSessionEncodeFrame(enc!, imageBuffer: src, presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 30), duration: .invalid,
                                    frameProperties: i == 0 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil, infoFlagsOut: nil) { s, _, sb in
        if s == noErr, let sb { samples.append(sb) } else { print("encode err \(s)") }
    }
}
VTCompressionSessionCompleteFrames(enc!, untilPresentationTimeStamp: .invalid)
print(String(format: "encoded %d frames, %.1f ms, sizes %@", samples.count, (CACurrentMediaTime() - encT0) * 1000,
             samples.map { "\(CMSampleBufferGetTotalSampleSize($0))" }.joined(separator: "/")))

// MARK: - rebuild the format description from raw parameter sets (as patch 0001 does)
let encFmt = CMSampleBufferGetFormatDescription(samples[0])!
var psCount = 0, nalLen: Int32 = 0
CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(encFmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                                                    parameterSetCountOut: &psCount, nalUnitHeaderLengthOut: &nalLen)
var psData: [Data] = []
for i in 0..<psCount {
    var p: UnsafePointer<UInt8>?; var n = 0
    CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(encFmt, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n,
                                                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
    psData.append(Data(bytes: p!, count: n))
}
print("parameter sets: \(psCount) (sizes \(psData.map { $0.count })), NAL length \(nalLen)")
var rebuilt: CMFormatDescription?
do {
    let ptrs = psData.map { d -> UnsafePointer<UInt8> in let m = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count); d.copyBytes(to: m, count: d.count); return UnsafePointer(m) }
    let sizes = psData.map { $0.count }
    st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: ptrs.count, parameterSetPointers: ptrs,
                                                              parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &rebuilt)
    precondition(st == noErr, "rebuild \(st)")
}
let ext = CMFormatDescriptionGetExtensions(rebuilt!) as? [String: Any] ?? [:]
print("format rebuilt from VPS/SPS/PPS (0001 path) extensions:")
for k in ["CVImageBufferColorPrimaries", "CVImageBufferTransferFunction", "CVImageBufferYCbCrMatrix", "FullRangeVideo", "BitsPerComponent", "CVFieldCount"] {
    print("  \(k) = \(ext[k].map { "\($0)" } ?? "(absent)")")
}

// MARK: - decode
func decode(_ fmtType: OSType) -> (CVPixelBuffer, Double)? {
    var dec: VTDecompressionSession?
    let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: fmtType, kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
    let s = VTDecompressionSessionCreate(allocator: nil, formatDescription: rebuilt!, decoderSpecification: nil, imageBufferAttributes: attrs as CFDictionary,
                                         outputCallback: nil, decompressionSessionOut: &dec)
    guard s == noErr, let dec else { print("decoder create \(s)"); return nil }
    var out: CVPixelBuffer?
    var times: [Double] = []
    for orig in samples {
        // re-wrap the access unit with the rebuilt format, as patch 0001 does with its own CMSampleBuffers
        var sbOut: CMSampleBuffer?
        var sz = CMSampleBufferGetTotalSampleSize(orig)
        precondition(CMSampleBufferCreateReady(allocator: nil, dataBuffer: CMSampleBufferGetDataBuffer(orig), formatDescription: rebuilt!, sampleCount: 1,
                                               sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &sz, sampleBufferOut: &sbOut) == noErr)
        let sb = sbOut!
        let t0 = CACurrentMediaTime()
        let ds = VTDecompressionSessionDecodeFrame(dec, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { s, _, img, _, _ in
            if s == noErr, let img { out = img } else { print("decode err \(s)") }
        }
        if ds != noErr { print("DecodeFrame returned \(ds)") }
        VTDecompressionSessionWaitForAsynchronousFrames(dec)
        times.append((CACurrentMediaTime() - t0) * 1000)
    }
    var hw: CFBoolean?
    VTSessionCopyProperty(dec, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, allocator: nil, valueOut: &hw)
    print("decode \(fourcc(fmtType)): hw=\(hw.map { $0 == kCFBooleanTrue } ?? false), ms/frame \(times.map { String(format: "%.2f", $0) }.joined(separator: " "))")
    VTDecompressionSessionInvalidate(dec)
    return out.map { ($0, times.last!) }
}
func fourcc(_ t: OSType) -> String { String(bytes: [UInt8(t >> 24 & 255), UInt8(t >> 16 & 255), UInt8(t >> 8 & 255), UInt8(t & 255)], encoding: .ascii)! }

guard let (dec10, _) = decode(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) else { exit(1) }
let att = CVBufferCopyAttachments(dec10, .shouldPropagate) as? [String: Any] ?? [:]
print("decoded 10-bit buffer attachments: primaries=\(att["CVImageBufferColorPrimaries"] ?? "-") transfer=\(att["CVImageBufferTransferFunction"] ?? "-") matrix=\(att["CVImageBufferYCbCrMatrix"] ?? "-")")

// code value accuracy at patch centres + banding in the PQ ramp
func lumaCodes10(_ pb: CVPixelBuffer, _ x: Int, _ y: Int) -> (Int, Int, Int) {
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt16.self)
    let ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2
    let cp = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt16.self)
    let cs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1) / 2
    return (Int(yp[y * ys + x] >> 6), Int(cp[(y / 2) * cs + (x & ~1)] >> 6), Int(cp[(y / 2) * cs + (x & ~1) + 1] >> 6))
}
var maxErr = 0
for p in patches {
    let e = ycbcr(p.rgb)
    let want = (Int(code10(e.0, luma: true)), Int(code10(e.1, luma: false)), Int(code10(e.2, luma: false)))
    let got = lumaCodes10(dec10, p.x + p.w / 2, p.y + p.h / 2)
    maxErr = max(maxErr, abs(want.0 - got.0), abs(want.1 - got.1), abs(want.2 - got.2))
}
print("10-bit round trip: max |code error| at 20 patch centres = \(maxErr) (10-bit codes)")
var ramp10 = Set<Int>()
for x in 0..<W { ramp10.insert(lumaCodes10(dec10, x, 360).0) }

// today's path: 8-bit planar (0001 asks kCVPixelFormatType_420YpCbCr8Planar[FullRange]) + FreeRDP BT.709 full-range integer maths
let fullRange = (ext["FullRangeVideo"] as? Bool) ?? false
let today8 = decode(fullRange ? kCVPixelFormatType_420YpCbCr8PlanarFullRange : kCVPixelFormatType_420YpCbCr8Planar)!.0
func freerdpBGRX(_ pb: CVPixelBuffer, _ x: Int, _ y: Int) -> (Int, Int, Int) { // prim_internal.h YUV2R/G/B
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    func pl(_ i: Int, _ xx: Int, _ yy: Int) -> Int { Int(CVPixelBufferGetBaseAddressOfPlane(pb, i)!.assumingMemoryBound(to: UInt8.self)[yy * CVPixelBufferGetBytesPerRowOfPlane(pb, i) + xx]) }
    let Y = pl(0, x, y), U = pl(1, x / 2, y / 2) - 128, V = pl(2, x / 2, y / 2) - 128
    func clip(_ v: Int) -> Int { max(0, min(255, v >> 8)) }
    return (clip(256 * Y + 403 * V), clip(256 * Y - 48 * U - 120 * V), clip(256 * Y + 475 * U))
}
func srgbToNits(_ c: Int, white: Double = 100) -> Double { let v = Double(c) / 255; return (v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)) * white }
print("TODAY (patch 0001 8-bit + FreeRDP BT.709 full-range -> sRGB layer), per patch: intended nits -> shown RGB8 (≈ nits at 100-nit SDR white)")
for p in patches {
    let c = freerdpBGRX(today8, p.x + p.w / 2, p.y + p.h / 2)
    print(String(format: "  %-16@ intended (%.0f,%.0f,%.0f) -> RGB8 (%3d,%3d,%3d) ≈ (%.0f,%.0f,%.0f) nit", p.name as NSString, p.rgb.0, p.rgb.1, p.rgb.2, c.0, c.1, c.2,
                 srgbToNits(c.0), srgbToNits(c.1), srgbToNits(c.2)))
}
var ramp8 = Set<Int>()
do {
    CVPixelBufferLockBaseAddress(today8, .readOnly)
    let p = CVPixelBufferGetBaseAddressOfPlane(today8, 0)!.assumingMemoryBound(to: UInt8.self); let s = CVPixelBufferGetBytesPerRowOfPlane(today8, 0)
    for x in 0..<W { ramp8.insert(Int(p[360 * s + x])) }
    CVPixelBufferUnlockBaseAddress(today8, .readOnly)
}
print("PQ ramp (0..~1500 nit over 1280 px): distinct luma codes 10-bit decode = \(ramp10.count), 8-bit decode = \(ramp8.count)")

// MARK: - VTPixelTransferSession HDR->SDR (candidate for the CPU/BGRX path)
do {
    var xfer: VTPixelTransferSession?
    precondition(VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &xfer) == noErr)
    VTSessionSetProperty(xfer!, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
    VTSessionSetProperty(xfer!, key: kVTPixelTransferPropertyKey_DestinationTransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
    VTSessionSetProperty(xfer!, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
    var dst: CVPixelBuffer?
    CVPixelBufferCreate(nil, W, H, kCVPixelFormatType_32BGRA, pbAttrs as CFDictionary, &dst)
    let t0 = CACurrentMediaTime()
    let xs = VTPixelTransferSessionTransferImage(xfer!, from: dec10, to: dst!)
    let ms = (CACurrentMediaTime() - t0) * 1000
    print(String(format: "VTPixelTransferSession x420 PQ/2020 -> 32BGRA 709: status %d, %.2f ms (first call)", xs, ms))
    if xs == noErr {
        let t1 = CACurrentMediaTime(); _ = VTPixelTransferSessionTransferImage(xfer!, from: dec10, to: dst!)
        print(String(format: "   second call %.2f ms; patch values (BGRA->RGB8):", (CACurrentMediaTime() - t1) * 1000))
        CVPixelBufferLockBaseAddress(dst!, .readOnly)
        let b = CVPixelBufferGetBaseAddress(dst!)!.assumingMemoryBound(to: UInt8.self); let bs = CVPixelBufferGetBytesPerRow(dst!)
        for p in patches { let o = (p.y + p.h / 2) * bs + (p.x + p.w / 2) * 4
            print(String(format: "   %-16@ -> (%3d,%3d,%3d)", p.name as NSString, b[o + 2], b[o + 1], b[o])) }
        CVPixelBufferUnlockBaseAddress(dst!, .readOnly)
    }
}

// MARK: - Metal conversion
let device = MTLCreateSystemDefaultDevice()!
let queue = device.makeCommandQueue()!
let shaderSrc = """
#include <metal_stdlib>
using namespace metal;
struct P { float refWhite; float headroom; uint mode; uint pad; };
static float pqEOTF(float e) { // -> nits
  const float m1 = 0.1593017578125, m2 = 78.84375, c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875;
  float p = pow(max(e, 0.0), 1.0 / m2);
  return 10000.0 * pow(max(p - c1, 0.0) / (c2 - c3 * p), 1.0 / m1);
}
static float3 shoulder(float3 rgb, float H) { // identity below the knee, exponential roll-off to H above it
  float m = max(rgb.r, max(rgb.g, rgb.b));
  float k = (H > 1.0) ? max(1.0, 0.75 * H) : 0.8 * H;
  if (m <= k) return rgb;
  float y = k + (H - k) * (1.0 - exp(-(m - k) / (H - k)));
  return rgb * (y / m);
}
kernel void convert(texture2d<float, access::sample> lum [[texture(0)]], texture2d<float, access::sample> chr [[texture(1)]],
                    texture2d<float, access::write> outT [[texture(2)]], constant P& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= outT.get_width() || gid.y >= outT.get_height()) return;
  constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_edge);
  float yv = lum.sample(s, float2(gid) + 0.5).r * 65535.0 / 64.0;            // 10-bit code (MSB-aligned in 16 bits)
  float2 cv = chr.sample(s, (float2(gid) + 0.5) * 0.5).rg * 65535.0 / 64.0;
  float Y = (yv - 64.0) / 876.0, Cb = (cv.x - 512.0) / 896.0, Cr = (cv.y - 512.0) / 896.0;
  float R = Y + 1.4746 * Cr, B = Y + 1.8814 * Cb, G = (Y - 0.2627 * R - 0.0593 * B) / 0.6780;   // BT.2020 NCL
  float3 e = float3(R, G, B);
  if (p.mode == 1) { outT.write(float4(clamp(e, 0.0, 1.0), 1.0), gid); return; }    // PQ passthrough (itur_2100_PQ layer)
  float3 nits = float3(pqEOTF(e.r), pqEOTF(e.g), pqEOTF(e.b));
  const float3x3 m2020toP3 = float3x3(float3(1.3435783, -0.0652975, 0.0028218), float3(-0.2821797, 1.0757879, -0.0195985), float3(-0.0613986, -0.0104905, 1.0167767));
  float3 rel = (m2020toP3 * nits) / p.refWhite;      // 1.0 = SDR reference white
  outT.write(float4(shoulder(rel, p.headroom), 1.0), gid);
}
struct V { float4 pos [[position]]; float2 uv; };
vertex V vtx(uint vid [[vertex_id]]) { float2 q = float2((vid << 1) & 2, vid & 2); V o; o.pos = float4(q * 2.0 - 1.0, 0, 1); o.uv = float2(q.x, 1.0 - q.y); return o; }
fragment float4 frag(V in [[stage_in]], texture2d<float> t [[texture(0)]]) { constexpr sampler s(filter::linear); return t.sample(s, in.uv); }
"""
let lib = try! device.makeLibrary(source: shaderSrc, options: nil)
let convPSO = try! device.makeComputePipelineState(function: lib.makeFunction(name: "convert")!)
var texCache: CVMetalTextureCache?
CVMetalTextureCacheCreate(nil, nil, device, nil, &texCache)
func planeTex(_ pb: CVPixelBuffer, _ plane: Int, _ fmt: MTLPixelFormat) -> (CVMetalTexture, MTLTexture) {
    var t: CVMetalTexture?
    let s = CVMetalTextureCacheCreateTextureFromImage(nil, texCache!, pb, nil, fmt, CVPixelBufferGetWidthOfPlane(pb, plane), CVPixelBufferGetHeightOfPlane(pb, plane), plane, &t)
    precondition(s == kCVReturnSuccess, "texture \(s)")
    return (t!, CVMetalTextureGetTexture(t!)!)
}
let (lumCV, lumT) = planeTex(dec10, 0, .r16Unorm)
let (chrCV, chrT) = planeTex(dec10, 1, .rg16Unorm)
_ = (lumCV, chrCV)
let od = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: W, height: H, mipmapped: false)
od.usage = [.shaderWrite, .shaderRead]; od.storageMode = .shared
let outTex = device.makeTexture(descriptor: od)!
struct Params { var refWhite: Float; var headroom: Float; var mode: UInt32; var pad: UInt32 = 0 }

func convert(headroom: Float, mode: UInt32) -> Double {
    var p = Params(refWhite: refWhite, headroom: headroom, mode: mode)
    let cb = queue.makeCommandBuffer()!
    let ce = cb.makeComputeCommandEncoder()!
    ce.setComputePipelineState(convPSO)
    ce.setTexture(lumT, index: 0); ce.setTexture(chrT, index: 1); ce.setTexture(outTex, index: 2)
    ce.setBytes(&p, length: MemoryLayout<Params>.size, index: 0)
    ce.dispatchThreads(MTLSize(width: W, height: H, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
    ce.endEncoding(); cb.commit(); cb.waitUntilCompleted()
    return (cb.gpuEndTime - cb.gpuStartTime) * 1000
}
func readHalf4(_ t: MTLTexture, _ x: Int, _ y: Int) -> (Float, Float, Float) {
    var px = [Float16](repeating: 0, count: 4)
    t.getBytes(&px, bytesPerRow: 8, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
    return (Float(px[0]), Float(px[1]), Float(px[2]))
}
func expectedRel(_ p: Patch) -> (Double, Double, Double) {
    let m: [[Double]] = [[1.3435783, -0.2821797, -0.0613986], [-0.0652975, 1.0757879, -0.0104905], [0.0028218, -0.0195985, 1.0167767]]
    let v = [p.rgb.0, p.rgb.1, p.rgb.2]
    func row(_ r: [Double]) -> Double { (r[0] * v[0] + r[1] * v[1] + r[2] * v[2]) / Double(refWhite) }
    return (row(m[0]), row(m[1]), row(m[2]))
}
func report(_ label: String, headroom: Float) {
    let ms = convert(headroom: headroom, mode: 0)
    print(String(format: "GPU convert (%@, headroom %.2f, ref white %.0f nit): %.3f ms for %dx%d", label as NSString, headroom, refWhite, ms, W, H))
    var maxRelErr = 0.0
    for p in patches {
        let g = readHalf4(outTex, p.x + p.w / 2, p.y + p.h / 2)
        let e = expectedRel(p)
        let peak = max(e.0, e.1, e.2)
        if peak <= Double(headroom) * 0.74 && peak > 0.05 { // untouched by the shoulder: check accuracy
            let err = max(abs(Double(g.0) - e.0), abs(Double(g.1) - e.1), abs(Double(g.2) - e.2)) / peak
            maxRelErr = max(maxRelErr, err)
        }
        print(String(format: "   %-16@ want lin-P3 (%.3f, %.3f, %.3f)  got (%.3f, %.3f, %.3f)", p.name as NSString, e.0, e.1, e.2, g.0, g.1, g.2))
    }
    print(String(format: "   max relative error on patches below the knee: %.2f %%", maxRelErr * 100))
}
report("XDR potential", headroom: 16)
report("headroom 4", headroom: 4)
report("SDR display fallback", headroom: 1)

// MARK: - presentation
if !showWindow { exit(0) }
final class Presenter: NSObject {
    let layer = CAMetalLayer()
    let window: NSWindow
    let rpso: MTLRenderPipelineState
    var frames = 0
    init(screen: NSScreen) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Naru HDR prototype (test window)"
        window.isReleasedWhenClosed = false
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        v.wantsLayer = true
        v.layer = layer
        window.contentView = v
        layer.device = device
        layer.pixelFormat = .rgba16Float
        layer.framebufferOnly = false
        layer.wantsExtendedDynamicRangeContent = true
        if presentMode == "pq" {
            layer.colorspace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)
            layer.edrMetadata = CAEDRMetadata.hdr10(minLuminance: 0.005, maxLuminance: 1000, opticalOutputScale: 100)
        } else {
            layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "vtx"); d.fragmentFunction = lib.makeFunction(name: "frag")
        d.colorAttachments[0].pixelFormat = .rgba16Float
        rpso = try! device.makeRenderPipelineState(descriptor: d)
        super.init()
        move(to: screen)
        window.orderFrontRegardless()
    }
    func move(to screen: NSScreen) {
        let f = screen.visibleFrame
        window.setFrameOrigin(NSPoint(x: f.maxX - 660, y: f.minY + 20)) // own test window, bottom-right corner
        layer.contentsScale = screen.backingScaleFactor
        layer.drawableSize = CGSize(width: 640 * screen.backingScaleFactor, height: 360 * screen.backingScaleFactor)
    }
    func draw(headroom: Float) -> (Float, Float, Float)? {
        _ = convert(headroom: headroom, mode: presentMode == "pq" ? 1 : 0)
        guard let drawable = layer.nextDrawable() else { return nil }
        let cb = queue.makeCommandBuffer()!
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture; rp.colorAttachments[0].loadAction = .clear; rp.colorAttachments[0].storeAction = .store
        let re = cb.makeRenderCommandEncoder(descriptor: rp)!
        re.setRenderPipelineState(rpso); re.setFragmentTexture(outTex, index: 0)
        re.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); re.endEncoding()
        // read back the drawable pre-display at the "grey 1000 nit" patch centre (patch 6, row 0)
        let buf = device.makeBuffer(length: 8, options: .storageModeShared)!
        let dt = drawable.texture
        let bx = Int(Double(6 * 128 + 64) / Double(W) * Double(dt.width)), by = Int(72.0 / Double(H) * Double(dt.height))
        let bl = cb.makeBlitCommandEncoder()!
        bl.copy(from: dt, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: bx, y: by, z: 0), sourceSize: MTLSize(width: 1, height: 1, depth: 1),
                to: buf, destinationOffset: 0, destinationBytesPerRow: 8, destinationBytesPerImage: 8)
        bl.endEncoding()
        cb.present(drawable); cb.commit(); cb.waitUntilCompleted()
        frames += 1
        let h = buf.contents().assumingMemoryBound(to: Float16.self)
        return (Float(h[0]), Float(h[1]), Float(h[2]))
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let screens = NSScreen.screens
let xdr = screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! UInt32) == CGMainDisplayID() && $0.maximumPotentialExtendedDynamicRangeColorComponentValue > 1 }
    ?? screens.first { $0.maximumPotentialExtendedDynamicRangeColorComponentValue > 1 } ?? screens[0]
let sdr = screens.first { $0.maximumPotentialExtendedDynamicRangeColorComponentValue <= 1 }
var plan: [(NSScreen, String)] = [(xdr, "XDR")]
if let sdr { plan.append((sdr, "SDR")) }
var presenter: Presenter!
var stepIndex = 0
var stepStart = 0.0
var samplesLog: [String] = []
var screenChanges = 0
NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: nil, queue: .main) { _ in screenChanges += 1 }
NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in print("  (screen parameters changed)") }

DispatchQueue.main.async {
    presenter = Presenter(screen: plan[0].0)
    stepStart = CACurrentMediaTime()
    print("presenting on \(plan[0].1) display '\(plan[0].0.localizedName)', layer \(presentMode == "pq" ? "rgba16Float + itur_2100_PQ + CAEDRMetadata.hdr10" : "rgba16Float + extendedLinearDisplayP3"), wantsEDR=true")
    var lastLog = 0.0
    Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { t in
        let (scr, label) = plan[stepIndex]
        let screen = presenter.window.screen ?? scr
        let cur = Float(screen.maximumExtendedDynamicRangeColorComponentValue)
        let pot = Float(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)
        let px = presenter.draw(headroom: cur)
        let el = CACurrentMediaTime() - stepStart
        if el - lastLog >= 0.5 || lastLog == 0 {
            lastLog = el
            print(String(format: "  [%@ t=%.1fs] window on '%@'  EDR current %.3f  potential %.1f  reference %.1f  drawable@grey1000 = (%.3f, %.3f, %.3f)",
                         label as NSString, el, screen.localizedName as NSString, cur, pot, Float(screen.maximumReferenceExtendedDynamicRangeColorComponentValue),
                         px?.0 ?? -1, px?.1 ?? -1, px?.2 ?? -1))
        }
        if el >= seconds {
            let wid = presenter.window.windowNumber
            let shot = "/private/tmp/claude-501/s/040464070820/scratchpad/hdr/proto/shot-\(label)-\(presentMode).png"
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture"); p.arguments = ["-x", "-o", "-l", "\(wid)", shot]
            try? p.run(); p.waitUntilExit()
            print("  screenshot (SDR, for eyes only): \(shot)")
            stepIndex += 1; lastLog = 0
            if stepIndex >= plan.count {
                t.invalidate()
                print("frames presented \(presenter.frames), window screen-change notifications \(screenChanges)")
                presenter.window.close()
                app.terminate(nil)
                return
            }
            presenter.move(to: plan[stepIndex].0)
            stepStart = CACurrentMediaTime()
            print("moved test window to \(plan[stepIndex].1) display '\(plan[stepIndex].0.localizedName)'")
        }
    }
}
app.run()
