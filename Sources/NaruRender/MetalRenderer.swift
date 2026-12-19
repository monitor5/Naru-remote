import CoreVideo
import Foundation
import Metal
import NaruCore
import QuartzCore

/// Owns the GPU copy of the remote framebuffer and draws it.
///
/// Threading: `setFramebuffer` / `upload` run on a session's protocol thread, `draw` on
/// the main thread. One mutex guards the frame bookkeeping.
///
/// Frames: the desktop is kept in two IOSurface-backed BGRA pixel buffers (linear memory, read
/// by Metal through a texture on the same IOSurface, no copy). An upload writes the changed
/// rectangles into the buffer that is not on screen (plus whatever changed since that buffer
/// was last current) and then publishes it, so a draw never samples a half-written update and
/// the protocol thread does not wait for the GPU in the normal case. The previous frame stays
/// intact in the other buffer: `frameHistory()` hands out both, with their dirty rectangles and
/// arrival times (for a frame interpolator), and `presentationTextureLocked()` is the one place
/// that decides what a display tick shows.
///
/// Multi-monitor (multimon.md §5/§8): one remote desktop (the bounding box of all remote
/// monitors) shown by several views, each drawing one monitor's rectangle 1:1. A view names its
/// monitor by a key; each desktop carries the key -> framebuffer-rectangle map that belongs to
/// *its* geometry, so a view always samples a desktop with that desktop's rectangles — a new
/// layout becomes visible in every view when (and only when) its desktop is promoted, never as
/// new rectangles on the old texture. A desktop is kept as one texture pair, or — when its
/// bounding box exceeds Metal's 16384-pixel limit or a quarter of it is dead area between
/// monitors — as one texture pair per monitor ("regions").
public final class MetalRenderer: FrameSink, @unchecked Sendable {
    public let device: MTLDevice
    public let stats = FrameStats()
    public let signal = FrameSignal()

    /// Diagnostics (renderer bench, HUD): called on a Metal thread twice per drawn frame: once
    /// with the GPU time of its draw in ms (presentedTime 0), once with its presentation time
    /// (gpuMs 0; presentedTime 0 if it was never shown). Set it before drawing starts.
    public var presentedHandler: (@Sendable (_ presentedTime: CFTimeInterval, _ gpuMs: Double) -> Void)?

    /// Diagnostics (render harness): one call per presented drawable, on a Metal thread.
    public struct PresentTrace: Sendable {
        /// Interpolator sequence of the frame shown (0 without interpolator).
        public var seq: UInt64
        /// nil: a real frame; else the phase of a generated one.
        public var phase: Double?
        /// When the interpolator planned it on glass (0 without interpolator).
        public var planned: CFTimeInterval
        /// The display link's target for the draw.
        public var target: CFTimeInterval
        /// When it actually reached the glass (0: never shown).
        public var presented: CFTimeInterval
        /// Without interpolator: when the frame shown was published by `upload` (else 0; the
        /// interpolator's frames are matched by `seq` through `interpolatorFeedHook`).
        public var arrival: CFTimeInterval = 0
        // Stage timestamps (present-latency.md), all `CACurrentMediaTime()` / mach time:
        /// `draw` was entered (display link tick or arrival-driven draw).
        public var drawStart: CFTimeInterval = 0
        /// The drawable was obtained (`nextDrawable` returned).
        public var gotDrawable: CFTimeInterval = 0
        /// The command buffer was committed.
        public var committed: CFTimeInterval = 0
        /// The command buffer was scheduled on the GPU (0: not observed).
        public var scheduled: CFTimeInterval = 0
        /// GPU start / end of the draw's command buffer (0: not observed yet).
        public var gpuStart: CFTimeInterval = 0
        public var gpuEnd: CFTimeInterval = 0
        /// The display link's `timestamp` (the vsync the tick belongs to; 0 for other draws).
        public var linkTimestamp: CFTimeInterval = 0
        /// This draw was started by a frame arriving, not by the display link.
        public var onArrival = false
        // Upload stages of the frame shown (protocol thread; 0 unless `traceUploadStages`):
        /// `upload()` was entered (the engine's frame callback calls it synchronously).
        public var uploadStart: CFTimeInterval = 0
        /// The locks were held and the back buffer was free (after any in-flight wait): the copy
        /// started. The copy ends at `arrival`.
        public var copyStart: CFTimeInterval = 0
        /// This draw was a late-latch (JIT) timer draw; `jitDue` is when the timer was due.
        public var jit = false
        public var jitDue: CFTimeInterval = 0
    }
    public var presentTrace: (@Sendable (PresentTrace) -> Void)?
    /// Diagnostics (render harness): stamp `PresentTrace.uploadStart` / `copyStart` in `upload`.
    /// Off: no clock reads. Set once before the session starts.
    nonisolated(unsafe) static var traceUploadStages = false
    /// Diagnostics (render harness, main thread): called before commit with the texture a draw
    /// samples, so the harness can encode a readback into `commandBuffer`.
    public var drawSourceHook: ((_ texture: MTLTexture, _ seq: UInt64, _ phase: Double?, _ commandBuffer: MTLCommandBuffer) -> Void)?
    /// Diagnostics (render harness, protocol thread): a real frame was fed to the interpolator
    /// under sequence `seq` (`base` valid for the call only).
    public var interpolatorFeedHook: ((_ seq: UInt64, _ base: UnsafePointer<UInt8>, _ stride: Int, _ width: Int,
                                _ height: Int, _ dirty: [DirtyRect]) -> Void)?

    /// Diagnostics (multi-monitor tests, main thread): called before commit with the drawable's
    /// texture (the view's layer must have `framebufferOnly == false`), so a test can read back
    /// exactly what a view drew.
    public var drawableHook: ((_ drawable: MTLTexture, _ viewID: Int, _ commandBuffer: MTLCommandBuffer) -> Void)?

    /// Main thread: the desktop on screen changed (first content, or a resized / re-laid-out
    /// desktop was promoted). Argument: the monitor keys it maps (empty: one plain desktop).
    public var onDesktopShown: (@MainActor (Set<Int>) -> Void)?

    /// What a display tick did.
    public struct DrawResult {
        public var drew = false
        /// The interpolator has frames due later: keep the display link running.
        public var keepTicking = false
        /// When the command buffer was committed (`CACurrentMediaTime`, 0: nothing drawn).
        public var committed: CFTimeInterval = 0
    }

    /// True while a frame interpolator is attached (main thread: arrival-driven draws must not
    /// bypass its schedule).
    public var interpolationActive: Bool {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        return interpolator != nil
    }

    /// One decoded remote frame as the GPU sees it.
    struct FrameRef {
        let pixelBuffer: CVPixelBuffer
        let texture: MTLTexture
        /// Rectangles that changed relative to the frame before it.
        let dirtyRects: [DirtyRect]
        /// `CACurrentMediaTime()` when the frame was published.
        let arrival: CFTimeInterval
        let sequence: UInt64
    }

    /// Pixel format of the desktop buffers. One place, so an HDR variant can choose another.
    public static let desktopPixelFormat: MTLPixelFormat = .bgra8Unorm
    private static let desktopCVFormat: OSType = kCVPixelFormatType_32BGRA

    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    /// HDR presentation: `.rgb10a2Unorm` drawables of a PQ / BT.2100 layer (hdr.md §3.3).
    private let hdrPipeline: MTLRenderPipelineState
    /// 1×1 zero plane: every texel takes the SDR branch (no plane, or not copied yet).
    private let zeroPlane: MTLTexture
    /// Drawable format of a view presenting HDR (R in the low bits, like the plane's PQ word).
    public static let hdrDrawablePixelFormat: MTLPixelFormat = .rgb10a2Unorm
    /// SDR reference white in the PQ layer: BT.2408 graphics white; the layer's EDR metadata maps
    /// it to EDR 1.0, so SDR content keeps its normal brightness next to HDR video.
    public static let hdrReferenceWhiteNits: Float = 203
    private let nearestSampler: MTLSamplerState
    private let linearSampler: MTLSamplerState
    private let passDescriptor = MTLRenderPassDescriptor()

    private let mutex: UnsafeMutablePointer<pthread_mutex_t>
    private let cond: UnsafeMutablePointer<pthread_cond_t>

    /// One of the two buffers of a region.
    private final class Slot {
        let pixelBuffer: CVPixelBuffer
        let texture: MTLTexture
        let base: UnsafeMutablePointer<UInt8>
        let bytesPerRow: Int
        /// Areas changed since this buffer was last current (to refresh before it is reused),
        /// in the region's own coordinates.
        var stale: [DirtyRect] = []
        var staleAll = false
        var inFlight = 0
        var dirtyRects: [DirtyRect] = []
        var arrival: CFTimeInterval = 0
        /// Diagnostics (`traceUploadStages`): upload entry / copy start of the frame it holds.
        var uploadStart: CFTimeInterval = 0
        var copyStart: CFTimeInterval = 0
        var sequence: UInt64 = 0
        // HDR presentation (hdr.md §3.3): this buffer's copy of the engine's HDR plane
        // (`.rg32Uint`, the region's size), allocated only while some view presents HDR.
        /// Plane areas changed since this buffer's plane copy was last refreshed.
        var hdrStale: [DirtyRect] = []
        var hdrStaleAll = true
        /// The texture holds the current plane (else the draw uses the zero plane: all SDR).
        var hdrValid = false
        var hdrPlane: MTLTexture?
        init(pixelBuffer: CVPixelBuffer, texture: MTLTexture, base: UnsafeMutablePointer<UInt8>, bytesPerRow: Int) {
            self.pixelBuffer = pixelBuffer
            self.texture = texture
            self.base = base
            self.bytesPerRow = bytesPerRow
        }
        deinit { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
    }

    /// A part of the desktop kept in its own pair of buffers: the whole desktop (single window,
    /// and multi-monitor desktops that fit one texture), or one remote monitor.
    private final class Region {
        /// Framebuffer coordinates.
        let rect: PixelRect
        let slots: [Slot]
        init(rect: PixelRect, slots: [Slot]) {
            self.rect = rect
            self.slots = slots
        }
    }

    /// The buffers of one desktop size. With one region this is the plain single-texture
    /// desktop of the single-window path, unchanged.
    private final class Desktop {
        let width: Int
        let height: Int
        /// Primary monitor first when split per monitor.
        let regions: [Region]
        var front = 0
        var hasPrevious = false
        /// The server painted into it at least once. A freshly allocated gdi buffer is undefined
        /// (it was bright before the facade zero-filled it): it is never presented.
        var hasContent = false
        /// Monitor key -> framebuffer rectangle (multi-monitor); empty for a plain desktop.
        var map: [Int: PixelRect]
        /// While pending: pixels painted per area that must be painted before it is shown (the
        /// monitors, or the whole desktop) — dead area between monitors is never painted.
        var paintTargets: [PixelRect]
        /// Painted pixels per paint target: the area of `painted` (`NARU_REGION_V2=0`: summed areas).
        var covered: [Int]
        var painted: [RectSet]
        /// Serialises writers of this desktop's back buffer (one protocol thread in practice;
        /// an old session still closing is turned away by the token before it gets here).
        let writeLock = NSLock()
        /// Rectangles of uploads that were not written because the GPU still held the back
        /// buffer (never write a buffer in flight); the next upload copies them too.
        var deferred: [DirtyRect] = []
        /// The engine HDR plane the slots' plane copies were made from (base address and size;
        /// nil: none). Another plane (freed / reallocated) makes every copy stale.
        var hdrPlaneKey: (base: UnsafeRawPointer, width: UInt32, height: UInt32)?
        init(width: Int, height: Int, regions: [Region], map: [Int: PixelRect]) {
            self.width = width
            self.height = height
            self.regions = regions
            self.map = map
            paintTargets = map.isEmpty ? [PixelRect(x: 0, y: 0, width: width, height: height)]
                                       : Array(Set(map.values)).sorted { ($0.y, $0.x) < ($1.y, $1.x) }
            covered = Array(repeating: 0, count: paintTargets.count)
            painted = Array(repeating: RectSet(), count: paintTargets.count)
        }
        var isPlain: Bool { regions.count == 1 && regions[0].rect == PixelRect(x: 0, y: 0, width: width, height: height) }
        func region(containing r: PixelRect) -> Region? {
            regions.first { $0.rect.x <= r.x && $0.rect.y <= r.y && $0.rect.maxX >= r.maxX && $0.rect.maxY >= r.maxY }
        }
    }

    /// One planned multi-monitor layout: key -> rectangle in remote desktop coordinates
    /// (primary at (0,0)). Matched against the desktop the server allocates.
    private struct Plan: Equatable {
        var rects: [Int: PixelRect]
        var primaryKey: Int?
        var bounds: PixelRect {
            let v = Array(rects.values)
            let x0 = v.map(\.x).min() ?? 0, y0 = v.map(\.y).min() ?? 0
            return PixelRect(x: x0, y: y0, width: (v.map(\.maxX).max() ?? 0) - x0, height: (v.map(\.maxY).max() ?? 0) - y0)
        }
    }

    // --- guarded by `mutex` -----------------------------------------------------------
    /// What is drawn.
    private var desktop: Desktop?
    /// A freshly (re)sized desktop that is still being filled. Promoted to `desktop`
    /// once it has content, so a resize never flashes an empty frame.
    private var pending: Desktop?
    private var pendingSince: CFTimeInterval = 0
    /// Planned multi-monitor layouts, newest last (a few kept: the server answers a layout
    /// after the next one may already have been planned).
    private var plans: [Plan] = []
    /// Interpolation is off while the session shows several monitors (see `setMultiMonitor`).
    private var multiMonitor = false
    private var generation: UInt64 = 0
    /// Which `RDPSession` may feed the renderer (a reconnect creates a new one; frames from
    /// the old one that is still shutting down are dropped).
    private var owner: UInt64 = 0
    private var sequence: UInt64 = 0
    private var smoothScaling = true
    /// Frame interpolation (nil while off, unavailable or bypassed: the off path costs nothing).
    private var interpolator: FrameInterpolator?
    private var interpMode: InterpolationMode = .off
    /// Views showing this desktop and their display refresh rates (re-registered when the
    /// interpolator is created later).
    private var interpViews: [Int: Double] = [:]
    /// The stream is 10-bit / HDR: VT interpolation takes 8-bit 4:2:0 only, so it stays off.
    private var highBitDepthStream = false
    /// Views presenting HDR (hdr.md §3.3). Non-empty: uploads copy the engine's HDR plane next
    /// to the BGRA frame, and interpolation is off. Empty: no plane textures exist (zero cost).
    private var hdrViews = Set<Int>()
    // ------------------------------------------------------------------------------------

    /// Longest an upload waits for the GPU to release the buffer it is about to write.
    private static let inFlightWaitNanos: Int = 3_000_000
    // Diagnostics (present-latency.md, mutex): uploads that had to wait for the GPU, total wait,
    // and uploads that went on writing a buffer the GPU had still not released.
    private var uploadWaits: UInt64 = 0
    private var uploadWaitNanos: UInt64 = 0
    /// Uploads that found the back buffer still held by the GPU after the wait and were
    /// deferred (never written while in flight).
    private var uploadDeferred: UInt64 = 0
    /// Tests: count of buffer writes that happened while the GPU held the buffer (must be 0).
    private var uploadInFlightWrites: UInt64 = 0
    public func uploadWaitStats() -> (waits: UInt64, waitMs: Double, deferred: UInt64, inFlightWrites: UInt64) {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        return (uploadWaits, Double(uploadWaitNanos) / 1e6, uploadDeferred, uploadInFlightWrites)
    }
    /// Beyond this many pending stale rectangles a buffer is refreshed as a whole.
    private static let maxStaleRects = 64

    private static let shaderSource = """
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
    private static let hdrShaderSource = """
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

    public init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        queue.label = "naru.render"

        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.label = "naru.desktop"
            desc.vertexFunction = library.makeFunction(name: "naru_vertex")
            desc.fragmentFunction = library.makeFunction(name: "naru_fragment")
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try device.makeRenderPipelineState(descriptor: desc)

            // HDR: its own library, without fast math (transfer functions checked against float64)
            let options = MTLCompileOptions()
            if #available(macOS 15.0, *) { options.mathMode = .safe } else { options.fastMathEnabled = false }
            let hdrLibrary = try device.makeLibrary(source: Self.hdrShaderSource, options: options)
            let hdrDesc = MTLRenderPipelineDescriptor()
            hdrDesc.label = "naru.desktop.hdr"
            hdrDesc.vertexFunction = hdrLibrary.makeFunction(name: "naru_vertex")
            hdrDesc.fragmentFunction = hdrLibrary.makeFunction(name: "naru_fragment_hdr")
            hdrDesc.colorAttachments[0].pixelFormat = Self.hdrDrawablePixelFormat
            hdrPipeline = try device.makeRenderPipelineState(descriptor: hdrDesc)
        } catch {
            NSLog("Naru: Metal pipeline creation failed: %@", String(describing: error))
            return nil
        }

        let sampler = MTLSamplerDescriptor()
        sampler.sAddressMode = .clampToEdge
        sampler.tAddressMode = .clampToEdge
        sampler.minFilter = .nearest
        sampler.magFilter = .nearest
        guard let nearest = device.makeSamplerState(descriptor: sampler) else { return nil }
        sampler.minFilter = .linear
        sampler.magFilter = .linear
        guard let linear = device.makeSamplerState(descriptor: sampler) else { return nil }
        nearestSampler = nearest
        linearSampler = linear
        let zd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg32Uint, width: 1, height: 1, mipmapped: false)
        zd.usage = .shaderRead
        zd.storageMode = .shared
        guard let zero = device.makeTexture(descriptor: zd) else { return nil }
        var zeros: [UInt32] = [0, 0]
        zero.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zeros, bytesPerRow: 8)
        zeroPlane = zero

        mutex = .allocate(capacity: 1)
        mutex.initialize(to: pthread_mutex_t())
        pthread_mutex_init(mutex, nil)
        cond = .allocate(capacity: 1)
        cond.initialize(to: pthread_cond_t())
        pthread_cond_init(cond, nil)

        passDescriptor.colorAttachments[0].loadAction = .clear
        passDescriptor.colorAttachments[0].storeAction = .store
        passDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
    }

    deinit {
        interpolator?.shutdown()
        pthread_cond_destroy(cond)
        pthread_mutex_destroy(mutex)
        cond.deinitialize(count: 1)
        cond.deallocate()
        mutex.deinitialize(count: 1)
        mutex.deallocate()
    }

    // MARK: - settings (main thread)

    public func setSmoothScaling(_ on: Bool) {
        pthread_mutex_lock(mutex)
        smoothScaling = on
        pthread_mutex_unlock(mutex)
        signal.forceRedrawAll()
    }

    // MARK: - frame interpolation (main thread unless noted)

    /// Turns client-side frame interpolation on / off / to another amount; takes effect at once,
    /// without reconnecting. Off (or unavailable, or a 10-bit stream) drops the interpolator,
    /// so the off path does no interpolation work at all.
    public func setFrameInterpolation(_ mode: InterpolationMode) {
        pthread_mutex_lock(mutex)
        interpMode = mode
        pthread_mutex_unlock(mutex)
        updateInterpolator()
    }

    /// The decoded stream is 10-bit / HDR (VT low-latency interpolation takes 8-bit 4:2:0 only):
    /// interpolation is bypassed while set.
    public func setHighBitDepthStream(_ on: Bool) {
        pthread_mutex_lock(mutex)
        highBitDepthStream = on
        pthread_mutex_unlock(mutex)
        updateInterpolator()
    }

    /// A view shows this desktop on a display with `refreshRate` Hz (phases are planned for the
    /// fastest view); call again when the view moves to another display.
    public func setInterpolationView(_ id: Int, refreshRate: Double) {
        pthread_mutex_lock(mutex)
        interpViews[id] = refreshRate
        let interp = interpolator
        pthread_mutex_unlock(mutex)
        interp?.setView(id, refreshRate: refreshRate)
    }

    public func removeInterpolationView(_ id: Int) {
        pthread_mutex_lock(mutex)
        interpViews.removeValue(forKey: id)
        let interp = interpolator
        pthread_mutex_unlock(mutex)
        interp?.removeView(id)
    }

    /// HUD / diagnostics: nil while interpolation is off or unavailable.
    func interpolationStats() -> InterpolationStats? {
        pthread_mutex_lock(mutex)
        let interp = interpolator
        pthread_mutex_unlock(mutex)
        return interp?.snapshot()
    }

    private var hudLastInterp: (time: CFTimeInterval, stats: InterpolationStats, presented: UInt64)?

    /// HUD rows (main thread, called twice a second): interpolation state, source / output fps,
    /// generated / dropped, processing time and size. Rates are over the time since the last call.
    public func interpolationHUDRows(now: CFTimeInterval) -> [(String, String)] {
        pthread_mutex_lock(mutex)
        let mode = interpMode
        pthread_mutex_unlock(mutex)
        if mode.isOff { hudLastInterp = nil; return InterpolationHUD.inactiveRows(unavailableReason: nil) }
        guard let s = interpolationStats() else {
            hudLastInterp = nil
            return InterpolationHUD.inactiveRows(unavailableReason: interpolationUnavailableReason() ?? "unavailable")
        }
        let presented = stats.snapshot().presentedFrames
        var outFPS = 0.0, genPerS = 0.0, dropPerS = 0.0
        if let last = hudLastInterp, now > last.time {
            let dt = now - last.time
            outFPS = Double(presented &- last.presented) / dt
            genPerS = Double(s.generatedShown &- last.stats.generatedShown) / dt
            dropPerS = Double(s.generatedDropped &- last.stats.generatedDropped) / dt
        }
        hudLastInterp = (now, s, presented)
        return InterpolationHUD.rows(stats: s, mode: mode, outFPS: outFPS, generatedPerS: genPerS, droppedPerS: dropPerS)
    }

    /// Why interpolation is not running although asked for (HUD); nil when running or off.
    public func interpolationUnavailableReason() -> String? {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        guard !interpMode.isOff, interpolator == nil else { return nil }
        if !FrameInterpolator.isAvailable { return "unavailable (needs macOS 26)" }
        if multiMonitor { return "off (several monitors)" }
        if highBitDepthStream || !hdrViews.isEmpty || !FrameInterpolator.supports(pixelFormat: Self.desktopPixelFormat) {
            return "off (10-bit / HDR stream)"
        }
        return "unavailable"
    }

    private func updateInterpolator() {
        pthread_mutex_lock(mutex)
        // HDR presentation: generated frames would exist for the SDR framebuffer only
        let want = !interpMode.isOff && !highBitDepthStream && hdrViews.isEmpty && !multiMonitor
            && FrameInterpolator.supports(pixelFormat: Self.desktopPixelFormat) && FrameInterpolator.isAvailable
        let mode = interpMode
        var old: FrameInterpolator?
        var fresh: FrameInterpolator?
        if !want {
            old = interpolator
            interpolator = nil
        } else if interpolator == nil {
            let interp = FrameInterpolator(device: device)
            interp.setMode(mode)
            for (id, rate) in interpViews { interp.setView(id, refreshRate: rate) }
            interp.onNewContent = { [weak signal] in signal?.contentChanged() }
            if let d = desktop, d.isPlain {
                interp.configure(width: d.width, height: d.height, pixelFormat: Self.desktopPixelFormat)
            }
            interpolator = interp
            fresh = interp
        }
        let current = interpolator
        pthread_mutex_unlock(mutex)
        if fresh == nil { current?.setMode(mode) }
        old?.shutdown()      // non-blocking; an in-flight pair is discarded
        signal.forceRedrawAll()
    }

    // MARK: - HDR presentation (main thread; hdr.md §3.3)

    /// View `id` presents HDR (its layer is `.rgb10a2Unorm` + PQ) or not. Returns whether any
    /// view of this renderer does (the session then asks the engine for the HDR plane). The first
    /// HDR view turns interpolation off and makes uploads copy the plane; the last one leaving
    /// frees the plane textures.
    @discardableResult
    public func setHDRView(_ id: Int, _ on: Bool) -> Bool {
        pthread_mutex_lock(mutex)
        let before = !hdrViews.isEmpty
        if on { hdrViews.insert(id) } else { hdrViews.remove(id) }
        let after = !hdrViews.isEmpty
        let desktops = [desktop, pending].compactMap { $0 }
        pthread_mutex_unlock(mutex)
        guard before != after else { return after }
        if !after {
            // zero cost again: drop every plane copy (a writer holds `writeLock` while it copies)
            for d in desktops {
                d.writeLock.lock()
                pthread_mutex_lock(mutex)
                Self.dropPlanesLocked(d)
                pthread_mutex_unlock(mutex)
                d.writeLock.unlock()
            }
        }
        updateInterpolator()
        signal.forceRedrawAll()
        return after
    }

    public var hdrPresentationActive: Bool {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        return !hdrViews.isEmpty
    }

    private static func dropPlanesLocked(_ d: Desktop) {
        d.hdrPlaneKey = nil
        for r in d.regions {
            for s in r.slots {
                s.hdrPlane = nil
                s.hdrValid = false
                s.hdrStaleAll = true
                s.hdrStale.removeAll()
            }
        }
    }

    /// Tests: plane textures alive (0 whenever no view presents HDR).
    func hdrPlaneTextureCountForTest() -> Int {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        return [desktop, pending].compactMap { $0 }.reduce(0) { n, d in
            n + d.regions.reduce(0) { $0 + $1.slots.filter { $0.hdrPlane != nil }.count }
        }
    }

    /// Tests / HUD: whether the frame on screen has a valid plane copy (HDR texels can show).
    func hdrPlaneShownForTest() -> Bool {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        guard let d = desktop else { return false }
        return d.regions.allSatisfy { $0.slots[d.front].hdrValid && $0.slots[d.front].hdrPlane != nil }
    }

    /// Tests: the published buffer of every region of the shown desktop with its framebuffer
    /// rectangle (per-monitor desktops included; `frameHistory` covers plain desktops only).
    func publishedRegionsForTest() -> [(rect: PixelRect, pixelBuffer: CVPixelBuffer)] {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        guard let d = desktop else { return [] }
        return d.regions.map { ($0.rect, $0.slots[d.front].pixelBuffer) }
    }

    // MARK: - multi-monitor (main thread)

    /// The session shows several remote monitors (one view each). Frame interpolation is off
    /// meanwhile: the interpolator takes one frame stream of the desktop's size, and a desktop
    /// of several monitors (up to 7680×4742 here) is far beyond what it can process per frame;
    /// per-monitor interpolators are future work (multimon.md §5).
    public func setMultiMonitor(_ on: Bool) {
        pthread_mutex_lock(mutex)
        let changed = multiMonitor != on
        multiMonitor = on
        if !on { plans.removeAll() }
        pthread_mutex_unlock(mutex)
        if changed { updateInterpolator() }
    }

    /// A multi-monitor layout is about to be requested: `rects` are the monitors by view key in
    /// remote desktop coordinates (primary at (0,0)). A desktop of this layout's bounding-box
    /// size that arrives later gets these monitor rectangles (and regions).
    public func planMonitors(_ rects: [Int: PixelRect], primaryKey: Int?) {
        let plan = Plan(rects: rects, primaryKey: primaryKey)
        pthread_mutex_lock(mutex)
        plans.removeAll { $0 == plan }
        plans.append(plan)
        if plans.count > 6 { plans.removeFirst(plans.count - 6) }
        pthread_mutex_unlock(mutex)
    }

    /// The server's monitor list for its current desktop (remote coordinates; framebuffer pixel
    /// (0,0) is remote (originX, originY)). Corrects the monitor map of the matching desktop
    /// when the server re-arranged monitors without changing the desktop size (e.g. a primary
    /// swap with the same bounding box). Returns false if it could not be applied.
    @discardableResult
    public func applyServerMonitors(width: Int, height: Int, originX: Int, originY: Int, monitors: [PixelRect]) -> Bool {
        pthread_mutex_lock(mutex)
        var changed = false
        var ok = true
        let map = mapLocked(for: monitors, originX: originX, originY: originY)
        for d in [pending, desktop].compactMap({ $0 }) where d.width == width && d.height == height {
            guard !map.isEmpty, map != d.map else { continue }
            if map.values.allSatisfy({ d.region(containing: $0) != nil }) {
                d.map = map
                changed = true
            } else {
                ok = false
                NSLog("Naru: monitor map %@ does not fit the desktop's regions; kept the planned one", String(describing: map))
            }
        }
        let shownKeys = desktop.map { Set($0.map.keys) } ?? []
        pthread_mutex_unlock(mutex)
        if changed {
            signal.forceRedrawAll()
            notifyShown(shownKeys)
        }
        return ok
    }

    /// key -> framebuffer rectangle for monitors in remote coordinates (newest plan first).
    private func mapLocked(for monitors: [PixelRect], originX: Int, originY: Int) -> [Int: PixelRect] {
        var map: [Int: PixelRect] = [:]
        for r in monitors {
            for plan in plans.reversed() {
                if let key = plan.rects.first(where: { $0.value == r })?.key, map[key] == nil {
                    map[key] = PixelRect(x: r.x - originX, y: r.y - originY, width: r.width, height: r.height)
                    break
                }
            }
        }
        return map
    }

    /// Framebuffer rectangle a view with `monitorKey` samples on the desktop now on screen
    /// (input mapping). nil key, or a key the desktop does not map with `wholeIfMissing`: the
    /// whole desktop (or, split per monitor, the primary's region). nil: nothing to show.
    public func sourceRect(monitorKey: Int?, wholeIfMissing: Bool) -> PixelRect? {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        guard let d = desktop else { return nil }
        return Self.resolve(d, key: monitorKey, wholeIfMissing: wholeIfMissing)?.rect
    }

    /// Monitor keys of the desktop on screen (empty: a plain desktop / nothing yet).
    public func shownMonitorKeys() -> Set<Int> {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        guard let d = desktop, d.hasContent else { return [] }
        return Set(d.map.keys)
    }

    /// Diagnostics (HUD / tests): how the desktop on screen is stored.
    public func desktopLayoutDescription() -> String {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        guard let d = desktop else { return "—" }
        let kind = d.isPlain ? "1 texture" : "\(d.regions.count) textures"
        return "\(d.width)×\(d.height), \(kind)"
    }

    /// What a view samples: the region (texture pair) and the rectangle inside the desktop.
    private static func resolve(_ d: Desktop, key: Int?, wholeIfMissing: Bool) -> (region: Region, rect: PixelRect)? {
        if let key, let r = d.map[key], let region = d.region(containing: r) { return (region, r) }
        if key != nil, !wholeIfMissing { return nil }
        if d.isPlain { return (d.regions[0], d.regions[0].rect) }
        // split per monitor: no single texture holds the whole desktop; show the primary
        return d.regions.first.map { ($0, $0.rect) }
    }

    private func notifyShown(_ keys: Set<Int>) {
        guard let handler = onDesktopShown else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { handler(keys) } }
    }

    /// Size of the desktop currently on screen (may trail the remote size for a few
    /// frames after a resize).
    public func displayedSize() -> (width: Int, height: Int) {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        return (desktop?.width ?? 0, desktop?.height ?? 0)
    }

    /// Main thread: a new session is about to feed the renderer. The current picture stays
    /// on screen until the new session delivers its desktop.
    public func beginOwner() -> UInt64 {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        owner &+= 1
        generation &+= 1
        return owner
    }

    // MARK: - protocol thread

    private func makeSlot(width: Int, height: Int) -> Slot? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var pb: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, Self.desktopCVFormat,
                                  attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let pixelBuffer = pb,
              let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Self.desktopPixelFormat, width: width, height: height, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc, iosurface: surface, plane: 0) else { return nil }
        texture.label = "naru.desktop \(width)x\(height)"
        // Locked for CPU access for the slot's whole life (unlocked in deinit): the protocol
        // thread writes it, Metal reads it through the IOSurface.
        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess,
              let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        return Slot(pixelBuffer: pixelBuffer, texture: texture,
                    base: base.assumingMemoryBound(to: UInt8.self),
                    bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer))
    }

    /// Copies `rects` (already clipped to the slot) from the session framebuffer. Large
    /// rectangles are copied by several threads (one core moves ~16 GB/s: a 4K frame would take
    /// ~2 ms on the protocol thread).
    private static func copy(_ rects: [DirtyRect], from base: UnsafePointer<UInt8>, stride: Int,
                             into slot: Slot) {
        let dstBase = slot.base, dstStride = slot.bytesPerRow
        for r in rects {
            let x = Int(r.x), y = Int(r.y), w = Int(r.w), h = Int(r.h)
            let bytes = w * 4
            let rows = { (from: Int, to: Int) in
                var src = base + (y + from) * stride + x * 4
                var dst = dstBase + (y + from) * dstStride + x * 4
                for _ in from..<to {
                    memcpy(dst, src, bytes)
                    src += stride
                    dst += dstStride
                }
            }
            let parts = min(8, max(1, bytes * h / (1 << 20)))
            if parts == 1 {
                rows(0, h)
            } else {
                DispatchQueue.concurrentPerform(iterations: parts) { i in
                    rows(h * i / parts, h * (i + 1) / parts)
                }
            }
        }
    }

    /// The back buffer's catch-up rectangles that this frame's own rectangles do not already
    /// cover: a stale rectangle inside one of `mine` is copied from the framebuffer anyway (it is
    /// current there), so copying it twice is waste. Full-screen motion repaints the same area
    /// every frame, so without this every changed pixel was copied into both buffers. Exact: only
    /// rectangles wholly covered by `mine` are dropped: inside one rectangle of `mine`, or — when
    /// the rectangles of `mine` do not overlap each other (GFX updates come from a normalised
    /// region, so they don't) — covered by their union.
    ///
    /// `NARU_REGION_V2=0` selects `catchUpReference` (the original O(n·m + m²) scan) at runtime;
    /// the default `catchUpRegion` gives exactly the same result (RegionTests' differential test).
    static func catchUp(_ stale: [DirtyRect], coveredBy mine: [DirtyRect]) -> [DirtyRect] {
        if RegionDebug.active { return RegionDebug.catchUp(stale, coveredBy: mine) }
        return regionV2 ? catchUpRegion(stale, coveredBy: mine) : catchUpReference(stale, coveredBy: mine)
    }

    /// Runtime switch between `catchUpRegion` (default) and `catchUpReference` (`NARU_REGION_V2=0`);
    /// also selects union-area (default) or summed-area painted coverage of a pending desktop.
    nonisolated(unsafe) static var regionV2 = ProcessInfo.processInfo.environment["NARU_REGION_V2"] != "0"

    /// `catchUp` without the reference's quadratic parts; the same decision: a stale rectangle is
    /// dropped iff one rectangle of `mine` contains it, or `mine` is pairwise disjoint (and at most
    /// 1024 rectangles, the reference's cap) and their union covers it.
    ///   - small inputs (≤ 4 stale rectangles — a bounding box, a whole-buffer refresh — or
    ///     n·m ≤ 12 288): the reference's linear scans, with its O(m²) disjointness check replaced
    ///     by RectSet's exact Σ areas == union area (O(m log m)) above 64 rectangles;
    ///   - otherwise a banded region of `mine` (RectSet: O(m) for (y, x)-ordered GFX tiles,
    ///     O(m log m) else) answers "covered by the union" in O(log) per stale rectangle, and a
    ///     64-px grid index (RectIndex, built only when `mine` overlaps itself) answers "inside one".
    /// Measured: Tools/harness/regionbench. Proven equal: RegionTests (differential).
    static func catchUpRegion(_ stale: [DirtyRect], coveredBy mine: [DirtyRect]) -> [DirtyRect] {
        guard !stale.isEmpty, !mine.isEmpty else { return stale }
        @inline(__always) func inside(_ s: DirtyRect, _ m: DirtyRect) -> Bool {
            Int(m.x) <= Int(s.x) && Int(m.y) <= Int(s.y)
                && Int(m.x) + Int(m.w) >= Int(s.x) + Int(s.w) && Int(m.y) + Int(m.h) >= Int(s.y) + Int(s.h)
        }
        // Over 1024 rectangles the reference never trusts the union: single containers only.
        if stale.count <= 4 || stale.count * mine.count <= 12_288 {
            @inline(__always) func overlap(_ a: DirtyRect, _ b: DirtyRect) -> Int {
                let w = min(Int(a.x) + Int(a.w), Int(b.x) + Int(b.w)) - max(Int(a.x), Int(b.x))
                let h = min(Int(a.y) + Int(a.h), Int(b.y) + Int(b.h)) - max(Int(a.y), Int(b.y))
                return w > 0 && h > 0 ? w * h : 0
            }
            var disjoint: Bool?
            func isDisjoint() -> Bool {
                if let d = disjoint { return d }
                var d = mine.count <= 1024
                if d, mine.count <= 64 {
                    outer: for i in 0..<mine.count {
                        for j in (i + 1)..<mine.count where overlap(mine[i], mine[j]) > 0 { d = false; break outer }
                    }
                } else if d {
                    d = RectSet(dirty: mine).inputWasDisjoint
                }
                disjoint = d
                return d
            }
            return stale.filter { s in
                if mine.contains(where: { m in
                    m.x <= s.x && m.y <= s.y && m.x + m.w >= s.x + s.w && m.y + m.h >= s.y + s.h
                }) { return false }
                let area = Int(s.w) * Int(s.h)
                var sum = 0
                for m in mine { sum += overlap(s, m) }
                return !(sum == area && isDisjoint())
            }
        }
        let set = mine.count <= 1024 ? RectSet(dirty: mine) : nil
        let unionTrusted = set?.inputWasDisjoint ?? false
        var index: RectIndex?          // single containers, built on first need
        var out: [DirtyRect] = []
        out.reserveCapacity(stale.count)
        for s in stale {
            if s.w <= 0 || s.h <= 0 {
                // Degenerate (never produced by the renderer): the reference's rule verbatim —
                // its overlap sum is 0, so it is dropped iff contained, or area 0 and trusted.
                let gone = mine.contains { inside(s, $0) } || (Int(s.w) * Int(s.h) == 0 && unionTrusted)
                if !gone { out.append(s) }
                continue
            }
            if let set {
                guard set.covers(s) else { out.append(s); continue }       // no container either
                if unionTrusted { continue }
            }
            if index == nil { index = RectIndex(mine.map(IntRect.init)) }
            if !index!.containedInOne(IntRect(s)) { out.append(s) }
        }
        return out
    }

    /// The original `catchUp` (kept for `NARU_REGION_V2=0` and as the tests' reference):
    /// O(n·m) containment and overlap scans plus a lazy O(m²) disjointness check (m ≤ 1024).
    static func catchUpReference(_ stale: [DirtyRect], coveredBy mine: [DirtyRect]) -> [DirtyRect] {
        guard !stale.isEmpty, !mine.isEmpty else { return stale }
        @inline(__always) func overlap(_ a: DirtyRect, _ b: DirtyRect) -> Int {
            let w = min(Int(a.x) + Int(a.w), Int(b.x) + Int(b.w)) - max(Int(a.x), Int(b.x))
            let h = min(Int(a.y) + Int(a.h), Int(b.y) + Int(b.h)) - max(Int(a.y), Int(b.y))
            return w > 0 && h > 0 ? w * h : 0
        }
        var disjoint: Bool?          // computed on first need (O(n²), n ≤ a few hundred)
        func isDisjoint() -> Bool {
            if let d = disjoint { return d }
            var d = mine.count <= 1024
            outer: for i in 0..<mine.count where d {
                for j in (i + 1)..<mine.count where overlap(mine[i], mine[j]) > 0 { d = false; break outer }
            }
            disjoint = d
            return d
        }
        return stale.filter { s in
            if mine.contains(where: { m in
                m.x <= s.x && m.y <= s.y && m.x + m.w >= s.x + s.w && m.y + m.h >= s.y + s.h
            }) { return false }
            let area = Int(s.w) * Int(s.h)
            var sum = 0
            for m in mine { sum += overlap(s, m) }
            return !(sum == area && isDisjoint())
        }
    }

    /// The bounding box of `rects` (non-empty).
    static func boundingBox(_ rects: [DirtyRect]) -> DirtyRect {
        var x0 = Int.max, y0 = Int.max, x1 = Int.min, y1 = Int.min
        for r in rects {
            x0 = min(x0, Int(r.x)); y0 = min(y0, Int(r.y))
            x1 = max(x1, Int(r.x) + Int(r.w)); y1 = max(y1, Int(r.y) + Int(r.h))
        }
        return DirtyRect(x: Int32(x0), y: Int32(y0), w: Int32(x1 - x0), h: Int32(y1 - y0))
    }

    private static func fullRect(_ r: Region) -> DirtyRect {
        DirtyRect(x: 0, y: 0, w: Int32(r.rect.width), h: Int32(r.rect.height))
    }

    /// Largest texture side on Apple GPUs.
    static let maxTextureSide = 16384
    /// Tests: always split a multi-monitor desktop per monitor.
    nonisolated(unsafe) static var forcePerMonitorTextures = ProcessInfo.processInfo.environment["NARU_PER_MONITOR_TEXTURES"] == "1"

    /// The monitors of a planned layout whose bounding box is `width`×`height` (framebuffer
    /// coordinates), and whether to keep them as separate textures.
    private func plannedMapLocked(width: Int, height: Int) -> (map: [Int: PixelRect], primary: Int?)? {
        for plan in plans.reversed() {
            let b = plan.bounds
            guard b.width == width, b.height == height else { continue }
            var map: [Int: PixelRect] = [:]
            for (k, r) in plan.rects { map[k] = PixelRect(x: r.x - b.x, y: r.y - b.y, width: r.width, height: r.height) }
            return (map, plan.primaryKey)
        }
        return nil
    }

    private func makeDesktop(width: Int, height: Int, map: [Int: PixelRect], primary: Int?) -> Desktop? {
        var rects = [PixelRect(x: 0, y: 0, width: width, height: height)]
        if map.count > 1 {
            let monitors = Array(Set(map.values))
            let area = monitors.reduce(0) { $0 + $1.width * $1.height }
            let tooBig = width > Self.maxTextureSide || height > Self.maxTextureSide
            let deadArea = (width * height - area) * 4 > width * height
            if tooBig || deadArea || Self.forcePerMonitorTextures {
                let p = primary.flatMap { map[$0] }
                rects = monitors.sorted { a, b in
                    if a == p { return true }
                    if b == p { return false }
                    return (a.y, a.x) < (b.y, b.x)
                }
            }
        }
        var regions: [Region] = []
        for r in rects {
            guard let a = makeSlot(width: r.width, height: r.height),
                  let b = makeSlot(width: r.width, height: r.height) else { return nil }
            regions.append(Region(rect: r, slots: [a, b]))
        }
        return Desktop(width: width, height: height, regions: regions, map: map)
    }

    /// The remote desktop was (re)allocated. Returns a token that later `upload` calls
    /// must present; uploads from an older framebuffer (or an older session) are ignored.
    /// Returns 0 (never a valid token) when `owner` is no longer the current one.
    public func setFramebuffer(owner: UInt64, pixels: UnsafePointer<UInt8>, width: Int, height: Int,
                        stride: Int) -> UInt64 {
        pthread_mutex_lock(mutex)
        let current = owner == self.owner
        let planned = plannedMapLocked(width: width, height: height)
        pthread_mutex_unlock(mutex)
        guard current else { return 0 }

        var fresh: Desktop?
        if width > 0, height > 0, stride >= width * 4,
           let d = makeDesktop(width: width, height: height, map: planned?.map ?? [:], primary: planned?.primary) {
            // Defined content everywhere, even where the server never paints.
            for r in d.regions {
                Self.copy([Self.fullRect(r)], from: pixels + r.rect.y * stride + r.rect.x * 4, stride: stride,
                          into: r.slots[0])
                r.slots[1].staleAll = true
            }
            fresh = d
        }

        pthread_mutex_lock(mutex)
        guard owner == self.owner else {
            pthread_mutex_unlock(mutex)
            return 0
        }
        generation &+= 1
        let token = generation
        if desktop == nil {
            desktop = fresh
            pending = nil
            if let d = fresh, d.isPlain {
                interpolator?.configure(width: d.width, height: d.height, pixelFormat: Self.desktopPixelFormat)
            }
        } else {
            // Keep showing the previous frame (scaled) until the new desktop has content.
            pending = fresh
            pendingSince = CACurrentMediaTime()
        }
        pthread_mutex_unlock(mutex)

        stats.setRemoteSize(width: width, height: height)
        signal.forceRedrawAll()
        return token
    }

    /// What `copyHDRPlane` did (applied to the slots under the mutex).
    private struct PlaneCopy {
        /// The engine plane copied from (nil: there is none).
        var key: (base: UnsafeRawPointer, width: UInt32, height: UInt32)?
        var sizeMismatch = false
        /// Per region: the plane's dirty rectangle in region coordinates (for the other buffer).
        var dirtyLocal: [[DirtyRect]] = []
        /// Plane textures allocated for the back buffers (region index -> texture).
        var newTextures: [Int: MTLTexture] = [:]
    }

    private func makePlaneTexture(width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg32Uint, width: width, height: height,
                                                            mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        let t = device.makeTexture(descriptor: desc)
        t?.label = "naru.hdrplane \(width)x\(height)"
        return t
    }

    private static func sameKey(_ a: (base: UnsafeRawPointer, width: UInt32, height: UInt32)?,
                                _ b: (base: UnsafeRawPointer, width: UInt32, height: UInt32)?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.base == b.base && a.width == b.width && a.height == b.height
    }

    /// Protocol thread, `d.writeLock` held, renderer mutex not held: copies what changed in the
    /// engine's HDR plane (hdr.md §3.2) into the back buffers' plane textures — the plane's dirty
    /// rectangle plus what the back buffer missed since it was last current, or all of it after a
    /// new plane / a new texture. The plane is locked for the copies only.
    private func copyHDRPlane(_ d: Desktop, backIndex: Int, source: HDRPlaneSource) -> PlaneCopy {
        var out = PlaneCopy()
        guard let p = source.lockPlane() else { return out }
        defer { source.unlockPlane() }
        guard let texels = p.texels else { return out }
        let key = (base: UnsafeRawPointer(texels), width: p.width, height: p.height)
        out.key = key
        guard Int(p.width) == d.width, Int(p.height) == d.height else {
            out.sizeMismatch = true      // a resize racing the plane: copy again once they agree
            return out
        }
        let same = Self.sameKey(d.hdrPlaneKey, key)
        let stride = Int(p.stride)
        for (k, region) in d.regions.enumerated() {
            let rr = region.rect
            var local: [DirtyRect] = []
            if p.dirty.w > 0, p.dirty.h > 0 {
                let x0 = max(Int(p.dirty.x), rr.x), y0 = max(Int(p.dirty.y), rr.y)
                let x1 = min(Int(p.dirty.x) + Int(p.dirty.w), rr.maxX), y1 = min(Int(p.dirty.y) + Int(p.dirty.h), rr.maxY)
                if x1 > x0, y1 > y0 {
                    local.append(DirtyRect(x: Int32(x0 - rr.x), y: Int32(y0 - rr.y), w: Int32(x1 - x0), h: Int32(y1 - y0)))
                }
            }
            out.dirtyLocal.append(local)
            let back = region.slots[backIndex]
            var texture = back.hdrPlane
            if texture == nil {
                texture = makePlaneTexture(width: rr.width, height: rr.height)
                if let t = texture { out.newTextures[k] = t }
            }
            guard let tex = texture else { continue }
            let full = !same || back.hdrStaleAll || back.hdrPlane == nil
            for r in full ? [Self.fullRect(region)] : back.hdrStale + local {
                tex.replace(region: MTLRegionMake2D(Int(r.x), Int(r.y), Int(r.w), Int(r.h)), mipmapLevel: 0,
                            withBytes: texels + ((rr.y + Int(r.y)) * stride + 2 * (rr.x + Int(r.x))),
                            bytesPerRow: stride * 4)
            }
        }
        return out
    }

    /// Mutex held: the bookkeeping of a plane copy (after the back buffer was written).
    private func applyPlaneCopyLocked(_ pc: PlaneCopy?, to d: Desktop, backIndex: Int) {
        guard !hdrViews.isEmpty else {
            if d.hdrPlaneKey != nil || d.regions.contains(where: { $0.slots.contains { $0.hdrPlane != nil } }) {
                Self.dropPlanesLocked(d)      // presentation ended while this upload copied
            }
            return
        }
        func invalidateAll() {
            for r in d.regions { for s in r.slots { s.hdrValid = false; s.hdrStaleAll = true; s.hdrStale.removeAll() } }
        }
        guard let pc, let key = pc.key, !pc.sizeMismatch else {
            // no plane (none produced, freed) or a size race: every copy is stale; draws show SDR
            if d.hdrPlaneKey != nil || pc?.sizeMismatch == true { invalidateAll() }
            d.hdrPlaneKey = nil
            return
        }
        if !Self.sameKey(d.hdrPlaneKey, key) { invalidateAll() }
        d.hdrPlaneKey = key
        for (k, region) in d.regions.enumerated() {
            let back = region.slots[backIndex]
            if let t = pc.newTextures[k] { back.hdrPlane = t }
            guard back.hdrPlane != nil else { continue }
            back.hdrStale.removeAll(keepingCapacity: true)
            back.hdrStaleAll = false
            back.hdrValid = true
            let other = region.slots[1 - backIndex]
            if !other.hdrStaleAll, k < pc.dirtyLocal.count {
                other.hdrStale.append(contentsOf: pc.dirtyLocal[k])
                if other.hdrStale.count > Self.maxStaleRects {
                    other.hdrStale.removeAll()
                    other.hdrStaleAll = true
                }
            }
        }
    }

    /// Copies the changed rectangles of the session framebuffer into the desktop's back buffers
    /// and publishes them. `base` only needs to be valid for the duration of the call.
    /// `hdr`: where the HDR plane is copied from while a view presents HDR (the session; nil, or
    /// no HDR view: nothing happens beyond the SDR path).
    public func upload(token: UInt64, base: UnsafePointer<UInt8>, stride: Int,
                rects: UnsafePointer<DirtyRect>, count: Int, hdr hdrSource: HDRPlaneSource? = nil) {
        let traceStages = Self.traceUploadStages
        let uploadStart = traceStages ? CACurrentMediaTime() : 0
        pthread_mutex_lock(mutex)
        guard token != 0, token == generation, let target = pending ?? desktop else {
            pthread_mutex_unlock(mutex)
            return
        }
        pthread_mutex_unlock(mutex)
        target.writeLock.lock()
        defer { target.writeLock.unlock() }
        pthread_mutex_lock(mutex)
        let wantPlane = !hdrViews.isEmpty && hdrSource != nil
        let toPending = target === pending
        let wasShown = target.hasContent
        let backIndex = 1 - target.front

        if target.regions.contains(where: { $0.slots[backIndex].inFlight > 0 }) {
            // The GPU still samples a back buffer for an earlier frame (it fell more than a
            // frame behind); give it a moment, but never more than `inFlightWaitNanos` in total
            // (the protocol thread must not stall).
            let start = DispatchTime.now().uptimeNanoseconds
            let deadline = start + UInt64(Self.inFlightWaitNanos)
            while target.regions.contains(where: { $0.slots[backIndex].inFlight > 0 }) {
                let now = DispatchTime.now().uptimeNanoseconds
                if now >= deadline { break }
                var timeout = timespec(tv_sec: 0, tv_nsec: Int(deadline - now))
                if pthread_cond_timedwait_relative_np(cond, mutex, &timeout) != 0 { break }
            }
            uploadWaits += 1
            uploadWaitNanos += DispatchTime.now().uptimeNanoseconds - start
        }
        if target.regions.contains(where: { $0.slots[backIndex].inFlight > 0 }) {
            // Still held after the bounded wait: do not touch it. Keep this frame's rectangles
            // for the next upload (it copies them from the framebuffer, which by then holds
            // this content or newer) and publish nothing now — a skipped frame, never a torn one.
            uploadDeferred += 1
            for i in 0..<count { target.deferred.append(rects[i]) }
            if target.deferred.count > Self.maxStaleRects {
                let box = Self.boundingBox(target.deferred)
                target.deferred = [box]
            }
            pthread_mutex_unlock(mutex)
            return
        }
        // Rectangles deferred by earlier uploads go out with this one.
        let deferred = target.deferred
        target.deferred.removeAll(keepingCapacity: true)

        // Clip this frame's rectangles to the desktop.
        var changed: [DirtyRect] = []
        changed.reserveCapacity(count + deferred.count)
        var pixels = 0
        let tw = target.width, th = target.height
        for i in 0..<(count + deferred.count) {
            let r = i < count ? rects[i] : deferred[i - count]
            var x = Int(r.x), y = Int(r.y), w = Int(r.w), h = Int(r.h)
            if x < 0 { w += x; x = 0 }
            if y < 0 { h += y; y = 0 }
            if x + w > tw { w = tw - x }
            if y + h > th { h = th - y }
            if w <= 0 || h <= 0 { continue }
            changed.append(DirtyRect(x: Int32(x), y: Int32(y), w: Int32(w), h: Int32(h)))
            pixels += w * h
        }
        // Per region: this frame's rectangles in region coordinates, and what the back buffer
        // is missing (everything published since it was last current).
        var local: [[DirtyRect]] = []
        var refresh: [[DirtyRect]] = []
        for region in target.regions {
            let rr = region.rect
            var mine: [DirtyRect] = []
            if target.isPlain {
                mine = changed
            } else {
                for c in changed {
                    let x0 = max(Int(c.x), rr.x), y0 = max(Int(c.y), rr.y)
                    let x1 = min(Int(c.x) + Int(c.w), rr.maxX), y1 = min(Int(c.y) + Int(c.h), rr.maxY)
                    if x1 > x0, y1 > y0 {
                        mine.append(DirtyRect(x: Int32(x0 - rr.x), y: Int32(y0 - rr.y), w: Int32(x1 - x0), h: Int32(y1 - y0)))
                    }
                }
            }
            let back = region.slots[backIndex]
            local.append(mine)
            let behind = Self.catchUp(back.staleAll ? [Self.fullRect(region)] : back.stale, coveredBy: mine)
            // …and this frame's rectangles that a remaining catch-up rectangle already copies
            // (a whole-buffer refresh, or a bounding box): copied once, not twice.
            refresh.append(behind + Self.catchUp(mine, coveredBy: behind))
        }
        // Ownership check (a draw only ever samples the front buffer, so once this holds the
        // back buffer stays ours until it is published below).
        if target.regions.contains(where: { $0.slots[backIndex].inFlight > 0 }) { uploadInFlightWrites += 1 }
        pthread_mutex_unlock(mutex)
        let copyStart = traceStages ? CACurrentMediaTime() : 0

        for (k, region) in target.regions.enumerated() where !refresh[k].isEmpty {
            Self.copy(refresh[k], from: base + region.rect.y * stride + region.rect.x * 4, stride: stride,
                      into: region.slots[backIndex])
        }
        // HDR plane next to the frame it belongs to (same back buffer, same publish)
        var planeCopy: PlaneCopy?
        if wantPlane, let src = hdrSource { planeCopy = copyHDRPlane(target, backIndex: backIndex, source: src) }

        pthread_mutex_lock(mutex)
        if wantPlane || target.hdrPlaneKey != nil { applyPlaneCopyLocked(planeCopy, to: target, backIndex: backIndex) }
        sequence &+= 1
        let arrival = CACurrentMediaTime()
        for (k, region) in target.regions.enumerated() {
            let back = region.slots[backIndex]
            back.stale.removeAll(keepingCapacity: true)
            back.staleAll = false
            let front = region.slots[target.front]
            if !front.staleAll {
                front.stale.append(contentsOf: local[k])
                if front.stale.count > Self.maxStaleRects {
                    // Their bounding box (a superset: copying more is always correct), not the
                    // whole buffer — a video in a window arrives as hundreds of tiles per frame,
                    // and the next frame's tiles usually cover the box again (`catchUp`).
                    let box = Self.boundingBox(front.stale)
                    front.stale.removeAll(keepingCapacity: true)
                    front.stale.append(box)
                }
            }
            back.dirtyRects = local[k]
            back.arrival = arrival
            back.uploadStart = uploadStart
            back.copyStart = copyStart
            back.sequence = sequence
        }
        target.front = backIndex
        target.hasPrevious = true
        target.hasContent = true

        var promoted = false
        if toPending {
            Self.notePainted(changed, targets: target.paintTargets, painted: &target.painted, covered: &target.covered)
            // Every monitor (or the whole desktop) mostly arrived, or it has been long enough
            // since something arrived: show it.
            let complete = Self.mostlyPainted(targets: target.paintTargets, covered: target.covered)
            if complete || (target.covered.contains { $0 > 0 } && CACurrentMediaTime() - pendingSince > Self.pendingMaxAge) {
                promotePendingLocked()
                promoted = true
            }
        }
        // Only frames of the desktop that is shown feed the interpolator (a plain desktop: the
        // interpolator is off while several monitors are shown).
        let interp = target === desktop && target.isPlain ? interpolator : nil
        let shownKeys = Set(target.map.keys)
        pthread_mutex_unlock(mutex)

        if let interp, !changed.isEmpty {
            let back = target.regions[0].slots[backIndex]
            // `back` is now the published frame; the next upload writes the other buffer, and
            // writers of this desktop are serialised by `writeLock` (still held), so it is stable.
            // A CPU dirty-rect copy into the interpolator's history (same cost as `copy` above).
            let seq = interp.ingest(base: UnsafeRawPointer(back.base), stride: back.bytesPerRow,
                                    dirty: changed.map(InterpRect.init), time: back.arrival)
            if seq != 0, let hook = interpolatorFeedHook {
                hook(seq, UnsafePointer(back.base), back.bytesPerRow, tw, th, changed)
            }
        }

        stats.noteRemoteUpdate(pixels: pixels)
        if promoted {
            signal.forceRedrawAll()
            notifyShown(shownKeys)
        } else if toPending {
            signal.contentChanged()          // keeps the links ticking for the age promotion
        } else {
            if !wasShown { notifyShown(shownKeys) }
            signal.contentChanged(rects: changed)
        }
    }

    /// Adds this frame's rectangles to the painted coverage of each paint target of a pending
    /// desktop: the area of the union painted so far, so the same strip repainted nine times is
    /// still one strip (`NARU_REGION_V2=0`: the old sum of areas, which read it as nine).
    static func notePainted(_ changed: [DirtyRect], targets: [PixelRect], painted: inout [RectSet],
                            covered: inout [Int]) {
        for (i, t) in targets.enumerated() {
            let area = IntRect(x: t.x, y: t.y, width: t.width, height: t.height)
            if regionV2 {
                let add = changed.map { IntRect($0).intersection(area) }.filter { !$0.isEmpty }
                if !add.isEmpty {
                    painted[i].formUnion(add)
                    covered[i] = painted[i].area
                }
            } else {
                for c in changed { covered[i] += IntRect(c).intersection(area).area }
            }
        }
    }

    /// Every paint target is at least 90 % painted.
    static func mostlyPainted(targets: [PixelRect], covered: [Int]) -> Bool {
        zip(targets, covered).allSatisfy { $1 * 10 >= $0.width * $0.height * 9 }
    }

    /// How long a resized desktop that is partly painted (< 90 % of a monitor) may stay hidden
    /// behind the previous frame. One that has received nothing is never shown (no bright /
    /// black flash on reconnect or resize).
    private static let pendingMaxAge: CFTimeInterval = 1.0

    private func promotePendingLocked() {
        guard let fresh = pending else { return }
        desktop = fresh
        pending = nil
        // The interpolator follows the size that is shown, never the one still being filled.
        if fresh.isPlain {
            interpolator?.configure(width: fresh.width, height: fresh.height, pixelFormat: Self.desktopPixelFormat)
        }
    }

    /// True while a resized desktop is waiting to be shown (the view keeps ticking so
    /// the swap is not missed when the server stays quiet).
    public func hasPendingDesktop() -> Bool {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        // Only a desktop that already has content can still be promoted by age; one that has
        // none waits for an upload (which wakes the link itself), so nothing spins meanwhile.
        return pending?.covered.contains { $0 > 0 } ?? false
    }

    /// The newest frame and the one before it (nil until there are two), e.g. for a frame
    /// interpolator. The buffers stay valid while referenced, but the renderer writes the older
    /// one again with the next upload: copy what must outlive the next frame. nil for a desktop
    /// kept per monitor.
    func frameHistory() -> (current: FrameRef, previous: FrameRef?)? {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        guard let d = desktop, d.isPlain else { return nil }
        func ref(_ s: Slot) -> FrameRef {
            FrameRef(pixelBuffer: s.pixelBuffer, texture: s.texture, dirtyRects: s.dirtyRects,
                     arrival: s.arrival, sequence: s.sequence)
        }
        let slots = d.regions[0].slots
        return (ref(slots[d.front]), d.hasPrevious ? ref(slots[1 - d.front]) : nil)
    }

    // MARK: - main thread

    /// The single decision of what a display tick presents: today the newest frame. A frame
    /// interpolator hooks in here (it may return a generated texture instead). Called with the
    /// mutex held; the returned slot is marked in flight by the caller.
    private func presentationSlotLocked(key: Int?, wholeIfMissing: Bool)
        -> (slot: Slot, desktop: Desktop, region: Region, rect: PixelRect)? {
        // Before the first upload the window shows black (the clear colour), never the
        // unpainted buffer.
        guard let d = desktop, d.hasContent, let r = Self.resolve(d, key: key, wholeIfMissing: wholeIfMissing)
        else { return nil }
        return (r.region.slots[d.front], d, r.region, r.rect)
    }

    /// Draws the desktop — or, with `monitorKey`, one remote monitor of it, 1:1 — into the
    /// layer's next drawable. With `synchronous` the frame is presented inside the current Core
    /// Animation transaction (used while the window is being resized so the picture tracks the
    /// window edge); the interpolator is bypassed then.
    ///
    /// With interpolation on, `target` / `refresh` (the display link's targetTimestamp and
    /// interval) and `viewID` select the real or generated frame due at that vsync; nothing is
    /// drawn when that is the frame this view already shows (unless the tap's `force` is set).
    /// `monitorKey`: the monitor this view shows (nil: the whole desktop); a key the shown
    /// desktop does not map draws the whole desktop when `wholeIfMissing`, else black.
    @discardableResult
    public func draw(in layer: CAMetalLayer, synchronous: Bool, target: CFTimeInterval = 0,
              refresh: CFTimeInterval = 0, viewID: Int = 0, monitorKey: Int? = nil,
              wholeIfMissing: Bool = true, tap: FrameSignal.Tap? = nil,
              linkTimestamp: CFTimeInterval = 0, onArrival: Bool = false,
              traceJIT: Bool = false, traceJITDue: CFTimeInterval = 0,
              presented:(@Sendable (_ committed: CFTimeInterval, _ presentedTime: CFTimeInterval) -> Void)? = nil) -> DrawResult {
        let drawStart = presentTrace == nil ? 0 : CACurrentMediaTime()
        var result = DrawResult()
        let size = layer.drawableSize
        guard size.width >= 1, size.height >= 1 else { return result }
        // A view presenting HDR has a PQ layer (MetalDesktopView.updateHDR); everything else is
        // the SDR path, unchanged.
        let hdr = layer.pixelFormat == Self.hdrDrawablePixelFormat

        pthread_mutex_lock(mutex)
        let interp = synchronous || hdr ? nil : interpolator
        pthread_mutex_unlock(mutex)
        // The interpolator has its own lock: pull outside the renderer mutex.
        var picked: InterpolatedFrame?
        if let interp, target > 0 {
            picked = interp.frame(view: viewID, at: target, refreshInterval: refresh > 0 ? refresh : 1.0 / 60)
            result.keepTicking = picked?.keepTicking ?? false
            if let f = picked, !f.isNew, !(tap?.force.value ?? false) {
                return result      // the frame on glass is still the right one
            }
        }
        tap?.force.value = false

        guard let drawable = layer.nextDrawable() else {
            tap?.force.value = true
            return result
        }
        let gotDrawable = drawStart == 0 ? 0 : CACurrentMediaTime()

        pthread_mutex_lock(mutex)
        var promoted = false
        if let p = pending, p.covered.contains(where: { $0 > 0 }), CACurrentMediaTime() - pendingSince > Self.pendingMaxAge {
            promotePendingLocked()
            promoted = true
        }
        let chosen = presentationSlotLocked(key: monitorKey, wholeIfMissing: wholeIfMissing)
        let smooth = smoothScaling
        let shownKeys = desktop.map { Set($0.map.keys) } ?? []
        // A frame from the interpolator has the shown desktop's size (it is reconfigured on
        // promotion); anything else (a resize racing the pull) falls back to the newest frame.
        var source: MTLTexture? = chosen?.slot.texture
        var fromInterp = false
        if let f = picked, let c = chosen, c.desktop.isPlain,
           c.desktop.width == f.texture.width, c.desktop.height == f.texture.height {
            source = f.texture
            fromInterp = true
        }
        if let tap {
            // Wake this view only for changes in what it samples (nil: anything).
            signal.setRegion(monitorKey == nil ? nil : chosen?.rect, for: tap)
        }

        passDescriptor.colorAttachments[0].texture = drawable.texture
        guard let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
            passDescriptor.colorAttachments[0].texture = nil
            pthread_mutex_unlock(mutex)
            tap?.force.value = true
            return result
        }

        if let source, let c = chosen {
            let dw = drawable.texture.width
            let dh = drawable.texture.height
            // The sampled rectangle in texture coordinates (region-local).
            let sub = PixelRect(x: c.rect.x - c.region.rect.x, y: c.rect.y - c.region.rect.y,
                                width: c.rect.width, height: c.rect.height)
            let fit = FitGeometry.fit(remoteWidth: sub.width, remoteHeight: sub.height,
                                      drawableWidth: dw, drawableHeight: dh)
            if !fit.isEmpty {
                let exact = fit.width == sub.width && fit.height == sub.height
                encoder.setViewport(MTLViewport(originX: Double(fit.x), originY: Double(fit.y),
                                                width: Double(fit.width), height: Double(fit.height),
                                                znear: 0, zfar: 1))
                encoder.setScissorRect(MTLScissorRect(x: fit.x, y: fit.y,
                                                      width: fit.width, height: fit.height))
                let tw = Float(source.width), th = Float(source.height)
                var src = SIMD4<Float>(Float(sub.x) / tw, Float(sub.y) / th, Float(sub.width) / tw, Float(sub.height) / th)
                encoder.setVertexBytes(&src, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
                encoder.setFragmentTexture(source, index: 0)
                if hdr {
                    // composite of the BGRA frame and its HDR plane copy (zero plane: all SDR)
                    encoder.setRenderPipelineState(hdrPipeline)
                    let plane = chosen?.slot.hdrValid == true ? chosen?.slot.hdrPlane : nil
                    encoder.setFragmentTexture(plane ?? zeroPlane, index: 1)
                    var prm = (white: Self.hdrReferenceWhiteNits, smooth: UInt32(exact || !smooth ? 0 : 1))
                    encoder.setFragmentBytes(&prm, length: MemoryLayout.size(ofValue: prm), index: 0)
                } else {
                    encoder.setRenderPipelineState(pipeline)
                    encoder.setFragmentSamplerState(exact || !smooth ? nearestSampler : linearSampler,
                                                    index: 0)
                }
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
        }
        encoder.endEncoding()
        passDescriptor.colorAttachments[0].texture = nil

        if fromInterp, let f = picked {
            f.hold(until: commandBuffer)
        } else if let slot = chosen?.slot {
            slot.inFlight += 1
            commandBuffer.addCompletedHandler { [weak self] _ in
                guard let self else { return }
                pthread_mutex_lock(self.mutex)
                slot.inFlight -= 1
                pthread_cond_broadcast(self.cond)
                pthread_mutex_unlock(self.mutex)
            }
        }
        if let handler = presentedHandler {
            // Diagnostics only: GPU time is reported with the completion, the presentation
            // time with the drawable (either may come first).
            commandBuffer.addCompletedHandler { cb in handler(0, (cb.gpuEndTime - cb.gpuStartTime) * 1000) }
            drawable.addPresentedHandler { d in handler(d.presentedTime, 0) }
        }
        let shownSeq = fromInterp ? picked?.seq ?? 0 : 0
        let shownPhase = fromInterp ? picked?.phase : nil
        var traceBox: TraceBox?
        if let trace = presentTrace {
            var base = PresentTrace(seq: shownSeq, phase: shownPhase,
                                    planned: fromInterp ? picked?.presentTime ?? 0 : 0, target: target, presented: 0,
                                    arrival: fromInterp ? 0 : chosen?.slot.arrival ?? 0)
            base.drawStart = drawStart
            base.gotDrawable = gotDrawable
            base.linkTimestamp = linkTimestamp
            base.onArrival = onArrival
            base.jit = traceJIT
            base.jitDue = traceJITDue
            if !fromInterp, let s = chosen?.slot {
                base.uploadStart = s.uploadStart
                base.copyStart = s.copyStart
            }
            // Emitted once both the GPU completion and the presentation have been seen.
            let box = TraceBox(base, trace)
            traceBox = box
            commandBuffer.addScheduledHandler { _ in box.update { $0.scheduled = CACurrentMediaTime() } }
            commandBuffer.addCompletedHandler { cb in
                box.update { $0.gpuStart = cb.gpuStartTime; $0.gpuEnd = cb.gpuEndTime }
                box.done()
            }
            drawable.addPresentedHandler { d in
                box.update { $0.presented = d.presentedTime }
                box.done()
            }
        }
        if let hook = drawSourceHook, let source {
            hook(source, shownSeq, shownPhase, commandBuffer)
        }
        if let hook = drawableHook, !layer.framebufferOnly {
            hook(drawable.texture, viewID, commandBuffer)
        }
        if synchronous {
            traceBox?.update { $0.committed = CACurrentMediaTime() }
            commandBuffer.commit()
            pthread_mutex_unlock(mutex)
            commandBuffer.waitUntilScheduled()
            drawable.present()
        } else {
            commandBuffer.present(drawable)
            let committed = CACurrentMediaTime()
            traceBox?.update { $0.committed = committed }   // (just before: handlers may run first)
            if let presented {
                drawable.addPresentedHandler { d in presented(committed, d.presentedTime) }
            }
            commandBuffer.commit()
            result.committed = committed
            pthread_mutex_unlock(mutex)
        }
        if promoted {
            signal.forceRedrawAll()
            notifyShown(shownKeys)
        }

        stats.notePresented()
        result.drew = true
        return result
    }

    /// Diagnostics / tests: a copy of the frame currently on screen (the whole desktop; areas
    /// no monitor covers are black when it is kept per monitor).
    public func copyDisplayedImage() -> CGImage? {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        guard let d = desktop else { return nil }
        let w = d.width, h = d.height, rowBytes = w * 4
        var bytes = [UInt8](repeating: 0, count: rowBytes * h)
        bytes.withUnsafeMutableBytes { raw in
            let dst = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            for region in d.regions {
                let slot = region.slots[d.front], r = region.rect
                for y in 0..<r.height {
                    memcpy(dst + (r.y + y) * rowBytes + r.x * 4, slot.base + y * slot.bytesPerRow, r.width * 4)
                }
            }
        }
        // BGRX → force opaque.
        var i = 3
        while i < bytes.count { bytes[i] = 255; i += 4 }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                       space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue
                                                | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

extension InterpRect {
    init(_ r: DirtyRect) {
        self.init(x: Int(r.x), y: Int(r.y), width: Int(r.w), height: Int(r.h))
    }
}

/// Diagnostics: collects one draw's stage timestamps from the GPU completion and presentation
/// handlers (either may come first) and reports the trace once both arrived.
private final class TraceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var trace: MetalRenderer.PresentTrace
    private let sink: @Sendable (MetalRenderer.PresentTrace) -> Void
    private var pending = 2
    init(_ t: MetalRenderer.PresentTrace, _ sink: @escaping @Sendable (MetalRenderer.PresentTrace) -> Void) {
        trace = t; self.sink = sink
    }
    func update(_ f: (inout MetalRenderer.PresentTrace) -> Void) { lock.lock(); f(&trace); lock.unlock() }
    func done() {
        lock.lock(); pending -= 1; let out = pending == 0 ? trace : nil; lock.unlock()
        if let out { sink(out) }
    }
}
