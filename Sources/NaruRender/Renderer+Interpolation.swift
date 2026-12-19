// MetalRenderer: frame interpolation settings, HUD rows and frame history (architecture.md §4.2).
import CoreVideo
import Foundation
import Metal
import NaruCore
import QuartzCore

extension MetalRenderer {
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

    func updateInterpolator() {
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
}

extension InterpRect {
    init(_ r: DirtyRect) {
        self.init(x: Int(r.x), y: Int(r.y), width: Int(r.w), height: Int(r.h))
    }
}
