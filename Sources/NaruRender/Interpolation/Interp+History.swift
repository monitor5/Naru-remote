// FrameInterpolator: feeding real frames into the history, history slots, dirty-rect clustering
// (architecture.md §4.4). One lock (`lock`), taken exactly where it was before the split.
import CoreVideo
import Foundation
import Metal
import QuartzCore

extension FrameInterpolator {
    // MARK: - feeding (protocol / decoder thread)

    /// A new real frame in CPU memory (the FreeRDP framebuffer): `base` holds the whole
    /// frame and only needs to stay valid for the duration of the call. 4- or 8-byte pixels
    /// matching `pixelFormat`.
    /// Returns the sequence number the frame got (0: dropped).
    @discardableResult
    func ingest(base: UnsafeRawPointer, stride: Int, dirty: [InterpRect], time: Double) -> UInt64 {
        ingest(dirty: dirty, time: time) { slot, rects in
            let bpp = Self.bytesPerPixel(slot.texture.pixelFormat)
            for r in rects {
                slot.texture.replace(region: MTLRegionMake2D(r.x, r.y, r.width, r.height), mipmapLevel: 0,
                                     withBytes: base + r.y * stride + r.x * bpp, bytesPerRow: stride)
            }
        }
    }

    /// A new real frame already on the GPU (decoder output / renderer texture, same size and
    /// format). Blits the needed rects and waits for that blit (well under 1 ms), so the
    /// caller may overwrite `texture` as soon as this returns.
    @discardableResult
    func ingest(texture: MTLTexture, dirty: [InterpRect], time: Double) -> UInt64 {
        ingest(dirty: dirty, time: time) { [queue] slot, rects in
            guard let cb = queue?.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else { return }
            for r in rects {
                blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: r.x, y: r.y, z: 0),
                          sourceSize: MTLSize(width: r.width, height: r.height, depth: 1),
                          to: slot.texture, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: r.x, y: r.y, z: 0))
            }
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
        }
    }

    /// A new real frame as a CVPixelBuffer / IOSurface in `pixelFormat` (e.g. BGRA decoder output).
    @discardableResult
    func ingest(pixelBuffer: CVPixelBuffer, dirty: [InterpRect], time: Double) -> UInt64 {
        guard let cache = textureCache else { return 0 }
        var cvTex: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pixelBuffer, nil, pixelFormat,
                                                  CVPixelBufferGetWidth(pixelBuffer),
                                                  CVPixelBufferGetHeight(pixelBuffer), 0, &cvTex)
        guard let cvTex, let tex = CVMetalTextureGetTexture(cvTex) else { return 0 }
        return ingest(texture: tex, dirty: dirty, time: time)
    }

    func ingest(dirty: [InterpRect], time t: Double, copy: (Slot, [InterpRect]) -> Void) -> UInt64 {
        lock.lock()
        guard !closed, width > 0, height > 0 else { lock.unlock(); return 0 }
        let gen = generation
        let w = width, h = height
        let seq = lastSeq + 1
        let clipped = dirty.map { $0.clamped(width: w, height: h) }.filter { !$0.isEmpty }
        recentRects[seq] = clipped
        recentRects.removeValue(forKey: seq &- 9)
        guard let (slotIndex, slot) = takeHistorySlotLocked() else { lock.unlock(); return 0 }
        // Rects to bring the slot from what it holds to frame `seq`.
        var rects: [InterpRect] = []
        if slot.seq == 0 || seq - slot.seq > 8 || seq <= slot.seq {
            rects = [InterpRect(x: 0, y: 0, width: w, height: h)]
        } else {
            var s = slot.seq + 1
            while s <= seq { rects += recentRects[s] ?? [InterpRect(x: 0, y: 0, width: w, height: h)]; s += 1 }
            rects = Self.simplify(rects, width: w, height: h)
        }
        slot.seq = 0
        slot.gpuRefs += 1          // nobody else picks it while we write
        lock.unlock()

        copy(slot, rects)

        lock.lock()
        slot.gpuRefs -= 1
        guard gen == generation, !closed else { lock.unlock(); return 0 }
        slot.seq = seq
        let prevIndex = curSlot
        lastSeq = seq
        curSlot = slotIndex
        stats.realFrames &+= 1

        let gap = sched.noteArrival(t)
        var (phases, skip) = sched.phases(gap: gap)
        var bbox = InterpRect.zero
        var changed = 0
        for r in clipped { bbox = bbox.union(r); changed += r.area }
        if skip == nil {
            if changed < sched.tuning.minChangedPixels || min(bbox.width, bbox.height) < sched.tuning.minChangedExtent {
                skip = .tinyChange
            } else if let clusters = Self.clusters(clipped, gap: sched.tuning.jumpGap), clusters.count >= 2,
                      clusters.allSatisfy({ $0.area <= sched.tuning.jumpMaxClusterPixels }) {
                skip = .discontinuous
            } else if prevIndex < 0 || history[prevIndex].seq != seq - 1 {
                skip = .historyFull
            } else if jobInFlight {
                skip = .busy
            } else if !stats.available || !formatSupported {
                skip = .backendError
            } else if inPlaceStreak >= 2 {
                skip = .inPlaceChange     // analysed below, without delaying this frame
            } else if sched.mode == .auto, sched.autoLevel == 1, !lastPairTranslated {
                skip = .nearDisplayRate   // only exact translation pairs here; analysed below
            } else {
                let lv = activeLevelLocked()
                // The exact translation path needs no model session; it may start before VT is warm.
                if let lv { level = lv } else if !sched.tuning.translationPath { skip = .backendWarming }
            }
        }
        let analyseOnly = (skip == .inPlaceChange || (skip == .nearDisplayRate && sched.autoLevel == 1))
            && !jobInFlight && sched.tuning.translationPath && prevIndex >= 0 && history[prevIndex].seq == seq - 1
        if let skip { phases = []; stats.skipped[skip.rawValue] += 1 }
        // Views may not be pulling (hidden window): never let the schedule pin slots for long.
        _ = sched.prune(keepAfter: t - 0.25)
        sched.processingEstimate = processingEstimateLocked()
        let plan = sched.scheduleReal(seq: seq, arrival: t, gap: gap, slot: slotIndex, phases: phases)
        if plan == nil, !phases.isEmpty {
            stats.skipped[InterpSkipReason.busy.rawValue] += 1   // unreachable slots
            noteUnreachableLocked()
        } else if plan != nil {
            unreachablePairs = 0
            plannedSinceUnreachable += 1
            if plannedSinceUnreachable >= 60 { unreachableRetryAfter = 8 }
        }
        phases = plan?.phases ?? []
        stats.sourceFPS = sched.sourceFPS
        stats.multiplier = sched.currentMultiplier
        stats.realFrameDelayMs = sched.currentDelay * 1000
        var job: PairJob?
        if !phases.isEmpty || analyseOnly {
            let prev = history[prevIndex]
            prev.gpuRefs += 1
            slot.gpuRefs += 1
            jobInFlight = true
            let size = levelSizes.isEmpty ? (0, 0) : levelSizes[min(level, levelSizes.count - 1)]
            let modelReady = !levelSizes.isEmpty && backend?.state(width: size.0, height: size.1) == .ready
            job = PairJob(generation: gen, seq: seq, prev: prev, cur: slot, region: bbox, rects: clipped,
                          frameWidth: w, frameHeight: h, procWidth: size.0, procHeight: size.1,
                          phases: phases, interval: sched.medianInterval > 0 ? sched.medianInterval : gap,
                          exactGuard: sched.tuning.exactStaticGuard, tuning: sched.tuning, arrival: t,
                          analyseOnly: phases.isEmpty, modelReady: modelReady, lastMotion: lastMotion)
        }
        lock.unlock()

        if let job { jobQueue.async { [weak self] in self?.run(job) } }
        onNewContent?()
        return seq
    }

    func takeHistorySlotLocked() -> (Int, Slot)? {
        let pending = Set(sched.pendingSeqs())
        // Free: not the current frame, nobody on the GPU, no scheduled real frame needs it.
        var best: Int?
        for (i, s) in history.enumerated() where i != curSlot && s.gpuRefs == 0 && !pending.contains(s.seq) {
            if let b = best, history[b].seq <= s.seq { continue }
            best = i
        }
        if best == nil, history.count < Self.maxHistory, let tex = makeTexture(usage: [.shaderRead]) {
            history.append(Slot(texture: tex))
            best = history.count - 1
        }
        if best == nil {
            // Every slot is referenced by the schedule: give up the oldest scheduled one.
            for (i, s) in history.enumerated() where i != curSlot && s.gpuRefs == 0 {
                if let b = best, history[b].seq <= s.seq { continue }
                best = i
            }
            if best != nil { stats.skipped[InterpSkipReason.historyFull.rawValue] += 1 }
        }
        if best == nil, let tex = makeTexture(usage: [.shaderRead]) {
            history.append(Slot(texture: tex))   // GPU still holds them all (rare)
            best = history.count - 1
        }
        guard let b = best else { return nil }
        return (b, history[b])
    }

    func makeTexture(usage: MTLTextureUsage) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height,
                                                         mipmapped: false)
        d.usage = usage
        d.storageMode = device.hasUnifiedMemory ? .shared : .managed
        let t = device.makeTexture(descriptor: d)
        t?.label = "naru.interp \(width)x\(height)"
        return t
    }

    static func bytesPerPixel(_ f: MTLPixelFormat) -> Int {
        switch f {
        case .rgba16Float, .rgba16Unorm: return 8
        default: return 4   // bgra8Unorm(_srgb), rgba8Unorm, bgr10a2Unorm, rgb10a2Unorm
        }
    }

    /// Bounding boxes of groups of rects that touch (within `gap` px); nil for long lists.
    static func clusters(_ rects: [InterpRect], gap: Int) -> [InterpRect]? {
        guard rects.count > 1, rects.count <= 64 else { return nil }
        var parent = Array(0..<rects.count)
        func find(_ i: Int) -> Int { var i = i; while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }; return i }
        for i in 0..<rects.count {
            let a = rects[i].padded(gap)
            for j in (i + 1)..<rects.count {
                let b = rects[j]
                if a.x < b.maxX && b.x < a.maxX && a.y < b.maxY && b.y < a.maxY { parent[find(i)] = find(j) }
            }
        }
        var boxes: [Int: InterpRect] = [:]
        for i in 0..<rects.count { boxes[find(i)] = (boxes[find(i)] ?? .zero).union(rects[i]) }
        return Array(boxes.values)
    }

    /// Merges a long rect list into its bounding box when that is not much bigger.
    static func simplify(_ rects: [InterpRect], width: Int, height: Int) -> [InterpRect] {
        guard rects.count > 1 else { return rects }
        var box = InterpRect.zero
        var sum = 0
        for r in rects { box = box.union(r); sum += r.area }
        if rects.count > 64 || box.area <= sum * 2 { return [box] }
        return rects
    }
}
