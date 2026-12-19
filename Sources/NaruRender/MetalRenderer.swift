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

    public var presentTrace: (@Sendable (PresentTrace) -> Void)?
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


    /// Pixel format of the desktop buffers. One place, so an HDR variant can choose another.
    public static let desktopPixelFormat: MTLPixelFormat = .bgra8Unorm
    static let desktopCVFormat: OSType = kCVPixelFormatType_32BGRA

    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    /// HDR presentation: `.rgb10a2Unorm` drawables of a PQ / BT.2100 layer (hdr.md §3.3).
    let hdrPipeline: MTLRenderPipelineState
    /// 1×1 zero plane: every texel takes the SDR branch (no plane, or not copied yet).
    let zeroPlane: MTLTexture
    /// Drawable format of a view presenting HDR (R in the low bits, like the plane's PQ word).
    public static let hdrDrawablePixelFormat: MTLPixelFormat = .rgb10a2Unorm
    /// SDR reference white in the PQ layer: BT.2408 graphics white; the layer's EDR metadata maps
    /// it to EDR 1.0, so SDR content keeps its normal brightness next to HDR video.
    public static let hdrReferenceWhiteNits: Float = 203
    let nearestSampler: MTLSamplerState
    let linearSampler: MTLSamplerState
    let passDescriptor = MTLRenderPassDescriptor()

    /// Runs deferred-upload flushes off the Metal completion thread (Renderer+Upload).
    let deferredFlushQueue = DispatchQueue(label: "naru.render.deferred-flush", qos: .userInteractive)
    let mutex: UnsafeMutablePointer<pthread_mutex_t>
    let cond: UnsafeMutablePointer<pthread_cond_t>

    // --- guarded by `mutex` -----------------------------------------------------------
    /// What is drawn.
    var desktop: Desktop?
    /// A freshly (re)sized desktop that is still being filled. Promoted to `desktop`
    /// once it has content, so a resize never flashes an empty frame.
    var pending: Desktop?
    var pendingSince: CFTimeInterval = 0
    /// Planned multi-monitor layouts, newest last (a few kept: the server answers a layout
    /// after the next one may already have been planned).
    var plans: [Plan] = []
    /// Interpolation is off while the session shows several monitors (see `setMultiMonitor`).
    var multiMonitor = false
    var generation: UInt64 = 0
    /// Which `RDPSession` may feed the renderer (a reconnect creates a new one; frames from
    /// the old one that is still shutting down are dropped).
    var owner: UInt64 = 0
    var sequence: UInt64 = 0
    var smoothScaling = true
    /// Frame interpolation (nil while off, unavailable or bypassed: the off path costs nothing).
    var interpolator: FrameInterpolator?
    var interpMode: InterpolationMode = .off
    /// Views showing this desktop and their display refresh rates (re-registered when the
    /// interpolator is created later).
    var interpViews: [Int: Double] = [:]
    /// The stream is 10-bit / HDR: VT interpolation takes 8-bit 4:2:0 only, so it stays off.
    var highBitDepthStream = false
    /// Views presenting HDR (hdr.md §3.3). Non-empty: uploads copy the engine's HDR plane next
    /// to the BGRA frame, and interpolation is off. Empty: no plane textures exist (zero cost).
    var hdrViews = Set<Int>()
    /// HUD (main thread only, not guarded): the previous interpolation sample (Renderer+Interpolation).
    var hudLastInterp: (time: CFTimeInterval, stats: InterpolationStats, presented: UInt64)?
    // ------------------------------------------------------------------------------------

    /// Longest an upload waits for the GPU to release the buffer it is about to write.
    static let inFlightWaitNanos: Int = 3_000_000
    // Diagnostics (present-latency.md, mutex): uploads that had to wait for the GPU, total wait,
    // and uploads that went on writing a buffer the GPU had still not released.
    var uploadWaits: UInt64 = 0
    var uploadWaitNanos: UInt64 = 0
    /// Uploads that found the back buffer still held by the GPU after the wait and were
    /// deferred (never written while in flight).
    var uploadDeferred: UInt64 = 0
    /// Tests: count of buffer writes that happened while the GPU held the buffer (must be 0).
    var uploadInFlightWrites: UInt64 = 0
    /// The desktop whose last upload was deferred and staged (`deferFlush`): flushed by the GPU
    /// completion that frees its back buffer (`releaseInFlight`), unless an upload comes first.
    var deferredFlushTarget: Desktop?
    /// Deferred uploads flushed (diagnostics / tests).
    var deferredFlushes: UInt64 = 0
    /// Deferred uploads are flushed once the GPU releases the buffer (`NARU_DEFER_FLUSH=0`: the
    /// old behaviour, they wait for the next upload). Tests may change it.
    nonisolated(unsafe) static var deferFlush = ProcessInfo.processInfo.environment["NARU_DEFER_FLUSH"] != "0"
    /// Beyond this many pending stale rectangles a buffer is refreshed as a whole.
    static let maxStaleRects = 64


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
}
