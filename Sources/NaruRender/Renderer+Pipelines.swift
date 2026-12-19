// MetalRenderer: shader sources (the pipelines are built in init) (architecture.md §4.2).
import CoreVideo
import Foundation
import Metal
import NaruCore
import QuartzCore

extension MetalRenderer {
    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct NaruVertexOut {
        float4 position [[position]];
        float2 uv;
    };

    // One triangle covering the viewport; the viewport is the aspect-fit rectangle. `src` is
    // the sampled part of the texture (origin, size; normalised): the whole texture, or one
    // monitor's rectangle of the desktop.
    vertex NaruVertexOut naru_vertex(uint vid [[vertex_id]], constant float4 &src [[buffer(0)]]) {
        float2 p = float2(float((vid << 1) & 2), float(vid & 2));
        NaruVertexOut out;
        out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        out.uv = src.xy + float2(p.x, 1.0 - p.y) * src.zw;
        return out;
    }

    // The framebuffer is BGRX: the X byte is undefined, so alpha is forced to 1.
    fragment float4 naru_fragment(NaruVertexOut in [[stage_in]],
                                  texture2d<float> desktop [[texture(0)]],
                                  sampler smp [[sampler(0)]]) {
        return float4(desktop.sample(smp, in.uv).rgb, 1.0);
    }
    """

    /// HDR composite (hdr.md §3.3; the kernel verified in build/hdr-tests/colourtest.m `render`):
    /// per desktop texel the engine's PQ BT.2020 value where its plane is valid and the SDR
    /// framebuffer still holds what the decoder wrote there; anything else (UI, other codecs, a
    /// window over the video) is the SDR pixel re-encoded to PQ with SDR white at 203 nits, so it
    /// looks as in the SDR layer. Filtering is done by hand on composited texels (a sampler cannot
    /// be used: the validity test needs integer texels).
    static let hdrShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct NaruVertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex NaruVertexOut naru_vertex(uint vid [[vertex_id]], constant float4 &src [[buffer(0)]]) {
        float2 p = float2(float((vid << 1) & 2), float(vid & 2));
        NaruVertexOut out;
        out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        out.uv = src.xy + float2(p.x, 1.0 - p.y) * src.zw;
        return out;
    }

    struct NaruHDRParams {
        float sdrWhiteNits;
        uint smooth;
    };

    static inline float naru_pq_oetf(float nits) {
        const float m1 = 0.1593017578125f, m2 = 78.84375f, c1 = 0.8359375f, c2 = 18.8515625f, c3 = 18.6875f;
        const float y = pow(clamp(nits / 10000.0f, 0.0f, 1.0f), m1);
        return pow((c1 + c2 * y) / (1.0f + c3 * y), m2);
    }

    static inline float naru_srgb_dec(float v) { return v <= 0.04045f ? v / 12.92f : pow((v + 0.055f) / 1.055f, 2.4f); }

    static inline float3 naru_composite(texture2d<float, access::read> sdr, texture2d<uint, access::read> hdr,
                                        uint2 p, float white) {
        const float4 s = sdr.read(p);
        if (p.x < hdr.get_width() && p.y < hdr.get_height()) {
            const uint2 h = hdr.read(p).rg;
            const uint bgrx = uint(rint(s.b * 255.0f)) | (uint(rint(s.g * 255.0f)) << 8) | (uint(rint(s.r * 255.0f)) << 16);
            if ((h.x >> 30) == 3u && (h.y & 0xFFFFFFu) == bgrx)
                return float3(float(h.x & 1023u), float((h.x >> 10) & 1023u), float((h.x >> 20) & 1023u)) / 1023.0f;
        }
        const float3 l = float3(naru_srgb_dec(s.r), naru_srgb_dec(s.g), naru_srgb_dec(s.b));
        const float3x3 m709to2020 = float3x3(float3(0.627403896f, 0.069097289f, 0.016391439f),
                                             float3(0.329283038f, 0.919540395f, 0.088013308f),
                                             float3(0.043313066f, 0.011362316f, 0.895595253f));
        const float3 n = (m709to2020 * l) * white;
        return float3(naru_pq_oetf(n.r), naru_pq_oetf(n.g), naru_pq_oetf(n.b));
    }

    fragment float4 naru_fragment_hdr(NaruVertexOut in [[stage_in]],
                                      texture2d<float, access::read> sdr [[texture(0)]],
                                      texture2d<uint, access::read> hdr [[texture(1)]],
                                      constant NaruHDRParams &prm [[buffer(0)]]) {
        const int2 size = int2(sdr.get_width(), sdr.get_height());
        const float2 t = in.uv * float2(size);
        if (prm.smooth == 0u) {
            const uint2 q = uint2(clamp(int2(floor(t)), int2(0), size - 1));
            return float4(naru_composite(sdr, hdr, q, prm.sdrWhiteNits), 1.0f);
        }
        // bilinear on composited texels (in PQ), clamped at the texture edge like the SDR sampler
        const float2 f = t - 0.5f;
        const float2 i0 = floor(f);
        const float2 a = f - i0;
        const int2 p0 = clamp(int2(i0), int2(0), size - 1);
        const int2 p1 = clamp(int2(i0) + 1, int2(0), size - 1);
        const float3 c00 = naru_composite(sdr, hdr, uint2(p0.x, p0.y), prm.sdrWhiteNits);
        const float3 c10 = naru_composite(sdr, hdr, uint2(p1.x, p0.y), prm.sdrWhiteNits);
        const float3 c01 = naru_composite(sdr, hdr, uint2(p0.x, p1.y), prm.sdrWhiteNits);
        const float3 c11 = naru_composite(sdr, hdr, uint2(p1.x, p1.y), prm.sdrWhiteNits);
        return float4(mix(mix(c00, c10, a.x), mix(c01, c11, a.x), a.y), 1.0f);
    }
    """
}
