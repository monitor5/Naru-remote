import Foundation
import Metal

/// GPU side of the interpolator: colour conversion into the VT processing buffers and the
/// composite of generated pixels over the real frame. Compiled from source at runtime, like
/// MetalRenderer's shaders (a plain SwiftPM target has no .metal build step).
final class InterpolationKernels {
    let toNV12: MTLComputePipelineState
    let composite: MTLComputePipelineState
    let staticTiles: MTLComputePipelineState
    static let tileSize = 16

    /// Must match the Swift structs below (all 4-byte scalars, no padding surprises).
    struct ConvertParams {
        var srcOrigin: SIMD2<Float>   // frame px of the processing window's top-left
        var srcScale: SIMD2<Float>    // frame px per processing px
        var procSize: SIMD2<UInt32>   // processing size (luma)
        var histOffset: UInt32        // 0 or 32: which histogram to accumulate
        var taps: UInt32              // 1 = bilinear, 2 = 2×2 bilinear taps (downscale)
    }

    struct CompositeParams {
        var regionOrigin: SIMD2<UInt32>  // frame px
        var regionSize: SIMD2<UInt32>
        var srcOrigin: SIMD2<Float>
        var srcScale: SIMD2<Float>
        var procSize: SIMD2<Float>
        var exactGuard: UInt32
        var pad: UInt32 = 0
    }

    static let histogramBins = 32

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct ConvertParams { float2 srcOrigin; float2 srcScale; uint2 procSize; uint histOffset; uint taps; };
    struct CompositeParams { uint2 regionOrigin; uint2 regionSize; float2 srcOrigin; float2 srcScale; float2 procSize; uint exactGuard; uint pad; };

    constexpr sampler pixLinear(coord::pixel, filter::linear, address::clamp_to_edge);

    // BT.709, video range (VT low-latency interpolation accepts only '420v').
    static inline float3 rgbToYcc(float3 c) {
        float y = dot(c, float3(0.2126, 0.7152, 0.0722));
        return float3((16.0 + 219.0 * y) / 255.0,
                      (128.0 + 224.0 * (c.b - y) / 1.8556) / 255.0,
                      (128.0 + 224.0 * (c.r - y) / 1.5748) / 255.0);
    }
    static inline float3 yccToRgb(float y8, float2 cbcr8) {
        float y = (y8 * 255.0 - 16.0) / 219.0;
        float cb = (cbcr8.x * 255.0 - 128.0) / 224.0;
        float cr = (cbcr8.y * 255.0 - 128.0) / 224.0;
        float r = y + 1.5748 * cr;
        float b = y + 1.8556 * cb;
        float g = (y - 0.2126 * r - 0.0722 * b) / 0.7152;
        return saturate(float3(r, g, b));
    }

    static inline float3 fetch(texture2d<float> src, float2 p, float2 scale, uint taps) {
        if (taps <= 1) { return src.sample(pixLinear, p).rgb; }
        float2 o = scale * 0.25;
        return 0.25 * (src.sample(pixLinear, p + float2(-o.x, -o.y)).rgb +
                       src.sample(pixLinear, p + float2( o.x, -o.y)).rgb +
                       src.sample(pixLinear, p + float2(-o.x,  o.y)).rgb +
                       src.sample(pixLinear, p + float2( o.x,  o.y)).rgb);
    }

    // One thread per 2×2 luma block (= one chroma sample).
    kernel void interp_to_nv12(texture2d<float> src [[texture(0)]],
                               texture2d<float, access::write> lumaOut [[texture(1)]],
                               texture2d<float, access::write> chromaOut [[texture(2)]],
                               constant ConvertParams& P [[buffer(0)]],
                               device atomic_uint* hist [[buffer(1)]],
                               uint2 gid [[thread_position_in_grid]]) {
        uint2 halfSize = P.procSize / 2;
        if (gid.x >= halfSize.x || gid.y >= halfSize.y) return;
        float2 cbcr = float2(0.0);
        for (uint dy = 0; dy < 2; dy++) {
            for (uint dx = 0; dx < 2; dx++) {
                uint2 q = gid * 2 + uint2(dx, dy);
                float2 p = P.srcOrigin + (float2(q) + 0.5) * P.srcScale;
                float3 ycc = rgbToYcc(fetch(src, p, P.srcScale, P.taps));
                lumaOut.write(float4(ycc.x), q);
                cbcr += ycc.yz;
                if (dx == 0 && dy == 0 && (gid.x & 1) == 0 && (gid.y & 1) == 0) {
                    uint bin = min(31u, uint(ycc.x * 32.0));
                    atomic_fetch_add_explicit(&hist[P.histOffset + bin], 1u, memory_order_relaxed);
                }
            }
        }
        chromaOut.write(float4(cbcr * 0.25, 0.0, 0.0), gid);
    }

    // 1 where every pixel of the 16×16 tile is bit-identical in prev and cur.
    kernel void interp_static_tiles(texture2d<float, access::read> prevTex [[texture(0)]],
                                    texture2d<float, access::read> curTex [[texture(1)]],
                                    texture2d<uint, access::write> tiles [[texture(2)]],
                                    constant CompositeParams& P [[buffer(0)]],
                                    uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= tiles.get_width() || gid.y >= tiles.get_height()) return;
        uint2 o = P.regionOrigin + gid * 16;
        uint2 e = min(o + 16, P.regionOrigin + P.regionSize);
        uint same = 1;
        for (uint y = o.y; y < e.y && same; y++) {
            for (uint x = o.x; x < e.x; x++) {
                if (any(prevTex.read(uint2(x, y)).rgb != curTex.read(uint2(x, y)).rgb)) { same = 0; break; }
            }
        }
        tiles.write(uint4(same), gid);
    }

    // Generated pixels over the real frame, inside the changed box only.
    // Real pixel wins (a) where the 3×3 tiles around the pixel are all static (text and UI
    // away from motion stay exact), and (b) with the per-pixel guard, where prev == cur and the
    // generated pixel agrees with it anyway (|Δ| < 0.25): a plain prev == cur test would erase
    // moving content passing over pixels that happen to match in both real frames
    // (e.g. text inside a moving window over its white background).
    kernel void interp_composite(texture2d<float, access::read> prevTex [[texture(0)]],
                                 texture2d<float, access::read> curTex [[texture(1)]],
                                 texture2d<float> genLuma [[texture(2)]],
                                 texture2d<float> genChroma [[texture(3)]],
                                 texture2d<float, access::write> outTex [[texture(4)]],
                                 texture2d<uint, access::read> tiles [[texture(5)]],
                                 constant CompositeParams& P [[buffer(0)]],
                                 device const uchar* dirtyMask [[buffer(1)]],
                                 uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= P.regionSize.x || gid.y >= P.regionSize.y) return;
        uint2 p = P.regionOrigin + gid;
        float4 a = prevTex.read(p);
        // Outside the frame's dirty rectangles nothing changed: always the real pixel (the
        // changed box R is their bounding box and may cover unchanged pixels between them).
        if (dirtyMask[gid.y * P.regionSize.x + gid.x] == 0) { outTex.write(float4(a.rgb, 1.0), p); return; }
        int2 t = int2(gid / 16);
        int2 tn = int2(tiles.get_width(), tiles.get_height());
        bool allStatic = true;
        for (int dy = -1; dy <= 1 && allStatic; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                int2 q = t + int2(dx, dy);
                if (q.x < 0 || q.y < 0 || q.x >= tn.x || q.y >= tn.y) continue;
                if (tiles.read(uint2(q)).r == 0) { allStatic = false; break; }
            }
        }
        if (allStatic) { outTex.write(float4(a.rgb, 1.0), p); return; }
        float2 q = (float2(p) + 0.5 - P.srcOrigin) / P.srcScale;
        q = clamp(q, float2(0.5), P.procSize - 0.5);
        float y = genLuma.sample(pixLinear, q).r;
        float2 c = genChroma.sample(pixLinear, q * 0.5).rg;
        float3 g = yccToRgb(y, c);
        if (P.exactGuard != 0) {
            float4 b = curTex.read(p);
            if (all(a.rgb == b.rgb) && all(abs(g - a.rgb) < 0.25)) { outTex.write(float4(a.rgb, 1.0), p); return; }
        }
        outTex.write(float4(g, 1.0), p);
    }
    """

    private static let cacheLock = NSLock()
    private static var cache: [UInt64: InterpolationKernels] = [:]

    /// One compiled set per GPU (compiling per session costs time and memory).
    static func shared(device: MTLDevice) throws -> InterpolationKernels {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let k = cache[device.registryID] { return k }
        let k = try InterpolationKernels(device: device)
        cache[device.registryID] = k
        return k
    }

    init(device: MTLDevice) throws {
        let lib = try device.makeLibrary(source: Self.source, options: nil)
        guard let f1 = lib.makeFunction(name: "interp_to_nv12"),
              let f2 = lib.makeFunction(name: "interp_composite"),
              let f3 = lib.makeFunction(name: "interp_static_tiles") else {
            throw NSError(domain: "naru.interp", code: 1, userInfo: [NSLocalizedDescriptionKey: "kernel missing"])
        }
        toNV12 = try device.makeComputePipelineState(function: f1)
        composite = try device.makeComputePipelineState(function: f2)
        staticTiles = try device.makeComputePipelineState(function: f3)
    }

    static func threadgroups(_ pso: MTLComputePipelineState, width: Int, height: Int) -> (MTLSize, MTLSize) {
        let w = pso.threadExecutionWidth
        let h = max(1, pso.maxTotalThreadsPerThreadgroup / w)
        let tg = MTLSize(width: w, height: min(h, 16), depth: 1)
        let groups = MTLSize(width: (width + tg.width - 1) / tg.width,
                             height: (height + tg.height - 1) / tg.height, depth: 1)
        return (groups, tg)
    }
}
