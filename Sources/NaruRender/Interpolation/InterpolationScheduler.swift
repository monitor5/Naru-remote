import Foundation

/// Decides, per source frame, whether and at which phases to interpolate, when each real
/// and generated frame should be on screen, and which one a view shows at a given vsync.
///
/// Pure logic (no Metal, no locking): `FrameInterpolator` owns it under its lock, and the
/// harness drives it directly with synthetic clocks.
///
/// Timing model. Real frame n arrives at t(n). A generated frame between n-1 and n can only
/// be computed after t(n), so while interpolating real frames are shown late, at
/// `E(n) = t(n) + D` with `D = (1 − φmin)·Î + c + L` (Î = median source interval, φmin = the
/// first phase, c = processing time + margin, L = display-link lead: the view picks a frame
/// about one refresh before it reaches the glass). Phase φ of the pair is shown at
/// `E(n) − (1 − φ)·gap` (gap = t(n) − t(n-1)), so the first generated frame is due right when
/// processing finishes and can be picked. 30 → 60 fps adds ≈ 17 ms + c + L.
/// A frame that starts a motion run (idle before), a tiny change, a scene cut, or a source
/// that is already at display rate is shown at once (D = 0) — no smoothing buffer.
/// A generated frame that is not ready by its slot is skipped, never shown late.
struct InterpolationScheduler {
    enum Kind: Equatable {
        case real
        case generated(phase: Double)
    }

    struct Item {
        let id: UInt64
        /// Source sequence number of the real frame this item ends at (generated items
        /// belong to the pair (seq-1, seq)).
        let seq: UInt64
        let kind: Kind
        /// Planned present time (CACurrentMediaTime base).
        let time: Double
        /// Opaque handle for the owner: history slot (real) or output slot (generated).
        var slot: Int
        var ready: Bool
        var shown = false
    }

    /// What `noteRealFrame` decided.
    struct Plan {
        var phases: [Double]
        var displayTimes: [Double]
        var realTime: Double
        var delay: Double
    }

    var tuning = InterpolationTuning()
    var mode: InterpolationMode = .off
    /// Refresh interval of the fastest view showing this session (seconds).
    var displayInterval: Double = 1.0 / 60.0
    /// Estimated processing time of one pair (seconds), set by the owner.
    var processingEstimate: Double = 0.008
    /// How long before its present time a view decides what to draw (CADisplayLink calls back
    /// about one refresh before `targetTimestamp`); a generated frame must be ready by then.
    var pickLead: Double = 1.0 / 60.0
    /// A recent present time (targetTimestamp) of the fastest view: generated frames are
    /// placed on its vsync grid. nil until a view has pulled.
    var vsyncAnchor: Double?

    private(set) var items: [Item] = []
    private var nextID: UInt64 = 1
    private var lastArrival: Double = -1
    private var lastRealTime: Double = -1
    private var intervals: [Double] = []
    private(set) var medianInterval: Double = 0
    private(set) var currentMultiplier = 1
    private(set) var currentDelay: Double = 0
    /// auto policy level from the source / refresh ratio (ticks = refreshes per source frame):
    /// 2 = interpolate (ticks ≥ autoMinTicks, source ≤ ~0.53 × refresh), 1 = only pairs that take
    /// the exact translation path (autoTranslateMinTicks ≤ ticks < autoMinTicks, e.g. 65 fps on
    /// 120 Hz: cheap enough to fit the interval), 0 = pass through. A new level must hold for
    /// `autoHoldFrames` arrivals before it applies (a source near a boundary does not flap).
    private(set) var autoLevel = 0
    private var autoPending = 0
    private var autoPendingLevel = 0

    // Counters the owner folds into InterpolationStats.
    private(set) var shownGenerated: UInt64 = 0
    private(set) var droppedGenerated: UInt64 = 0

    mutating func reset() {
        for it in items where !it.shown { if case .generated = it.kind { droppedGenerated += 1 } }
        items.removeAll()
        lastArrival = -1
        lastRealTime = -1
        intervals.removeAll()
        medianInterval = 0
        currentMultiplier = 1
        currentDelay = 0
        autoLevel = 0
        autoPending = 0
    }

    var sourceFPS: Double { medianInterval > 0 ? 1 / medianInterval : 0 }

    /// Phases (0…1, exclusive) for a pair, or a skip reason. Does not record anything.
    func phases(gap: Double) -> (phases: [Double], skip: InterpSkipReason?) {
        if mode.isOff { return ([], .modeOff) }
        let ref = medianInterval > 0 ? medianInterval : gap
        if lastArrival < 0 || gap > tuning.idleGap || (medianInterval > 0 && gap > medianInterval * tuning.idleGapFactor) {
            return ([], .idleGap)
        }
        let ticks = ref / displayInterval
        if ticks < 1.5 { return ([], .sourceAtDisplayRate) }
        // auto: a source close to the display rate (65 fps on 120 Hz) is shown as is. Measured on
        // real Windows: interpolating it gave uneven 1.5-1.85x cadence at +19 ms latency.
        if mode == .auto, autoLevel == 0 { return ([], .nearDisplayRate) }
        let cap = Int(ticks.rounded())
        let m: Int
        switch mode {
        case .off: m = 1
        case .auto: m = min(4, cap)
        case .fixed(let k): m = min(k, cap)
        }
        if m < 2 { return ([], .sourceAtDisplayRate) }
        let grid = Double(max(2, tuning.phaseGrid))
        var out: [Double] = []
        for j in 1..<m {
            var q = (Double(j) / Double(m) * grid).rounded() / grid
            q = min(max(q, 1 / grid), 1 - 1 / grid)
            if out.last != q { out.append(q) }
        }
        return (out, nil)
    }

    /// Records the interval statistics for a new real frame. Call once per frame, first.
    mutating func noteArrival(_ t: Double) -> Double {
        let gap = lastArrival >= 0 ? t - lastArrival : .infinity
        if gap.isFinite, gap > 0, gap <= tuning.idleGap {
            intervals.append(gap)
            if intervals.count > 9 { intervals.removeFirst(intervals.count - 9) }
            let s = intervals.sorted()
            medianInterval = s[s.count / 2]
        }
        if medianInterval > 0, intervals.count >= 5 {
            let ticks = medianInterval / displayInterval
            let want = ticks >= tuning.autoMinTicks ? 2 : (ticks >= tuning.autoTranslateMinTicks ? 1 : 0)
            if want == autoLevel {
                autoPending = 0
            } else {
                autoPending = want == autoPendingLevel ? autoPending + 1 : 1
                autoPendingLevel = want
                if autoPending >= tuning.autoHoldFrames { autoLevel = want; autoPending = 0 }
            }
        }
        return gap
    }

    /// Schedules real frame `seq` (arrived at `t`, stored in `slot`). With `phases` non-empty
    /// the pair is interpolated and generated items are added as not-ready placeholders whose
    /// `slot` the owner fills in via `markReady`. Returns the plan (nil = shown at once).
    @discardableResult
    mutating func scheduleReal(seq: UInt64, arrival t: Double, gap: Double, slot: Int, phases: [Double]) -> Plan? {
        lastArrival = t
        let minStep = displayInterval * 0.5
        if phases.isEmpty {
            let time = max(t, earliestReal(arrival: t))
            append(Item(id: newID(), seq: seq, kind: .real, time: time, slot: slot, ready: true))
            lastRealTime = time
            currentMultiplier = 1
            // Keep the planned delay visible only while it is non-zero.
            currentDelay = time - t
            return nil
        }
        let ref = medianInterval > 0 ? medianInterval : gap
        let phiMin = phases.first ?? 0.5
        let delay = (1 - phiMin) * ref + processingEstimate + pickLead
        var realTime = t + delay
        let earliestRealTime = earliestReal(arrival: t)
        if lastRealTime >= 0 { realTime = max(realTime, earliestRealTime) }
        // Place generated frames on the fastest view's vsync grid between the two real frames
        // (irregular cadence, non-integer ratios like 24 → 60), on a 1/8 phase grid; drop any
        // that could not be ready before the view picks it.
        var phases = phases
        let r = displayInterval
        if let anchor = vsyncAnchor, r > 0 {
            // The real frame lands on a vsync anyway: put it on the nearest one, so generated
            // frames sit whole refreshes before it (steady 30 → 60 gives exactly phase 0.5).
            let snapped = anchor + ((realTime - anchor) / r).rounded() * r
            if lastRealTime < 0 || snapped >= earliestRealTime - 1e-9 { realTime = snapped }
            let start = realTime - gap
            var k = ((start + r * 0.5 - anchor) / r).rounded(.up)
            // Never on (or before) the previous real frame's own vsync: at non-integer ratios
            // (24 -> 60: real frames 2 or 3 refreshes apart, pairs 2.5) the pair's first tick can
            // be that vsync, and the generated frame would take the real frame's place there.
            if lastRealTime >= 0 {
                k = max(k, ((lastRealTime + r * 0.5 - anchor) / r).rounded(.up))
            }
            var grid: [Double] = []
            while anchor + k * r < realTime - r * 0.5 {
                let exact = (anchor + k * r - start) / gap
                // 1/4 grid when within a quarter refresh (fewer VT passes), else 1/8.
                let q4 = (exact * 4).rounded() / 4
                let p = abs(q4 - exact) * gap < r * 0.25 ? q4 : (exact * 8).rounded() / 8
                if p >= 0.125, p <= 0.875, grid.last != p { grid.append(p) }
                k += 1
            }
            let wanted = phases.count
            if grid.count > wanted {
                // Fixed multiple lower than the display allows: ticks nearest to j/(wanted+1).
                var chosen: [Double] = []
                for j in 1...wanted {
                    let ideal = Double(j) / Double(wanted + 1)
                    if let best = grid.filter({ !chosen.contains($0) }).min(by: { abs($0 - ideal) < abs($1 - ideal) }) {
                        chosen.append(best)
                    }
                }
                grid = chosen.sorted()
            }
            if !grid.isEmpty { phases = grid }
        }
        let earliest = t + processingEstimate + pickLead - r * 0.5
        phases = phases.filter { realTime - (1 - $0) * gap >= earliest }
        // Generated frames only fill the refreshes between two real frames (with or without a
        // vsync grid): none within half a refresh of the previous real frame.
        if lastRealTime >= 0 { phases = phases.filter { realTime - (1 - $0) * gap >= lastRealTime + minStep } }
        // Hard cap on the real frame's delay: if the plan needs more, give up the pair (the real
        // frame is shown at once); generated frames are never allowed to hold a real one back.
        if realTime - t > tuning.maxRealFrameDelay { phases = [] }
        if phases.isEmpty {
            // Nothing reachable: show as is, without the delay.
            let time = max(t, earliestReal(arrival: t))
            append(Item(id: newID(), seq: seq, kind: .real, time: time, slot: slot, ready: true))
            lastRealTime = time
            currentMultiplier = 1
            currentDelay = time - t
            return nil
        }
        var times: [Double] = []
        for p in phases {
            let gt = realTime - (1 - p) * gap
            times.append(gt)
            append(Item(id: newID(), seq: seq, kind: .generated(phase: p), time: gt, slot: -1, ready: false))
        }
        append(Item(id: newID(), seq: seq, kind: .real, time: realTime, slot: slot, ready: true))
        lastRealTime = realTime
        currentMultiplier = phases.count + 1
        currentDelay = realTime - t
        return Plan(phases: phases, displayTimes: times, realTime: realTime, delay: realTime - t)
    }

    /// The earliest present time of the next real frame (arrived at `t`). While the source is
    /// slower than the display, its own vsync after the previous real frame: a frame that is not
    /// interpolated (busy, tiny change) right behind a delayed one would otherwise land on that
    /// frame's vsync and hide it. A source at or above the display rate (or a burst that would
    /// queue past `maxRealFrameDelay`) keeps the half-refresh step: frames are dropped, never queued.
    private func earliestReal(arrival t: Double) -> Double {
        guard lastRealTime >= 0 else { return t }
        let own = lastRealTime + displayInterval
        if medianInterval >= displayInterval * 1.5, own - t <= tuning.maxRealFrameDelay { return own }
        return lastRealTime + displayInterval * 0.5
    }

    /// The pair's generated frames will not come (scene cut, error): drop them.
    mutating func cancelGenerated(seq: UInt64) {
        items.removeAll { it in
            if it.seq == seq, case .generated = it.kind, !it.ready { droppedGenerated += 1; return true }
            return false
        }
    }

    mutating func markReady(seq: UInt64, phase: Double, slot: Int) -> Bool {
        guard let i = items.firstIndex(where: { $0.seq == seq && $0.kind == .generated(phase: phase) }) else {
            return false
        }
        items[i].slot = slot
        items[i].ready = true
        return true
    }

    /// The item a view should present at `target` (its next vsync), or nil before the
    /// first frame. `future` tells the view to keep its display link running.
    mutating func pick(target: Double, refreshInterval: Double) -> (item: Item?, future: Bool) {
        let horizon = target + refreshInterval * 0.5
        var best: Int?
        var future = false
        for (i, it) in items.enumerated() {
            if it.time > horizon { future = true; continue }
            guard it.ready else { continue }
            // Never late: a generated frame that missed its own refresh slot is skipped
            // (unless it is already on screen and simply stays there).
            if case .generated = it.kind, !it.shown, it.time < target - refreshInterval * 0.5 { continue }
            if let b = best, items[b].time > it.time { continue }
            best = i
        }
        // A real frame due on this vsync that no view has shown yet wins over a later generated
        // frame in the same window (the plan keeps them apart; this guards the rule): real frames
        // never lose to generated ones. The generated one then missed its slot and is skipped.
        if let b = best, items[b].kind != .real, !items[b].shown {
            let lo = target - refreshInterval * 0.5
            if let r = items.indices.last(where: { items[$0].kind == .real && items[$0].ready && !items[$0].shown
                && items[$0].time >= lo && items[$0].time <= horizon && items[$0].time < items[b].time }) {
                best = r
            }
        }
        // Pending (not yet ready) generated frames still due later keep the link alive too.
        if !future { future = items.contains { !$0.ready && $0.time > target - refreshInterval } }
        guard let b = best else { return (nil, future) }
        if !items[b].shown {
            items[b].shown = true
            if case .generated = items[b].kind { shownGenerated += 1 }
        }
        return (items[b], future)
    }

    /// Removes items no view can still need. `keepAfter`: the oldest target time any view
    /// has picked for recently; the newest item at or before it stays (it may be on screen).
    mutating func prune(keepAfter t: Double) -> [Item] {
        var newestPast: Int?
        for (i, it) in items.enumerated() where it.time <= t && it.ready {
            if let n = newestPast, items[n].time > it.time { continue }
            newestPast = i
        }
        var removed: [Item] = []
        var kept: [Item] = []
        for (i, it) in items.enumerated() {
            let stale = it.time < t - 0.001 && i != newestPast
            if stale {
                if case .generated = it.kind, !it.shown { droppedGenerated += 1 }
                removed.append(it)
            } else {
                kept.append(it)
            }
        }
        items = kept
        // Hard cap (no view is pulling: hidden window).
        while items.count > 24 {
            let it = items.removeFirst()
            if case .generated = it.kind, !it.shown { droppedGenerated += 1 }
            removed.append(it)
        }
        return removed
    }

    func isReferenced(slot: Int, real: Bool) -> Bool {
        items.contains { it in
            guard it.slot == slot else { return false }
            if case .real = it.kind { return real }
            return !real
        }
    }

    /// Real frames scheduled but not yet due (their slot must not be overwritten).
    func pendingSeqs() -> [UInt64] { items.compactMap { $0.kind == .real ? $0.seq : nil } }

    /// Tests: adds an item as is.
    mutating func injectForTest(_ it: Item) { append(it) }

    private mutating func newID() -> UInt64 { defer { nextID &+= 1 }; return nextID }
    private mutating func append(_ it: Item) {
        items.append(it)
        items.sort { $0.time < $1.time }
    }
}
