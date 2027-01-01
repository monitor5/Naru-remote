// MetalRenderer, main thread: what a display tick presents, and the draw (architecture.md §4.2).
import CoreVideo
import Foundation
import Metal
import NaruCore
import QuartzCore

extension MetalRenderer {
    /// What a display tick did.
    public struct DrawResult {
        public var drew = false
        /// The interpolator has frames due later: keep the display link running.
        public var keepTicking = false
        /// When the command buffer was committed (`CACurrentMediaTime`, 0: nothing drawn).
        public var committed: CFTimeInterval = 0
    }


    // MARK: - GPU completion (any thread)

    /// A draw's command buffer finished sampling `slot` (Metal completion thread; tests call it
    /// directly to stand in for the GPU).
    /// If this frees the back buffer of a desktop whose last upload was deferred (the server may
    /// have gone static since), its staged rectangles are published off this thread
    /// (`flushDeferred`, Renderer+Upload) — bug 6 of architecture.md §6.
    func releaseInFlight(_ slot: Slot) {
        pthread_mutex_lock(mutex)
        slot.inFlight -= 1
        pthread_cond_broadcast(cond)
        let flush = deferredFlushTarget == nil ? nil : takeDeferredFlushLocked()
        pthread_mutex_unlock(mutex)
        if let flush { deferredFlushQueue.async { [weak self] in self?.flushDeferred(flush) } }
    }

    // MARK: - main thread

    /// The single decision of what a display tick presents: today the newest frame. A frame
    /// interpolator hooks in here (it may return a generated texture instead). Called with the
    /// mutex held; the returned slot is marked in flight by the caller.
    func presentationSlotLocked(key: Int?, wholeIfMissing: Bool)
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
            commandBuffer.addCompletedHandler { [weak self] _ in self?.releaseInFlight(slot) }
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
}
