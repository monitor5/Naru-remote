// FrameInterpolator: the pair job on the job queue (classify, translate, VT model, composite)
// (architecture.md §4.4).
import CoreVideo
import Foundation
import Metal
import QuartzCore

extension FrameInterpolator {
    // MARK: - pair job (job queue)

    struct PairJob {
        let generation: UInt64
        let seq: UInt64
        let prev: Slot
        let cur: Slot
        let region: InterpRect
        /// This frame's dirty rectangles (clipped); `region` is their bounding box.
        let rects: [InterpRect]
        let frameWidth: Int
        let frameHeight: Int
        let procWidth: Int
        let procHeight: Int
        let phases: [Double]
        let interval: Double
        let exactGuard: Bool
        let tuning: InterpolationTuning
        /// Arrival time of the real frame: the schedule needs arrival → ready, which includes
        /// the history copy on the feeding thread and queueing, not just the job.
        let arrival: Double
        /// Only classify the pair (in-place streak): no frames are made.
        let analyseOnly: Bool
        /// The VT session for the processing size is ready (else only the translation path runs).
        let modelReady: Bool
        let lastMotion: (dx: Int, dy: Int)?
    }

    /// What the job made of a pair.
    enum PairOutcome {
        case frames([(Int, Slot)], motion: (dx: Int, dy: Int)?)
        case sceneCut
        case inPlace
        /// No translation and the model is not ready yet.
        case warming
        /// analyseOnly: the pair has motion (translation or not) - interpolate again.
        case moving
    }

    func run(_ job: PairJob) {
        let t0 = CACurrentMediaTime()
        var modelTime: Double = 0
        var outcome: Result<PairOutcome, Error> = .failure(InterpError.cancelled)
        var scale: Double = 0
        do {
            outcome = .success(try process(job, modelTime: &modelTime, scale: &scale))
        } catch {
            outcome = .failure(error)
        }
        let elapsed = CACurrentMediaTime() - t0
        let sinceArrival = CACurrentMediaTime() - job.arrival

        lock.lock()
        job.prev.gpuRefs -= 1
        job.cur.gpuRefs -= 1
        jobInFlight = false
        let current = job.generation == generation && !closed
        var newContent = false
        if current {
            switch outcome {
            case .success(.inPlace): inPlaceStreak += 1
            case .success(.moving), .success(.frames): inPlaceStreak = 0
            default: break
            }
        }
        switch outcome {
        case .success(.frames(let slots, let motion)):
            if current {
                lastMotion = motion
                if let motion { stats.translatedPairs &+= 1; stats.lastMotion = motion } else { stats.modelPairs &+= 1 }
                stats.recentPaths.append((job.seq, motion))
                if stats.recentPaths.count > 64 { stats.recentPaths.removeFirst(stats.recentPaths.count - 64) }
            }
            for (i, p) in job.phases.enumerated() {
                let (s, slot) = slots[i]
                slot.gpuRefs -= 1
                if current, sched.markReady(seq: job.seq, phase: p, slot: s) {
                    newContent = true
                } else {
                    droppedLate &+= 1
                }
            }
            if current {
                stats.pairsInterpolated &+= 1
                stats.generatedFrames &+= UInt64(job.phases.count)
                stats.lastProcessingMs = elapsed * 1000
                var sample = sinceArrival
                if seedSamples > 0 {
                    seedSamples -= 1
                    if job.interval > 0 { sample = min(sample, job.interval * 0.5) }
                }
                avgJob = avgJob == 0 ? sample : avgJob * 0.85 + sample * 0.15
                recentJobs.append(sample)
                if recentJobs.count > 20 { recentJobs.removeFirst(recentJobs.count - 20) }
                stats.avgArrivalToReadyMs = avgJob * 1000
                stats.avgProcessingMs = avgJob * 1000
                stats.avgModelMs = stats.avgModelMs == 0 ? modelTime * 1000 : stats.avgModelMs * 0.85 + modelTime * 150
                if motion == nil {
                    // Level adaptation and the processing-size readout follow the model path only.
                    stats.processingWidth = job.procWidth
                    stats.processingHeight = job.procHeight
                    stats.processingScale = scale
                    adaptLevelLocked(elapsed: elapsed, interval: job.interval, tuning: job.tuning)
                }
            }
        case .success(let other):
            if current {
                sched.cancelGenerated(seq: job.seq)
                if !job.analyseOnly {
                    switch other {
                    case .sceneCut: stats.skipped[InterpSkipReason.sceneCut.rawValue] += 1
                    case .inPlace: stats.skipped[InterpSkipReason.inPlaceChange.rawValue] += 1
                    case .warming: stats.skipped[InterpSkipReason.backendWarming.rawValue] += 1
                    default: break
                    }
                }
            }
        case .failure(let e):
            if current {
                sched.cancelGenerated(seq: job.seq)
                if case InterpError.cancelled = e {} else {
                    stats.skipped[InterpSkipReason.backendError.rawValue] += 1
                    stats.lastError = String(describing: e)
                }
            }
        }
        lock.unlock()
        if newContent { onNewContent?() }
    }

    enum InterpError: Error { case cancelled, gpu(String), noBuffers(String) }

    /// Classifies the pair and makes its in-between frames:
    ///  1. translation search (coarse 4×4 grid, then full resolution around the winner): when one
    ///     integer motion explains the change (scroll, dragged window), frames are shifted real
    ///     pixels - exact, sharp, ~1 ms, no model;
    ///  2. else, when most of the box is bit-identical in both frames, the content changed in
    ///     place (text redrawn): no frames (a cross-fade would smear text);
    ///  3. else the VT model, with the strict per-pixel guard (prev == cur -> real pixel).
    func process(_ job: PairJob, modelTime: inout Double, scale outScale: inout Double) throws -> PairOutcome {
        guard let kernels, let queue else { throw InterpError.gpu("no GPU objects") }
        let R = job.region
        let tn = job.tuning

        // Dirty mask over R (1 byte per pixel, 1 = inside one of the frame's dirty rects).
        guard let dirtyMask = device.makeBuffer(length: max(1, R.width * R.height), options: .storageModeShared) else {
            throw InterpError.gpu("dirty mask")
        }
        let mp = dirtyMask.contents().assumingMemoryBound(to: UInt8.self)
        if job.rects.count == 1 {
            memset(mp, 1, R.width * R.height)
        } else {
            memset(mp, 0, R.width * R.height)
            for r in job.rects {
                let x0 = r.x - R.x, y0 = r.y - R.y
                for y in y0..<(y0 + r.height) { memset(mp + y * R.width + x0, 1, r.width) }
            }
        }

        // 1. Analysis + coarse translation search (one command buffer).
        let cf = InterpolationKernels.coarseFactor
        let cw = (R.width + cf - 1) / cf, ch = (R.height + cf - 1) / cf
        var cands: [SIMD2<Int32>] = []
        if tn.translationPath {
            let ay = min(ch - 1, tn.translationMaxAxis / cf), ax = min(cw - 1, tn.translationMaxAxis / cf)
            if ay > 0 { for d in 1...ay { cands.append(SIMD2(0, Int32(d))); cands.append(SIMD2(0, Int32(-d))) } }
            if ax > 0 { for d in 1...ax { cands.append(SIMD2(Int32(d), 0)); cands.append(SIMD2(Int32(-d), 0)) } }
            let m = min(tn.translationMax2D / cf, max(0, min(cw, ch) - 1))
            if m > 0 { for dy in -m...m { for dx in -m...m where dx != 0 && dy != 0 { cands.append(SIMD2(Int32(dx), Int32(dy))) } } }
        }
        guard let coarsePrev = device.makeBuffer(length: max(4, cw * ch * 4), options: .storageModeShared),
              let coarseCur = device.makeBuffer(length: max(4, cw * ch * 4), options: .storageModeShared),
              let coarseChanged = device.makeBuffer(length: max(1, cw * ch), options: .storageModeShared),
              let counts = device.makeBuffer(length: InterpolationKernels.analyzeCounters * 4, options: .storageModeShared),
              let candBuf = device.makeBuffer(length: max(8, cands.count * 8), options: .storageModeShared),
              let candOut = device.makeBuffer(length: (cands.count + 1) * 4, options: .storageModeShared),
              let cb0 = queue.makeCommandBuffer(), let e0 = cb0.makeComputeCommandEncoder() else {
            throw InterpError.gpu("analysis buffers")
        }
        memset(counts.contents(), 0, counts.length)
        memset(candOut.contents(), 0, candOut.length)
        if !cands.isEmpty { cands.withUnsafeBytes { _ = memcpy(candBuf.contents(), $0.baseAddress!, $0.count) } }
        var ap = InterpolationKernels.AnalyzeParams(regionOrigin: SIMD2(UInt32(R.x), UInt32(R.y)),
                                                    regionSize: SIMD2(UInt32(R.width), UInt32(R.height)),
                                                    coarseSize: SIMD2(UInt32(cw), UInt32(ch)), factor: UInt32(cf))
        e0.setComputePipelineState(kernels.analyze)
        e0.setTexture(job.prev.texture, index: 0)
        e0.setTexture(job.cur.texture, index: 1)
        e0.setBytes(&ap, length: MemoryLayout<InterpolationKernels.AnalyzeParams>.stride, index: 0)
        e0.setBuffer(dirtyMask, offset: 0, index: 1)
        e0.setBuffer(coarsePrev, offset: 0, index: 2)
        e0.setBuffer(coarseCur, offset: 0, index: 3)
        e0.setBuffer(coarseChanged, offset: 0, index: 4)
        e0.setBuffer(counts, offset: 0, index: 5)
        do {
            let (g, t) = InterpolationKernels.threadgroups(kernels.analyze, width: cw, height: ch)
            e0.dispatchThreadgroups(g, threadsPerThreadgroup: t)
        }
        if !cands.isEmpty {
            // ≤ ~20 k coarse samples per candidate, rows split over 4 threads.
            // ≤ ~12 k coarse samples, every candidate tested per sample.
            let stride = max(1, Int((Double(cw * ch) / 12_000).squareRoot().rounded(.up)))
            var sp = InterpolationKernels.SearchParams(regionOrigin: .zero, size: SIMD2(UInt32(cw), UInt32(ch)),
                                                       stride: UInt32(stride), slices: 1, tol: 10.0 / 255,
                                                       candCount: UInt32(cands.count))
            let samples = ((cw + stride - 1) / stride) * ((ch + stride - 1) / stride)
            e0.memoryBarrier(scope: .buffers)
            e0.setComputePipelineState(kernels.searchCoarse)
            e0.setBuffer(coarsePrev, offset: 0, index: 0)
            e0.setBuffer(coarseCur, offset: 0, index: 1)
            e0.setBuffer(coarseChanged, offset: 0, index: 2)
            e0.setBuffer(candBuf, offset: 0, index: 3)
            e0.setBuffer(candOut, offset: 0, index: 4)
            e0.setBytes(&sp, length: MemoryLayout<InterpolationKernels.SearchParams>.stride, index: 5)
            e0.dispatchThreads(MTLSize(width: samples, height: 1, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: min(256, kernels.searchCoarse.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
        }
        e0.endEncoding()
        cb0.commit()
        cb0.waitUntilCompleted()
        if let e = cb0.error { throw InterpError.gpu(String(describing: e)) }
        if Self.debugTiming { print(String(format: "interp dbg cb0 %.2f ms cands %d coarse %dx%d", (cb0.gpuEndTime - cb0.gpuStartTime) * 1000, cands.count, cw, ch)) }
        let cp = counts.contents().assumingMemoryBound(to: UInt32.self)
        let inMask = Int(cp[0]), changed = Int(cp[1]), same = Int(cp[2])
        if changed == 0 { return job.analyseOnly ? .inPlace : .inPlace }   // redrawn identically

        // 2. Fine search around the coarse winner (and around the last pair's motion).
        var motion: (dx: Int, dy: Int)?
        var viewport = false
        if !cands.isEmpty {
            let co = candOut.contents().assumingMemoryBound(to: UInt32.self)
            var best = -1
            var bestScore = 0.0
            let coarseTotal = Double(co[cands.count])
            for i in 0..<cands.count where coarseTotal > 0 {
                let sc = Double(co[i]) / coarseTotal
                let v = cands[i]
                if sc > bestScore + 1e-9 || (abs(sc - bestScore) <= 1e-9 && best >= 0
                    && abs(v.x) + abs(v.y) < abs(cands[best].x) + abs(cands[best].y)) {
                    best = i; bestScore = sc
                }
            }
            if Self.debugTiming { print(String(format: "interp dbg coarse best (%d,%d) %.3f of %.0f", best >= 0 ? cands[best].x : 0, best >= 0 ? cands[best].y : 0, bestScore, coarseTotal)) }
            var fine: [SIMD2<Int32>] = []
            func add(_ v: SIMD2<Int32>) { if v != .zero, !fine.contains(v) { fine.append(v) } }
            // The coarse grid is 4 px: a shift that is not a multiple of 4 scores lower there.
            if best >= 0, bestScore >= 0.2 {
                // The four best coarse candidates, each ± 2 px at full resolution (a coarse block
                // straddles the true shift when it is not a multiple of 4).
                let order = (0..<cands.count).sorted { co[$0] > co[$1] }.prefix(4)
                for i in order where Double(co[i]) >= 0.5 * Double(co[best]) {
                    let c = cands[i] &* Int32(cf)
                    for dy in -2...2 { for dx in -2...2 { add(c &+ SIMD2(Int32(dx), Int32(dy))) } }
                }
            }
            if let lm = job.lastMotion {
                for dy in -1...1 { for dx in -1...1 { add(SIMD2(Int32(lm.dx + dx), Int32(lm.dy + dy))) } }
            }
            if fine.count > 128 { fine.removeLast(fine.count - 128) }
            if !fine.isEmpty {
                guard let fBuf = device.makeBuffer(length: fine.count * 8, options: .storageModeShared),
                      let fOut = device.makeBuffer(length: (fine.count + 1) * 12, options: .storageModeShared),
                      let cb1 = queue.makeCommandBuffer(), let e1 = cb1.makeComputeCommandEncoder() else {
                    throw InterpError.gpu("fine search")
                }
                fine.withUnsafeBytes { _ = memcpy(fBuf.contents(), $0.baseAddress!, $0.count) }
                memset(fOut.contents(), 0, fOut.length)
                let stride = max(1, Int((Double(R.area) / 60_000).squareRoot().rounded(.up)))
                var sp = InterpolationKernels.SearchParams(regionOrigin: SIMD2(UInt32(R.x), UInt32(R.y)),
                                                           size: SIMD2(UInt32(R.width), UInt32(R.height)),
                                                           stride: UInt32(stride), slices: 1, tol: tn.translationTolerance,
                                                           candCount: UInt32(fine.count))
                let samples = ((R.width + stride - 1) / stride) * ((R.height + stride - 1) / stride)
                e1.setComputePipelineState(kernels.searchFine)
                e1.setTexture(job.prev.texture, index: 0)
                e1.setTexture(job.cur.texture, index: 1)
                e1.setBuffer(dirtyMask, offset: 0, index: 0)
                e1.setBuffer(fBuf, offset: 0, index: 1)
                e1.setBuffer(fOut, offset: 0, index: 2)
                e1.setBytes(&sp, length: MemoryLayout<InterpolationKernels.SearchParams>.stride, index: 3)
                e1.dispatchThreads(MTLSize(width: samples, height: 1, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: min(256, kernels.searchFine.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
                e1.endEncoding()
                cb1.commit()
                cb1.waitUntilCompleted()
                if let e = cb1.error { throw InterpError.gpu(String(describing: e)) }
                if Self.debugTiming { print(String(format: "interp dbg cb1 %.2f ms fine %d", (cb1.gpuEndTime - cb1.gpuStartTime) * 1000, fine.count)) }
                let fo = fOut.contents().assumingMemoryBound(to: UInt32.self)
                var fb = -1
                var fScore = 0.0
                let fChanged = Double(fo[fine.count * 3]), fSampled = Double(fo[fine.count * 3 + 1])
                // Among the candidates that explain enough, the one with the least error wins.
                var fErr = Double.infinity
                var ambiguous = false
                // Mean error (levels) over the pixels the candidate explains.
                func err(_ i: Int) -> Double { Double(fo[i * 3 + 2]) / 16 / max(1, Double(fo[i * 3])) }
                for i in 0..<fine.count where fChanged >= 16 {
                    let sc = Double(fo[i * 3]) / fChanged
                    guard sc >= tn.translationMinExplained else { continue }
                    let e = err(i)
                    if e < fErr - 1e-9 || (abs(e - fErr) <= 1e-9 && fb >= 0
                        && abs(fine[i].x) + abs(fine[i].y) < abs(fine[fb].x) + abs(fine[fb].y)) {
                        fb = i; fScore = sc; fErr = e
                    }
                }
                // A periodic pattern (stripes, a checkerboard, identical lines) has aliases: another
                // shift more than 2 px away that explains as much with about as little error. The
                // in-between frame would then be a guess - reject.
                if fb >= 0 {
                    for i in 0..<fine.count where i != fb && (abs(fine[i].x - fine[fb].x) > 2 || abs(fine[i].y - fine[fb].y) > 2) {
                        if Double(fo[i * 3]) >= 0.98 * Double(fo[fb * 3]), err(i) <= fErr * 1.25 + 0.25 { ambiguous = true; break }
                    }
                }
                if ambiguous { fb = -1; fScore = 0 }
                // Steady motion: when the previous pair's shift is about as good, keep it (H.264 noise
                // can make a 1 px neighbour score marginally better on smooth gradients).
                if fb >= 0, let lm = job.lastMotion,
                   let i = fine.firstIndex(of: SIMD2(Int32(lm.dx), Int32(lm.dy))), i != fb,
                   Double(fo[i * 3]) >= 0.98 * Double(fo[fb * 3]), err(i) <= fErr * 1.15 + 0.1 {
                    fb = i; fScore = Double(fo[i * 3]) / fChanged; fErr = err(i)
                }
                if Self.debugTiming { print(String(format: "interp dbg coarse best (%d,%d) %.3f fine best %@ %.3f changed %.0f", best >= 0 ? cands[best].x : 0, best >= 0 ? cands[best].y : 0, bestScore, fb >= 0 ? "(\(fine[fb].x),\(fine[fb].y))" : "-", fScore, fChanged)) }
                if fb >= 0, fScore >= tn.translationMinExplained {
                    let v = (dx: Int(fine[fb].x), dy: Int(fine[fb].y))
                    lock.lock()
                    let prevCand = lastCandidate
                    lastCandidate = (v.dx, v.dy, job.seq)
                    lock.unlock()
                    let steady = prevCand.map { $0.seq + 2 >= job.seq && abs($0.dx - v.dx) <= 2 && abs($0.dy - v.dy) <= 2 } ?? false
                    if fScore >= tn.translationSureExplained || steady {
                        motion = v
                        viewport = fSampled > 0 && Double(fo[fb * 3 + 1]) / fSampled >= 0.9
                    }
                } else {
                    lock.lock(); lastCandidate = nil; lock.unlock()
                }
            }
        }
        let staticFraction = inMask > 0 ? Double(same) / Double(inMask) : 0
        lock.lock(); lastPairTranslated = motion != nil; lock.unlock()
        if job.analyseOnly { return motion == nil && staticFraction >= tn.inPlaceStaticFraction ? .inPlace : .moving }
        if motion == nil, tn.translationPath, staticFraction >= tn.inPlaceStaticFraction { return .inPlace }
        if motion == nil, !job.modelReady { return .warming }

        // Output slots: copies of the previous real frame outside R, refreshed by dirty rects.
        lock.lock()
        guard job.generation == generation, !closed else { lock.unlock(); throw InterpError.cancelled }
        var slots: [(Int, Slot)] = []
        var refresh: [[InterpRect]] = []
        let full = InterpRect(x: 0, y: 0, width: job.frameWidth, height: job.frameHeight)
        for _ in job.phases {
            guard let i = takeOutputSlotLocked(excluding: slots.map(\.0)) else { break }
            let o = outputs[i]
            o.gpuRefs += 1
            slots.append((i, o))
            let prevSeq = job.prev.seq
            var rects: [InterpRect] = [full]
            if o.baseSeq != 0, prevSeq >= o.baseSeq, prevSeq - o.baseSeq <= 8 {
                var rs: [InterpRect] = o.written.isEmpty ? [] : [o.written]
                var ok = true
                var sq = o.baseSeq + 1
                while sq <= prevSeq { if let r = recentRects[sq] { rs += r } else { ok = false }; sq += 1 }
                if ok { rects = Self.simplify(rs, width: job.frameWidth, height: job.frameHeight) }
            }
            refresh.append(rects)
            o.baseSeq = 0     // being written
        }
        lock.unlock()
        guard slots.count == job.phases.count else {
            lock.lock(); for (_, o) in slots { o.gpuRefs -= 1 }; lock.unlock()
            throw InterpError.noBuffers("output slots")
        }
        func copyPrev(_ cb: MTLCommandBuffer, into out: MTLTexture, rects: [InterpRect]) {
            guard !rects.isEmpty, let blit = cb.makeBlitCommandEncoder() else { return }
            for r in rects where !r.isEmpty {
                // Everything inside R is written by the composite anyway.
                if R.x <= r.x, R.y <= r.y, R.maxX >= r.maxX, R.maxY >= r.maxY { continue }
                blit.copy(from: job.prev.texture, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: r.x, y: r.y, z: 0),
                          sourceSize: MTLSize(width: r.width, height: r.height, depth: 1),
                          to: out, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: r.x, y: r.y, z: 0))
            }
            blit.endEncoding()
        }
        func finish(_ cb: MTLCommandBuffer) throws -> [(Int, Slot)] {
            cb.commit()
            cb.waitUntilCompleted()
            if Self.debugTiming { print(String(format: "interp dbg composite %.2f ms", (cb.gpuEndTime - cb.gpuStartTime) * 1000)) }
            lock.lock()
            if cb.error != nil { for (_, o) in slots { o.gpuRefs -= 1 } }
            else { for (_, o) in slots { o.baseSeq = job.prev.seq; o.written = R } }
            lock.unlock()
            if let e = cb.error { throw InterpError.gpu(String(describing: e)) }
            return slots
        }

        // 3a. Translation: shifted real pixels.
        if let motion {
            outScale = 1
            guard let cb = queue.makeCommandBuffer() else { throw InterpError.gpu("command buffer") }
            for (k, p) in job.phases.enumerated() {
                let out = slots[k].1.texture
                copyPrev(cb, into: out, rects: refresh[k])
                guard let ce = cb.makeComputeCommandEncoder() else { throw InterpError.gpu("encoder") }
                let u = SIMD2(Int32((Double(motion.dx) * p).rounded()), Int32((Double(motion.dy) * p).rounded()))
                let v = SIMD2(Int32(motion.dx), Int32(motion.dy))
                var prm = InterpolationKernels.ShiftParams(
                    regionOrigin: SIMD2(UInt32(R.x), UInt32(R.y)), regionSize: SIMD2(UInt32(R.width), UInt32(R.height)),
                    u: u, w: v &- u, v: v, frameSize: SIMD2(Int32(job.frameWidth), Int32(job.frameHeight)),
                    tol: tn.translationTolerance, nearCur: p >= 0.5 ? 1 : 0, viewport: viewport ? 1 : 0)
                ce.setComputePipelineState(kernels.shiftComposite)
                ce.setTexture(job.prev.texture, index: 0)
                ce.setTexture(job.cur.texture, index: 1)
                ce.setTexture(out, index: 2)
                ce.setBytes(&prm, length: MemoryLayout<InterpolationKernels.ShiftParams>.stride, index: 0)
                ce.setBuffer(dirtyMask, offset: 0, index: 1)
                let (g, t) = InterpolationKernels.threadgroups(kernels.shiftComposite, width: R.width, height: R.height)
                ce.dispatchThreadgroups(g, threadsPerThreadgroup: t)
                ce.endEncoding()
            }
            return .frames(try finish(cb), motion: motion)
        }

        // 3b. The model.
        guard let backend, let cache = textureCache, let histogram else {
            lock.lock(); for (_, o) in slots { o.gpuRefs -= 1 }; lock.unlock()
            throw InterpError.gpu("no GPU objects")
        }
        do {
            let r = try modelFrames(job, backend: backend, cache: cache, histogram: histogram, kernels: kernels,
                                    queue: queue, dirtyMask: dirtyMask, slots: slots, refresh: refresh,
                                    copyPrev: copyPrev, modelTime: &modelTime, scale: &outScale)
            guard let cb = r else {
                lock.lock(); for (_, o) in slots { o.gpuRefs -= 1 }; lock.unlock()
                return .sceneCut
            }
            return .frames(try finish(cb), motion: nil)
        } catch {
            lock.lock(); for (_, o) in slots { o.gpuRefs -= 1 }; lock.unlock()
            throw error
        }
    }

    /// VT path: returns the (uncommitted) composite command buffer, or nil for a scene cut.
    func modelFrames(_ job: PairJob, backend: InterpolationBackend, cache: CVMetalTextureCache,
                             histogram: MTLBuffer, kernels: InterpolationKernels, queue: MTLCommandQueue,
                             dirtyMask: MTLBuffer, slots: [(Int, Slot)], refresh: [[InterpRect]],
                             copyPrev: (MTLCommandBuffer, MTLTexture, [InterpRect]) -> Void,
                             modelTime: inout Double, scale outScale: inout Double) throws -> MTLCommandBuffer? {
        let pw = job.procWidth, ph = job.procHeight
        // Processing window S (frame px): processing size / scale, covering the changed box,
        // 1:1 when the box fits (crop), downscaled otherwise (never upscaled).
        let R = job.region
        let s0 = min(Double(pw) / Double(job.frameWidth), Double(ph) / Double(job.frameHeight))
        let s = max(s0, min(1, Double(pw) / Double(max(1, R.width)), Double(ph) / Double(max(1, R.height))))
        outScale = s
        let sw = Double(pw) / s, sh = Double(ph) / s
        func origin(_ lo: Int, _ len: Int, _ win: Double, _ full: Int) -> Double {
            if win >= Double(full) { return (Double(full) - win) / 2 }
            let c = Double(lo) + Double(len) / 2 - win / 2
            return min(max(0, c), Double(full) - win)
        }
        let ox = origin(R.x, R.width, sw, job.frameWidth)
        let oy = origin(R.y, R.height, sh, job.frameHeight)

        let src0 = try backend.makeBuffer(width: pw, height: ph)
        let src1 = try backend.makeBuffer(width: pw, height: ph)
        var dsts: [CVPixelBuffer] = []
        for _ in job.phases { dsts.append(try backend.makeBuffer(width: pw, height: ph)) }

        func planes(_ pb: CVPixelBuffer) throws -> (CVMetalTexture, CVMetalTexture) {
            var y: CVMetalTexture?, c: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .r8Unorm, pw, ph, 0, &y)
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .rg8Unorm, pw / 2, ph / 2, 1, &c)
            guard let y, let c else { throw InterpError.gpu("plane wrap") }
            return (y, c)
        }

        // Both real frames → 420v at the processing window, plus luma histograms.
        memset(histogram.contents(), 0, histogram.length)
        guard let cb1 = queue.makeCommandBuffer(), let enc = cb1.makeComputeCommandEncoder() else {
            throw InterpError.gpu("command buffer")
        }
        let p0 = try planes(src0), p1 = try planes(src1)
        enc.setComputePipelineState(kernels.toNV12)
        enc.setBuffer(histogram, offset: 0, index: 1)
        for (i, (slot, pl)) in [(job.prev, p0), (job.cur, p1)].enumerated() {
            var prm = InterpolationKernels.ConvertParams(
                srcOrigin: SIMD2(Float(ox), Float(oy)), srcScale: SIMD2(Float(1 / s), Float(1 / s)),
                procSize: SIMD2(UInt32(pw), UInt32(ph)), histOffset: UInt32(i * InterpolationKernels.histogramBins),
                taps: s < 0.75 ? 2 : 1)
            enc.setTexture(slot.texture, index: 0)
            enc.setTexture(CVMetalTextureGetTexture(pl.0), index: 1)
            enc.setTexture(CVMetalTextureGetTexture(pl.1), index: 2)
            enc.setBytes(&prm, length: MemoryLayout<InterpolationKernels.ConvertParams>.stride, index: 0)
            let (g, t) = InterpolationKernels.threadgroups(kernels.toNV12, width: pw / 2, height: ph / 2)
            enc.dispatchThreadgroups(g, threadsPerThreadgroup: t)
        }
        enc.endEncoding()
        cb1.commit()
        cb1.waitUntilCompleted()
        if let e = cb1.error { throw InterpError.gpu(String(describing: e)) }

        // Scene cut: most of the frame changed and the brightness distribution moved a lot.
        let frameArea = Double(job.frameWidth * job.frameHeight)
        if Double(R.area) >= job.tuning.sceneCutAreaFraction * frameArea {
            let hp = histogram.contents().assumingMemoryBound(to: UInt32.self)
            let n = InterpolationKernels.histogramBins
            var a = 0.0, b = 0.0
            for i in 0..<n { a += Double(hp[i]); b += Double(hp[n + i]) }
            var d = 0.0
            if a > 0, b > 0 { for i in 0..<n { d += abs(Double(hp[i]) / a - Double(hp[n + i]) / b) } }
            if d >= job.tuning.sceneCutHistogramDistance { return nil }
        }

        lock.lock()
        let stillCurrent = job.generation == generation && !closed
        lock.unlock()
        guard stillCurrent else { throw InterpError.cancelled }
        let tm = CACurrentMediaTime()
        try backend.interpolate(previous: src0, current: src1, phases: job.phases, destinations: dsts,
                                seq: job.seq, timeout: max(0.25, job.interval * 4))
        modelTime = CACurrentMediaTime() - tm

        guard let cb2 = queue.makeCommandBuffer() else { throw InterpError.gpu("command buffer") }
        let legacy = job.tuning.legacyTileGuard
        let ts = InterpolationKernels.tileSize
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Uint, width: legacy ? (R.width + ts - 1) / ts : 1,
                                                          height: legacy ? (R.height + ts - 1) / ts : 1, mipmapped: false)
        td.usage = [.shaderRead, .shaderWrite]
        td.storageMode = .private
        guard let tiles = device.makeTexture(descriptor: td) else { throw InterpError.gpu("tile mask") }
        if legacy {
            var maskParams = InterpolationKernels.CompositeParams(
                regionOrigin: SIMD2(UInt32(R.x), UInt32(R.y)), regionSize: SIMD2(UInt32(R.width), UInt32(R.height)),
                srcOrigin: .zero, srcScale: SIMD2(1, 1), procSize: .zero, exactGuard: 0)
            if let me = cb2.makeComputeCommandEncoder() {
                me.setComputePipelineState(kernels.staticTiles)
                me.setTexture(job.prev.texture, index: 0)
                me.setTexture(job.cur.texture, index: 1)
                me.setTexture(tiles, index: 2)
                me.setBytes(&maskParams, length: MemoryLayout<InterpolationKernels.CompositeParams>.stride, index: 0)
                let (g, t) = InterpolationKernels.threadgroups(kernels.staticTiles, width: td.width, height: td.height)
                me.dispatchThreadgroups(g, threadsPerThreadgroup: t)
                me.endEncoding()
            }
        }
        let guardMode: UInt32 = legacy ? 2 : (job.exactGuard ? 1 : 0)
        var genPlanes: [(CVMetalTexture, CVMetalTexture)] = []
        for (k, (_, slot)) in slots.enumerated() {
            let out = slot.texture
            copyPrev(cb2, out, refresh[k])
            let gp = try planes(dsts[k])
            genPlanes.append(gp)
            guard let ce = cb2.makeComputeCommandEncoder() else { throw InterpError.gpu("encoder") }
            var prm = InterpolationKernels.CompositeParams(
                regionOrigin: SIMD2(UInt32(R.x), UInt32(R.y)), regionSize: SIMD2(UInt32(R.width), UInt32(R.height)),
                srcOrigin: SIMD2(Float(ox), Float(oy)), srcScale: SIMD2(Float(1 / s), Float(1 / s)),
                procSize: SIMD2(Float(pw), Float(ph)), exactGuard: guardMode)
            ce.setComputePipelineState(kernels.composite)
            ce.setTexture(job.prev.texture, index: 0)
            ce.setTexture(job.cur.texture, index: 1)
            ce.setTexture(CVMetalTextureGetTexture(gp.0), index: 2)
            ce.setTexture(CVMetalTextureGetTexture(gp.1), index: 3)
            ce.setTexture(out, index: 4)
            ce.setTexture(tiles, index: 5)
            ce.setBytes(&prm, length: MemoryLayout<InterpolationKernels.CompositeParams>.stride, index: 0)
            ce.setBuffer(dirtyMask, offset: 0, index: 1)
            let (g, t) = InterpolationKernels.threadgroups(kernels.composite, width: R.width, height: R.height)
            ce.dispatchThreadgroups(g, threadsPerThreadgroup: t)
            ce.endEncoding()
        }
        // CVMetalTextures must outlive the GPU work.
        cb2.addCompletedHandler { _ in _ = genPlanes; _ = dsts }
        return cb2
    }

    func takeOutputSlotLocked(excluding: [Int]) -> Int? {
        for (i, s) in outputs.enumerated()
        where !excluding.contains(i) && s.gpuRefs == 0 && !sched.isReferenced(slot: i, real: false) {
            return i
        }
        guard outputs.count < Self.maxOutputs,
              let tex = makeTexture(usage: [.shaderRead, .shaderWrite]) else { return nil }
        outputs.append(Slot(texture: tex))
        return outputs.count - 1
    }
}
