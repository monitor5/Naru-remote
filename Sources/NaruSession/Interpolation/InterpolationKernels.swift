import Foundation
import Metal

/// GPU side of the interpolator: colour conversion into the VT processing buffers and the
/// composite of generated pixels over the real frame. Compiled from source at runtime, like
/// MetalRenderer's shaders (a plain SwiftPM target has no .metal build step).
final class InterpolationKernels {
    let toNV12: MTLComputePipelineState
    let composite: MTLComputePipelineState
    let staticTiles: MTLComputePipelineState
    let analyze: MTLComputePipelineState
    let searchCoarse: MTLComputePipelineState
    let searchFine: MTLComputePipelineState
    let shiftComposite: MTLComputePipelineState
    static let tileSize = 16
    /// Coarse search grid: luma averaged over 4×4 blocks.
    static let coarseFactor = 4

    struct AnalyzeParams {
        var regionOrigin: SIMD2<UInt32>
        var regionSize: SIMD2<UInt32>
        var coarseSize: SIMD2<UInt32>
        var factor: UInt32
        var pad: UInt32 = 0
    }

    struct SearchParams {
        var regionOrigin: SIMD2<UInt32>   // fine search only
        var size: SIMD2<UInt32>           // coarse grid size / region size
        var stride: UInt32                // sample every `stride` px in x and y
        var slices: UInt32                // rows split over this many threads per candidate
        var tol: Float
        var candCount: UInt32
    }

    struct ShiftParams {
        var regionOrigin: SIMD2<UInt32>
        var regionSize: SIMD2<UInt32>
        var u: SIMD2<Int32>        // round(v · phase): prev is sampled at p − u
        var w: SIMD2<Int32>        // v − u: cur is sampled at p + w
        var v: SIMD2<Int32>
        var frameSize: SIMD2<Int32>
        var tol: Float
        var nearCur: UInt32
        var viewport: UInt32
        var pad: UInt32 = 0
    }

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
    /// analyze counters: in-mask px, changed px (prev != cur), static px (prev == cur).
    static let analyzeCounters = 3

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
        // Strict guard: a pixel identical in both real frames is the real pixel, always.
        if (P.exactGuard == 1) {
            float4 b = curTex.read(p);
            if (all(a.rgb == b.rgb)) { outTex.write(float4(a.rgb, 1.0), p); return; }
        }
        int2 t = int2(gid / 16);
        int2 tn = int2(tiles.get_width(), tiles.get_height());
        bool allStatic = P.exactGuard == 2;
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
        if (P.exactGuard == 2) {
            float4 b = curTex.read(p);
            if (all(a.rgb == b.rgb) && all(abs(g - a.rgb) < 0.25)) { outTex.write(float4(a.rgb, 1.0), p); return; }
        }
        outTex.write(float4(g, 1.0), p);
    }

    static inline float lumaOf(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }
    static inline float maxDiff(float3 a, float3 b) { float3 d = abs(a - b); return max(d.x, max(d.y, d.z)); }

    struct AnalyzeParams { uint2 regionOrigin; uint2 regionSize; uint2 coarseSize; uint factor; uint pad; };
    struct SearchParams { uint2 regionOrigin; uint2 size; uint stride; uint slices; float tol; uint candCount; };
    struct ShiftParams { uint2 regionOrigin; uint2 regionSize; int2 u; int2 w; int2 v; int2 frameSize; float tol; uint nearCur; uint viewport; uint pad; };

    // Per coarse block (factor×factor px of the changed box): mean luma of prev and cur, whether
    // any in-mask pixel changed, and the in-mask / changed / static pixel counts.
    kernel void interp_analyze(texture2d<float, access::read> prevTex [[texture(0)]],
                               texture2d<float, access::read> curTex [[texture(1)]],
                               constant AnalyzeParams& P [[buffer(0)]],
                               device const uchar* dirtyMask [[buffer(1)]],
                               device float* coarsePrev [[buffer(2)]],
                               device float* coarseCur [[buffer(3)]],
                               device uchar* coarseChanged [[buffer(4)]],
                               device atomic_uint* counts [[buffer(5)]],
                               uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= P.coarseSize.x || gid.y >= P.coarseSize.y) return;
        uint2 o = gid * P.factor;
        uint2 e = min(o + P.factor, P.regionSize);
        float sp = 0, sc = 0; uint n = 0, inMask = 0, changed = 0, same = 0;
        for (uint y = o.y; y < e.y; y++) {
            for (uint x = o.x; x < e.x; x++) {
                uint2 p = P.regionOrigin + uint2(x, y);
                float3 a = prevTex.read(p).rgb, b = curTex.read(p).rgb;
                sp += lumaOf(a); sc += lumaOf(b); n++;
                if (dirtyMask[y * P.regionSize.x + x] == 0) continue;
                inMask++;
                if (all(a == b)) same++; else changed++;
            }
        }
        uint i = gid.y * P.coarseSize.x + gid.x;
        coarsePrev[i] = sp / float(max(n, 1u));
        coarseCur[i] = sc / float(max(n, 1u));
        coarseChanged[i] = changed > 0 ? 1 : 0;
        if (inMask) atomic_fetch_add_explicit(&counts[0], inMask, memory_order_relaxed);
        if (changed) atomic_fetch_add_explicit(&counts[1], changed, memory_order_relaxed);
        if (same) atomic_fetch_add_explicit(&counts[2], same, memory_order_relaxed);
    }

    // Translation search on the coarse grid, one thread per sampled block (blocks on a
    // `stride` grid), looping over every candidate v; per-threadgroup counters, then one atomic
    // per candidate. A changed block is explained when cur(p) ≈ prev(p − v) (content arrived) or
    // prev(p) ≈ cur(p + v) (content left): both layers of a moving object / scrolled view.
    // out[c] = explained blocks for candidate c; out[candCount] = changed blocks sampled.
    kernel void interp_search_coarse(device const float* cp [[buffer(0)]],
                                     device const float* cc [[buffer(1)]],
                                     device const uchar* ch [[buffer(2)]],
                                     device const int2* cands [[buffer(3)]],
                                     device atomic_uint* out [[buffer(4)]],
                                     constant SearchParams& P [[buffer(5)]],
                                     uint gid [[thread_position_in_grid]],
                                     uint tid [[thread_index_in_threadgroup]],
                                     uint tgs [[threads_per_threadgroup]]) {
        threadgroup atomic_uint local[2048];
        for (uint i = tid; i < P.candCount; i += tgs) atomic_store_explicit(&local[i], 0u, memory_order_relaxed);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        int2 sz = int2(P.size);
        int nx = (sz.x + int(P.stride) - 1) / int(P.stride);
        int x = int(gid % uint(nx)) * int(P.stride), y = int(gid / uint(nx)) * int(P.stride);
        bool active = y < sz.y && ch[y * sz.x + x] != 0;
        if (active) {
            atomic_fetch_add_explicit(&out[P.candCount], 1u, memory_order_relaxed);
            int i = y * sz.x + x;
            float a = cp[i], b = cc[i];
            for (uint c = 0; c < P.candCount; c++) {
                int2 v = cands[c];
                int2 q = int2(x, y) - v, r = int2(x, y) + v;
                bool ok = (q.x >= 0 && q.y >= 0 && q.x < sz.x && q.y < sz.y && abs(b - cp[q.y * sz.x + q.x]) <= P.tol)
                       || (r.x >= 0 && r.y >= 0 && r.x < sz.x && r.y < sz.y && abs(a - cc[r.y * sz.x + r.x]) <= P.tol);
                if (ok) atomic_fetch_add_explicit(&local[c], 1u, memory_order_relaxed);
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint i = tid; i < P.candCount; i += tgs) {
            uint n = atomic_load_explicit(&local[i], memory_order_relaxed);
            if (n) atomic_fetch_add_explicit(&out[i], n, memory_order_relaxed);
        }
    }

    // The same test at full resolution on the frames themselves (per-channel tolerance), for
    // the few candidates (≤ 128) around the coarse winners; one thread per sampled pixel.
    // out[c*3] explained changed px, out[c*3+1] in-mask px with cur(p) ≈ prev(p − v) (a scrolled
    // viewport is ~all), out[c*3+2] Σ over the explained px of the smaller of the two errors
    // (1/16 levels): the ranking (a periodic pattern under a tolerance has aliases that explain
    // as many pixels, but with more error); out[n*3] changed px sampled, out[n*3+1] in-mask px.
    kernel void interp_search_fine(texture2d<float, access::read> prevTex [[texture(0)]],
                                   texture2d<float, access::read> curTex [[texture(1)]],
                                   device const uchar* dirtyMask [[buffer(0)]],
                                   device const int2* cands [[buffer(1)]],
                                   device atomic_uint* out [[buffer(2)]],
                                   constant SearchParams& P [[buffer(3)]],
                                   uint gid [[thread_position_in_grid]],
                                   uint tid [[thread_index_in_threadgroup]],
                                   uint tgs [[threads_per_threadgroup]]) {
        threadgroup atomic_uint local[384];
        for (uint i = tid; i < P.candCount * 3; i += tgs) atomic_store_explicit(&local[i], 0u, memory_order_relaxed);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        int2 fs = int2(prevTex.get_width(), prevTex.get_height());
        int2 sz = int2(P.size), o = int2(P.regionOrigin);
        int nx = (sz.x + int(P.stride) - 1) / int(P.stride);
        int x = int(gid % uint(nx)) * int(P.stride), y = int(gid / uint(nx)) * int(P.stride);
        if (y < sz.y && dirtyMask[y * sz.x + x] != 0) {
            int2 p = o + int2(x, y);
            float3 a = prevTex.read(uint2(p)).rgb, b = curTex.read(uint2(p)).rgb;
            bool same = all(a == b);
            atomic_fetch_add_explicit(&out[P.candCount * 3 + 1], 1u, memory_order_relaxed);
            if (!same) atomic_fetch_add_explicit(&out[P.candCount * 3], 1u, memory_order_relaxed);
            for (uint c = 0; c < P.candCount; c++) {
                int2 v = cands[c];
                int2 q = p - v, r = p + v;
                float e1 = (q.x >= 0 && q.y >= 0 && q.x < fs.x && q.y < fs.y) ? maxDiff(b, prevTex.read(uint2(q)).rgb) : 1.0;
                if (e1 <= P.tol) atomic_fetch_add_explicit(&local[c * 3 + 1], 1u, memory_order_relaxed);
                if (same) continue;
                float e2 = (r.x >= 0 && r.y >= 0 && r.x < fs.x && r.y < fs.y) ? maxDiff(a, curTex.read(uint2(r)).rgb) : 1.0;
                float e = min(e1, e2);
                if (e <= P.tol) {
                    atomic_fetch_add_explicit(&local[c * 3], 1u, memory_order_relaxed);
                    atomic_fetch_add_explicit(&local[c * 3 + 2], uint(e * 255.0 * 16.0 + 0.5), memory_order_relaxed);
                }
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint i = tid; i < P.candCount * 3; i += tgs) {
            uint n = atomic_load_explicit(&local[i], memory_order_relaxed);
            if (n) atomic_fetch_add_explicit(&out[i], n, memory_order_relaxed);
        }
    }

    // In-between frame of a translation v at one phase, from real pixels only (never a blend):
    //  - outside the dirty rects: the real pixel;
    //  - moving content: prev(p − u) and cur(p + v − u) agree -> that pixel (from the nearer frame);
    //  - else unchanged (prev == cur): the real pixel;
    //  - scrolled viewport: content entering / leaving the box comes from the frame that has it;
    //  - else (edges of a moved object): the frame whose pixel is not the moving layer
    //    (background revealed / not yet covered).
    kernel void interp_shift_composite(texture2d<float, access::read> prevTex [[texture(0)]],
                                       texture2d<float, access::read> curTex [[texture(1)]],
                                       texture2d<float, access::write> outTex [[texture(2)]],
                                       constant ShiftParams& P [[buffer(0)]],
                                       device const uchar* dirtyMask [[buffer(1)]],
                                       uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= P.regionSize.x || gid.y >= P.regionSize.y) return;
        int2 p = int2(P.regionOrigin + gid);
        float3 a = prevTex.read(uint2(p)).rgb;
        if (dirtyMask[gid.y * P.regionSize.x + gid.x] == 0) { outTex.write(float4(a, 1.0), uint2(p)); return; }
        float3 b = curTex.read(uint2(p)).rgb;
        int2 fs = P.frameSize;
        int2 ro = int2(P.regionOrigin), re = ro + int2(P.regionSize);
        int2 q1 = p - P.u, q2 = p + P.w;
        bool in1 = q1.x >= 0 && q1.y >= 0 && q1.x < fs.x && q1.y < fs.y;
        bool in2 = q2.x >= 0 && q2.y >= 0 && q2.x < fs.x && q2.y < fs.y;
        float3 m1 = in1 ? prevTex.read(uint2(q1)).rgb : a;
        float3 m2 = in2 ? curTex.read(uint2(q2)).rgb : b;
        float3 o;
        if (in1 && in2 && maxDiff(m1, m2) <= P.tol) {
            o = P.nearCur != 0 ? m2 : m1;
        } else if (all(a == b)) {
            o = a;
        } else {
            bool r1 = all(q1 >= ro) && all(q1 < re), r2 = all(q2 >= ro) && all(q2 < re);
            if (P.viewport != 0 && in2 && r2 && !r1) {
                o = m2;
            } else if (P.viewport != 0 && in1 && r1 && !r2) {
                o = m1;
            } else {
                int2 pf = p + P.v, pb = p - P.v;
                bool aMoving = pf.x >= 0 && pf.y >= 0 && pf.x < fs.x && pf.y < fs.y
                               && maxDiff(a, curTex.read(uint2(pf)).rgb) <= P.tol;
                bool bMoving = pb.x >= 0 && pb.y >= 0 && pb.x < fs.x && pb.y < fs.y
                               && maxDiff(b, prevTex.read(uint2(pb)).rgb) <= P.tol;
                if (aMoving && !bMoving) o = b;
                else if (bMoving && !aMoving) o = a;
                else o = P.nearCur != 0 ? b : a;
            }
        }
        outTex.write(float4(o, 1.0), uint2(p));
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
              let f3 = lib.makeFunction(name: "interp_static_tiles"),
              let f4 = lib.makeFunction(name: "interp_analyze"),
              let f5 = lib.makeFunction(name: "interp_search_coarse"),
              let f6 = lib.makeFunction(name: "interp_search_fine"),
              let f7 = lib.makeFunction(name: "interp_shift_composite") else {
            throw NSError(domain: "naru.interp", code: 1, userInfo: [NSLocalizedDescriptionKey: "kernel missing"])
        }
        toNV12 = try device.makeComputePipelineState(function: f1)
        composite = try device.makeComputePipelineState(function: f2)
        staticTiles = try device.makeComputePipelineState(function: f3)
        analyze = try device.makeComputePipelineState(function: f4)
        searchCoarse = try device.makeComputePipelineState(function: f5)
        searchFine = try device.makeComputePipelineState(function: f6)
        shiftComposite = try device.makeComputePipelineState(function: f7)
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
