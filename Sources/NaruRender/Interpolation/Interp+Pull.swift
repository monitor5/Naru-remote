// FrameInterpolator: what a view draws at a vsync, stats snapshot, shutdown (architecture.md §4.4).
import CoreVideo
import Foundation
import Metal
import QuartzCore

extension FrameInterpolator {
    // MARK: - pulling (display link, any thread)

    /// The frame view `view` should present at `target` (CADisplayLink.targetTimestamp).
    /// nil before the first frame has been fed.
    func frame(view: Int, at target: Double, refreshInterval: Double) -> InterpolatedFrame? {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return nil }
        if var v = views[view] {
            v.lastTarget = target
            views[view] = v
            if abs(1 / v.rate - sched.displayInterval) < 0.0005 { sched.vsyncAnchor = target }
            // Decaying max of the lead, plus a small margin for the draw itself; ignore nonsense
            // (a synchronous / late pull) beyond 4 refreshes.
            let lead = target - CACurrentMediaTime()
            if lead > 0, lead < 4 / v.rate {
                let old = viewLeads[view] ?? lead
                let nl = max(lead + 0.001, old - 0.0002)
                if abs(nl - old) > 0.0001 || viewLeads[view] == nil { viewLeads[view] = nl; updateDisplayIntervalLocked() }
            }
        }
        let (picked, future) = sched.pick(target: target, refreshInterval: refreshInterval)
        // Prune what every active view has moved past.
        let now = CACurrentMediaTime()
        let oldest = views.values.filter { now - $0.lastTarget < 1 }.map(\.lastTarget).min() ?? target
        _ = sched.prune(keepAfter: min(oldest, target) - refreshInterval)
        stats.generatedShown = sched.shownGenerated
        stats.generatedDropped = sched.droppedGenerated + droppedLate

        guard let it = picked else { return nil }
        let slot: Slot
        var phase: Double?
        switch it.kind {
        case .real:
            guard it.slot >= 0, it.slot < history.count, history[it.slot].seq == it.seq else {
                // Overwritten (history pressure): show the newest complete frame instead.
                guard curSlot >= 0, history[curSlot].seq != 0 else { return nil }
                return makeFrameLocked(history[curSlot], seq: lastSeq, phase: nil, time: it.time,
                                       itemID: it.id, view: view, future: future)
            }
            slot = history[it.slot]
        case .generated(let p):
            guard it.slot >= 0, it.slot < outputs.count else { return nil }
            slot = outputs[it.slot]
            phase = p
        }
        return makeFrameLocked(slot, seq: it.seq, phase: phase, time: it.time, itemID: it.id, view: view, future: future)
    }

    func makeFrameLocked(_ slot: Slot, seq: UInt64, phase: Double?, time: Double, itemID: UInt64,
                                 view: Int, future: Bool) -> InterpolatedFrame {
        slot.gpuRefs += 1
        let isNew = lastItemIDs[view] != itemID
        lastItemIDs[view] = itemID
        return InterpolatedFrame(texture: slot.texture, seq: seq, phase: phase, presentTime: time, isNew: isNew,
                                 keepTicking: future) { [weak self, slot] in
            guard let self else { return }
            self.lock.lock()
            slot.gpuRefs -= 1
            self.lock.unlock()
        }
    }

    func snapshot() -> InterpolationStats {
        lock.lock()
        defer { lock.unlock() }
        var s = stats
        s.generatedShown = sched.shownGenerated
        s.generatedDropped = sched.droppedGenerated + droppedLate
        s.level = level
        return s
    }

    /// Schedule items (tests / diagnostics).
    func scheduledItems() -> [InterpolationScheduler.Item] {
        lock.lock(); defer { lock.unlock() }
        return sched.items
    }

    /// Stops all work. In-flight pair finishes on the job queue and is discarded; VT sessions
    /// end after it. Never blocks on the GPU / ANE.
    func shutdown() {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        generation &+= 1
        sched.reset()
        history.removeAll()
        outputs.removeAll()
        lock.unlock()
        // VT sessions are process-wide (shared per size), nothing to end here.
    }

    /// Tests: a pair is being processed right now.
    var isProcessing: Bool { lock.lock(); defer { lock.unlock() }; return jobInFlight }

    /// Tests: waits until queued work has drained.
    func drain() { jobQueue.sync {} }

    /// Tests / diagnostics: blocks until the level-0 processing session is ready (or failed).
    @discardableResult
    func waitUntilReady(timeout: Double) -> Bool {
        let end = CACurrentMediaTime() + timeout
        while CACurrentMediaTime() < end {
            lock.lock()
            let size = levelSizes.first
            lock.unlock()
            guard let size, let backend else { return false }
            switch backend.prepare(width: size.0, height: size.1) {
            case .ready: return true
            case .failed: return false
            case .starting: usleep(5_000)
            }
        }
        return false
    }
}
