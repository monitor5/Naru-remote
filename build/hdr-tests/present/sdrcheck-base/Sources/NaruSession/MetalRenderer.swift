import CoreVideo
import Foundation
import Metal
import NaruRDP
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
final class MetalRenderer: @unchecked Sendable {
    let device: MTLDevice
    let stats = FrameStats()
    let signal = FrameSignal()

    /// Diagnostics (renderer bench, HUD): called on a Metal thread twice per drawn frame: once
    /// with the GPU time of its draw in ms (presentedTime 0), once with its presentation time
    /// (gpuMs 0; presentedTime 0 if it was never shown). Set it before drawing starts.
    var presentedHandler: (@Sendable (_ presentedTime: CFTimeInterval, _ gpuMs: Double) -> Void)?

    /// Diagnostics (render harness): one call per presented drawable, on a Metal thread.
    struct PresentTrace: Sendable {
        /// Interpolator sequence of the frame shown (0 without interpolator).
        var seq: UInt64
        /// nil: a real frame; else the phase of a generated one.
        var phase: Double?
        /// When the interpolator planned it on glass (0 without interpolator).
        var planned: CFTimeInterval
        /// The display link's target for the draw.
        var target: CFTimeInterval
        /// When it actually reached the glass (0: never shown).
        var presented: CFTimeInterval
        /// Without interpolator: when the frame shown was published by `upload` (else 0; the
        /// interpolator's frames are matched by `seq` through `interpolatorFeedHook`).
        var arrival: CFTimeInterval = 0
    }
    var presentTrace: (@Sendable (PresentTrace) -> Void)?
    /// Diagnostics (render harness, main thread): called before commit with the texture a draw
    /// samples, so the harness can encode a readback into `commandBuffer`.
    var drawSourceHook: ((_ texture: MTLTexture, _ seq: UInt64, _ phase: Double?, _ commandBuffer: MTLCommandBuffer) -> Void)?
    /// Diagnostics (render harness, protocol thread): a real frame was fed to the interpolator
    /// under sequence `seq` (`base` valid for the call only).
    var interpolatorFeedHook: ((_ seq: UInt64, _ base: UnsafePointer<UInt8>, _ stride: Int, _ width: Int,
                                _ height: Int, _ dirty: [naru_rect]) -> Void)?

    /// Diagnostics (multi-monitor tests, main thread): called before commit with the drawable's
    /// texture (the view's layer must have `framebufferOnly == false`), so a test can read back
    /// exactly what a view drew.
    var drawableHook: ((_ drawable: MTLTexture, _ viewID: Int, _ commandBuffer: MTLCommandBuffer) -> Void)?

    /// Main thread: the desktop on screen changed (first content, or a resized / re-laid-out
    /// desktop was promoted). Argument: the monitor keys it maps (empty: one plain desktop).
    var onDesktopShown: (@MainActor (Set<Int>) -> Void)?

    /// What a display tick did.
    struct DrawResult {
        var drew = false
        /// The interpolator has frames due later: keep the display link running.
        var keepTicking = false
    }

    /// One decoded remote frame as the GPU sees it.
    struct FrameRef {
        let pixelBuffer: CVPixelBuffer
        let texture: MTLTexture
        /// Rectangles that changed relative to the frame before it.
        let dirtyRects: [naru_rect]
        /// `CACurrentMediaTime()` when the frame was published.
        let arrival: CFTimeInterval
        let sequence: UInt64
    }

    /// Pixel format of the desktop buffers. One place, so an HDR variant can choose another.
    static let desktopPixelFormat: MTLPixelFormat = .bgra8Unorm
    private static let desktopCVFormat: OSType = kCVPixelFormatType_32BGRA

    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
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
        var stale: [naru_rect] = []
        var staleAll = false
        var inFlight = 0
        var dirtyRects: [naru_rect] = []
        var arrival: CFTimeInterval = 0
        var sequence: UInt64 = 0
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
        var covered: [Int]
        /// Serialises writers of this desktop's back buffer (one protocol thread in practice;
        /// an old session still closing is turned away by the token before it gets here).
        let writeLock = NSLock()
        init(width: Int, height: Int, regions: [Region], map: [Int: PixelRect]) {
            self.width = width
            self.height = height
            self.regions = regions
            self.map = map
            paintTargets = map.isEmpty ? [PixelRect(x: 0, y: 0, width: width, height: height)]
                                       : Array(Set(map.values)).sorted { ($0.y, $0.x) < ($1.y, $1.x) }
            covered = Array(repeating: 0, count: paintTargets.count)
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
    // ------------------------------------------------------------------------------------

    /// Longest an upload waits for the GPU to release the buffer it is about to write.
    private static let inFlightWaitNanos: Int = 3_000_000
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

    init?() {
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

    func setSmoothScaling(_ on: Bool) {
        pthread_mutex_lock(mutex)
        smoothScaling = on
        pthread_mutex_unlock(mutex)
        signal.forceRedrawAll()
    }

    // MARK: - frame interpolation (main thread unless noted)

    /// Turns client-side frame interpolation on / off / to another amount; takes effect at once,
    /// without reconnecting. Off (or unavailable, or a 10-bit stream) drops the interpolator,
    /// so the off path does no interpolation work at all.
    func setFrameInterpolation(_ mode: InterpolationMode) {
        pthread_mutex_lock(mutex)
        interpMode = mode
        pthread_mutex_unlock(mutex)
        updateInterpolator()
    }

    /// The decoded stream is 10-bit / HDR (VT low-latency interpolation takes 8-bit 4:2:0 only):
    /// interpolation is bypassed while set.
    func setHighBitDepthStream(_ on: Bool) {
        pthread_mutex_lock(mutex)
        highBitDepthStream = on
        pthread_mutex_unlock(mutex)
        updateInterpolator()
    }

    /// A view shows this desktop on a display with `refreshRate` Hz (phases are planned for the
    /// fastest view); call again when the view moves to another display.
    func setInterpolationView(_ id: Int, refreshRate: Double) {
        pthread_mutex_lock(mutex)
        interpViews[id] = refreshRate
        let interp = interpolator
        pthread_mutex_unlock(mutex)
        interp?.setView(id, refreshRate: refreshRate)
    }

    func removeInterpolationView(_ id: Int) {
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
    func interpolationHUDRows(now: CFTimeInterval) -> [(String, String)] {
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
    func interpolationUnavailableReason() -> String? {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        guard !interpMode.isOff, interpolator == nil else { return nil }
        if !FrameInterpolator.isAvailable { return "unavailable (needs macOS 26)" }
        if multiMonitor { return "off (several monitors)" }
        if highBitDepthStream || !FrameInterpolator.supports(pixelFormat: Self.desktopPixelFormat) {
            return "off (10-bit / HDR stream)"
        }
        return "unavailable"
    }

    private func updateInterpolator() {
        pthread_mutex_lock(mutex)
        let want = !interpMode.isOff && !highBitDepthStream && !multiMonitor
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

    // MARK: - multi-monitor (main thread)

    /// The session shows several remote monitors (one view each). Frame interpolation is off
    /// meanwhile: the interpolator takes one frame stream of the desktop's size, and a desktop
    /// of several monitors (up to 7680×4742 here) is far beyond what it can process per frame;
    /// per-monitor interpolators are future work (multimon.md §5).
    func setMultiMonitor(_ on: Bool) {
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
    func planMonitors(_ rects: [Int: PixelRect], primaryKey: Int?) {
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
    func applyServerMonitors(width: Int, height: Int, originX: Int, originY: Int, monitors: [PixelRect]) -> Bool {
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
    func sourceRect(monitorKey: Int?, wholeIfMissing: Bool) -> PixelRect? {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        guard let d = desktop else { return nil }
        return Self.resolve(d, key: monitorKey, wholeIfMissing: wholeIfMissing)?.rect
    }

    /// Monitor keys of the desktop on screen (empty: a plain desktop / nothing yet).
    func shownMonitorKeys() -> Set<Int> {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        guard let d = desktop, d.hasContent else { return [] }
        return Set(d.map.keys)
    }

    /// Diagnostics (HUD / tests): how the desktop on screen is stored.
    func desktopLayoutDescription() -> String {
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
    func displayedSize() -> (width: Int, height: Int) {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        return (desktop?.width ?? 0, desktop?.height ?? 0)
    }

    /// Main thread: a new session is about to feed the renderer. The current picture stays
    /// on screen until the new session delivers its desktop.
    func beginOwner() -> UInt64 {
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
    private static func copy(_ rects: [naru_rect], from base: UnsafePointer<UInt8>, stride: Int,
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

    private static func fullRect(_ r: Region) -> naru_rect {
        naru_rect(x: 0, y: 0, w: Int32(r.rect.width), h: Int32(r.rect.height))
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
    func setFramebuffer(owner: UInt64, pixels: UnsafePointer<UInt8>, width: Int, height: Int,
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

    /// Copies the changed rectangles of the session framebuffer into the desktop's back buffers
    /// and publishes them. `base` only needs to be valid for the duration of the call.
    func upload(token: UInt64, base: UnsafePointer<UInt8>, stride: Int,
                rects: UnsafePointer<naru_rect>, count: Int) {
        pthread_mutex_lock(mutex)
        guard token != 0, token == generation, let target = pending ?? desktop else {
            pthread_mutex_unlock(mutex)
            return
        }
        pthread_mutex_unlock(mutex)
        target.writeLock.lock()
        defer { target.writeLock.unlock() }
        pthread_mutex_lock(mutex)
        let toPending = target === pending
        let wasShown = target.hasContent
        let backIndex = 1 - target.front

        if target.regions.contains(where: { $0.slots[backIndex].inFlight > 0 }) {
            // The GPU still samples a back buffer for an earlier frame (it fell more than a
            // frame behind); give it a moment, but never more than `inFlightWaitNanos` in total
            // (the protocol thread must not stall).
            let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(Self.inFlightWaitNanos)
            while target.regions.contains(where: { $0.slots[backIndex].inFlight > 0 }) {
                let now = DispatchTime.now().uptimeNanoseconds
                if now >= deadline { break }
                var timeout = timespec(tv_sec: 0, tv_nsec: Int(deadline - now))
                if pthread_cond_timedwait_relative_np(cond, mutex, &timeout) != 0 { break }
            }
        }

        // Clip this frame's rectangles to the desktop.
        var changed: [naru_rect] = []
        changed.reserveCapacity(count)
        var pixels = 0
        let tw = target.width, th = target.height
        for i in 0..<count {
            let r = rects[i]
            var x = Int(r.x), y = Int(r.y), w = Int(r.w), h = Int(r.h)
            if x < 0 { w += x; x = 0 }
            if y < 0 { h += y; y = 0 }
            if x + w > tw { w = tw - x }
            if y + h > th { h = th - y }
            if w <= 0 || h <= 0 { continue }
            changed.append(naru_rect(x: Int32(x), y: Int32(y), w: Int32(w), h: Int32(h)))
            pixels += w * h
        }
        // Per region: this frame's rectangles in region coordinates, and what the back buffer
        // is missing (everything published since it was last current).
        var local: [[naru_rect]] = []
        var refresh: [[naru_rect]] = []
        for region in target.regions {
            let rr = region.rect
            var mine: [naru_rect] = []
            if target.isPlain {
                mine = changed
            } else {
                for c in changed {
                    let x0 = max(Int(c.x), rr.x), y0 = max(Int(c.y), rr.y)
                    let x1 = min(Int(c.x) + Int(c.w), rr.maxX), y1 = min(Int(c.y) + Int(c.h), rr.maxY)
                    if x1 > x0, y1 > y0 {
                        mine.append(naru_rect(x: Int32(x0 - rr.x), y: Int32(y0 - rr.y), w: Int32(x1 - x0), h: Int32(y1 - y0)))
                    }
                }
            }
            let back = region.slots[backIndex]
            local.append(mine)
            refresh.append(back.staleAll ? [Self.fullRect(region)] : back.stale + mine)
        }
        pthread_mutex_unlock(mutex)

        for (k, region) in target.regions.enumerated() where !refresh[k].isEmpty {
            Self.copy(refresh[k], from: base + region.rect.y * stride + region.rect.x * 4, stride: stride,
                      into: region.slots[backIndex])
        }

        pthread_mutex_lock(mutex)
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
                    front.stale.removeAll()
                    front.staleAll = true
                }
            }
            back.dirtyRects = local[k]
            back.arrival = arrival
            back.sequence = sequence
        }
        target.front = backIndex
        target.hasPrevious = true
        target.hasContent = true

        var promoted = false
        if toPending {
            for (i, t) in target.paintTargets.enumerated() {
                for c in changed {
                    let x0 = max(Int(c.x), t.x), y0 = max(Int(c.y), t.y)
                    let x1 = min(Int(c.x) + Int(c.w), t.maxX), y1 = min(Int(c.y) + Int(c.h), t.maxY)
                    if x1 > x0, y1 > y0 { target.covered[i] += (x1 - x0) * (y1 - y0) }
                }
            }
            // Every monitor (or the whole desktop) mostly arrived, or it has been long enough
            // since something arrived: show it.
            let complete = zip(target.paintTargets, target.covered).allSatisfy { $1 * 10 >= $0.width * $0.height * 9 }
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
    func hasPendingDesktop() -> Bool {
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
    func draw(in layer: CAMetalLayer, synchronous: Bool, target: CFTimeInterval = 0,
              refresh: CFTimeInterval = 0, viewID: Int = 0, monitorKey: Int? = nil,
              wholeIfMissing: Bool = true, tap: FrameSignal.Tap? = nil) -> DrawResult {
        var result = DrawResult()
        let size = layer.drawableSize
        guard size.width >= 1, size.height >= 1 else { return result }

        pthread_mutex_lock(mutex)
        let interp = synchronous ? nil : interpolator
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
                encoder.setRenderPipelineState(pipeline)
                let tw = Float(source.width), th = Float(source.height)
                var src = SIMD4<Float>(Float(sub.x) / tw, Float(sub.y) / th, Float(sub.width) / tw, Float(sub.height) / th)
                encoder.setVertexBytes(&src, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
                encoder.setFragmentTexture(source, index: 0)
                encoder.setFragmentSamplerState(exact || !smooth ? nearestSampler : linearSampler,
                                                index: 0)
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
        if let trace = presentTrace {
            let base = PresentTrace(seq: shownSeq, phase: shownPhase,
                                    planned: fromInterp ? picked?.presentTime ?? 0 : 0, target: target, presented: 0,
                                    arrival: fromInterp ? 0 : chosen?.slot.arrival ?? 0)
            drawable.addPresentedHandler { d in
                var t = base
                t.presented = d.presentedTime
                trace(t)
            }
        }
        if let hook = drawSourceHook, let source {
            hook(source, shownSeq, shownPhase, commandBuffer)
        }
        if let hook = drawableHook, !layer.framebufferOnly {
            hook(drawable.texture, viewID, commandBuffer)
        }
        if synchronous {
            commandBuffer.commit()
            pthread_mutex_unlock(mutex)
            commandBuffer.waitUntilScheduled()
            drawable.present()
        } else {
            commandBuffer.present(drawable)
            commandBuffer.commit()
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
    func copyDisplayedImage() -> CGImage? {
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
    init(_ r: naru_rect) {
        self.init(x: Int(r.x), y: Int(r.y), width: Int(r.w), height: Int(r.h))
    }
}
