// MetalRenderer diagnostics: the present trace, test read-backs (architecture.md §4.2).
import CoreVideo
import Foundation
import Metal
import NaruCore
import QuartzCore

extension MetalRenderer {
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
    /// Diagnostics (render harness): stamp `PresentTrace.uploadStart` / `copyStart` in `upload`.
    /// Off: no clock reads. Set once before the session starts.
    nonisolated(unsafe) static var traceUploadStages = false
    /// Tests: the published buffer of every region of the shown desktop with its framebuffer
    /// rectangle (per-monitor desktops included; `frameHistory` covers plain desktops only).
    func publishedRegionsForTest() -> [(rect: PixelRect, pixelBuffer: CVPixelBuffer)] {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        guard let d = desktop else { return [] }
        return d.regions.map { ($0.rect, $0.slots[d.front].pixelBuffer) }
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

/// Diagnostics: collects one draw's stage timestamps from the GPU completion and presentation
/// handlers (either may come first) and reports the trace once both arrived.
final class TraceBox: @unchecked Sendable {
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
