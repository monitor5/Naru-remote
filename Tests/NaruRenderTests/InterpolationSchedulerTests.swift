import Foundation
import XCTest
@testable import NaruRender

// Pure timing tests of InterpolationScheduler (docs/handoff/interpolation.md, "Schedule").
// Synthetic clocks only: no Metal device, no VideoToolbox, no display link.

private typealias Sched = InterpolationScheduler

private func makeSched(_ mode: InterpolationMode, hz: Double, processing: Double = 0.008,
                       lead: Double? = nil, anchor: Double? = nil) -> Sched {
    var s = Sched()
    s.mode = mode
    s.displayInterval = 1 / hz
    s.processingEstimate = processing
    s.pickLead = lead ?? 1 / hz
    s.vsyncAnchor = anchor
    return s
}

/// Drives the scheduler the way FrameInterpolator.submit does: noteArrival → phases → scheduleReal.
private struct Feed {
    var s: Sched
    var seq: UInt64 = 0

    struct Result {
        var gap: Double
        var phases: [Double]
        var skip: InterpSkipReason?
        var plan: Sched.Plan?
        var seq: UInt64
    }

    @discardableResult
    mutating func frame(at t: Double, phasesOverride: [Double]? = nil) -> Result {
        seq += 1
        let gap = s.noteArrival(t)
        let (ph, skip) = s.phases(gap: gap)
        let plan = s.scheduleReal(seq: seq, arrival: t, gap: gap, slot: Int(seq % 16), phases: phasesOverride ?? ph)
        return Result(gap: gap, phases: ph, skip: skip, plan: plan, seq: seq)
    }

    /// Frames at a steady rate starting at `start`; returns the last result.
    @discardableResult
    mutating func steady(fps: Double, count: Int, start: Double = 0) -> Result {
        var last: Result!
        for i in 0..<count { last = frame(at: start + Double(i) / fps) }
        return last
    }

    mutating func readyAll() {
        for it in s.items where !it.ready {
            if case let .generated(p) = it.kind { _ = s.markReady(seq: it.seq, phase: p, slot: 100 + Int(it.id)) }
        }
    }
}

private func onGrid(_ t: Double, anchor: Double, r: Double, eps: Double = 1e-6) -> Bool {
    let k = (t - anchor) / r
    return abs(k - k.rounded()) * r < eps
}

final class InterpolationSchedulerTests: XCTestCase {

    // MARK: Mode and count

    func testModeFromMultiplier() {
        XCTAssertEqual(InterpolationMode(multiplier: nil), .auto)
        XCTAssertEqual(InterpolationMode(multiplier: 1), .off)
        XCTAssertEqual(InterpolationMode(multiplier: 0), .off)
        XCTAssertEqual(InterpolationMode(multiplier: 2), .fixed(2))
        XCTAssertEqual(InterpolationMode(multiplier: 4), .fixed(4))
        XCTAssertEqual(InterpolationMode(multiplier: 7), .fixed(4), "capped at 4×")
        XCTAssertTrue(InterpolationMode.off.isOff)
        XCTAssertFalse(InterpolationMode.auto.isOff)
    }

    func testModeOffNeverInterpolates() {
        var f = Feed(s: makeSched(.off, hz: 60))
        for i in 0..<20 {
            let r = f.frame(at: Double(i) / 30)
            XCTAssertEqual(r.skip, .modeOff)
            XCTAssertNil(r.plan)
        }
        XCTAssertTrue(f.s.items.allSatisfy { $0.kind == .real })
        XCTAssertEqual(f.s.currentMultiplier, 1)
    }

    func testMedianOfLastNineIntervalsIgnoringIdleGaps() {
        // (The gap is measured from the previous *scheduled* frame, so drive the full sequence.)
        var f = Feed(s: makeSched(.fixed(2), hz: 60))
        var t = 0.0
        f.frame(at: t)
        XCTAssertEqual(f.s.medianInterval, 0)
        for g in [0.03, 0.05, 0.04] { t += g; f.frame(at: t) }
        XCTAssertEqual(f.s.medianInterval, 0.04, accuracy: 1e-9)
        XCTAssertEqual(f.s.sourceFPS, 25, accuracy: 1e-6)
        t += 0.5; f.frame(at: t)   // > 200 ms: not a cadence sample
        XCTAssertEqual(f.s.medianInterval, 0.04, accuracy: 1e-9)
        for _ in 0..<9 { t += 0.02; f.frame(at: t) }   // pushes the old samples out
        XCTAssertEqual(f.s.medianInterval, 0.02, accuracy: 1e-9)
    }

    func testFixedMultiplesAndPhaseGrid() {
        func phases(_ mode: InterpolationMode, fps: Double, hz: Double, line: UInt = #line) -> [Double] {
            var f = Feed(s: makeSched(mode, hz: hz))
            return f.steady(fps: fps, count: 4).phases
        }
        XCTAssertEqual(phases(.fixed(2), fps: 30, hz: 60), [0.5])
        XCTAssertEqual(phases(.fixed(4), fps: 30, hz: 60), [0.5], "capped at round(ticks)")
        XCTAssertEqual(phases(.fixed(2), fps: 30, hz: 120), [0.5])
        XCTAssertEqual(phases(.fixed(3), fps: 30, hz: 120), [0.25, 0.75], "1/3, 2/3 snapped to the 1/4 grid")
        XCTAssertEqual(phases(.fixed(4), fps: 30, hz: 120), [0.25, 0.5, 0.75])
        XCTAssertEqual(phases(.fixed(3), fps: 20, hz: 60), [0.25, 0.75])
    }

    func testBelowOnePointFiveTicksDoesNothing() {
        var f = Feed(s: makeSched(.fixed(2), hz: 60))
        let r60 = f.steady(fps: 60, count: 6)
        XCTAssertEqual(r60.skip, .sourceAtDisplayRate, "60 fps on 60 Hz")
        XCTAssertNil(r60.plan)

        var lo = Feed(s: makeSched(.fixed(2), hz: 60))
        XCTAssertEqual(lo.steady(fps: 1 / 0.0245, count: 6).skip, .sourceAtDisplayRate, "1.47 ticks")
        var hi = Feed(s: makeSched(.fixed(2), hz: 60))
        let r = hi.steady(fps: 1 / 0.026, count: 6)
        XCTAssertNil(r.skip, "1.56 ticks")
        XCTAssertEqual(r.phases, [0.5])
    }

    func testIdleGapStartsMotionRunWithoutDelay() {
        var f = Feed(s: makeSched(.fixed(2), hz: 60))
        let first = f.frame(at: 0)
        XCTAssertEqual(first.skip, .idleGap, "first frame")
        XCTAssertEqual(f.s.items.last?.time, 0, "shown at once")
        XCTAssertNotNil(f.frame(at: 1.0 / 30).plan)
        // > 200 ms.
        let t1 = 1.0 / 30 + 0.25
        let idle = f.frame(at: t1)
        XCTAssertEqual(idle.skip, .idleGap)
        XCTAssertNil(idle.plan)
        XCTAssertEqual(f.s.currentDelay, 0, accuracy: 1e-12, "D = 0")
        // ≤ 200 ms but > 2.5 Î.
        let t2 = t1 + 1.0 / 30
        XCTAssertNil(f.frame(at: t2).skip)
        XCTAssertEqual(f.frame(at: t2 + 0.1).skip, .idleGap, "0.1 s > 2.5 × 33 ms")
    }

    // MARK: auto policy (interpolation.md §7d)

    func testAutoNeedsFiveSamplesAndFiveHoldFrames() {
        var f = Feed(s: makeSched(.auto, hz: 120))
        var firstInterpolated: Int?
        var near = 0
        for i in 1...16 {
            let r = f.frame(at: Double(i - 1) / 10)
            if r.skip == .nearDisplayRate { near += 1 }
            if r.skip == nil, firstInterpolated == nil {
                firstInterpolated = i
                XCTAssertEqual(r.phases, [0.25, 0.5, 0.75], "auto = min(4, round(12 ticks))")
            }
        }
        // 5 intervals exist at frame 6; the level must then hold for 5 arrivals (frames 6…10).
        XCTAssertEqual(firstInterpolated, 10)
        XCTAssertEqual(near, 8, "frames 2…9")
        XCTAssertEqual(f.s.autoLevel, 2)
    }

    func testAutoLevels() {
        func level(fps: Double, hz: Double) -> Int {
            var f = Feed(s: makeSched(.auto, hz: hz))
            f.steady(fps: fps, count: 20)
            return f.s.autoLevel
        }
        XCTAssertEqual(level(fps: 30, hz: 60), 2)
        XCTAssertEqual(level(fps: 24, hz: 60), 2)
        XCTAssertEqual(level(fps: 60, hz: 120), 2)
        XCTAssertEqual(level(fps: 65, hz: 120), 1, "1.85 ticks: translation-only band")
        XCTAssertEqual(level(fps: 70, hz: 120), 1)
        XCTAssertEqual(level(fps: 85, hz: 120), 0)
        XCTAssertEqual(level(fps: 60, hz: 60), 0)

        // Level 1 still returns phases (the interpolator restricts it to translation pairs).
        var band = Feed(s: makeSched(.auto, hz: 120))
        XCTAssertEqual(band.steady(fps: 65, count: 20).phases, [0.5])
        // 85 fps on 120 Hz: below 1.5 ticks.
        var pass = Feed(s: makeSched(.auto, hz: 120))
        XCTAssertEqual(pass.steady(fps: 85, count: 20).skip, .sourceAtDisplayRate)
        // 1.5 ≤ ticks < 1.6: auto passes through as "near display rate".
        var nearRate = Feed(s: makeSched(.auto, hz: 120))
        XCTAssertEqual(nearRate.steady(fps: 120 / 1.55, count: 20).skip, .nearDisplayRate)
    }

    func testAutoLevelHysteresis() {
        let hz = 60.0, r = 1 / hz
        var f = Feed(s: makeSched(.auto, hz: hz))
        var t = 0.0
        for _ in 0..<20 { f.frame(at: t); t += 1.0 / 30 }
        XCTAssertEqual(f.s.autoLevel, 2)
        // One short interval does not move the median or the level.
        t -= 1.0 / 60; f.frame(at: t); t += 1.0 / 30
        for _ in 0..<3 { f.frame(at: t); t += 1.0 / 30 }
        XCTAssertEqual(f.s.autoLevel, 2)
        // Switch to 50 fps (1.2 ticks → level 0): the level follows only after 5 arrivals wanting it.
        var crossed: Int?, switched: Int?
        for i in 0..<30 {
            f.frame(at: t); t += 1.0 / 50
            if crossed == nil, f.s.medianInterval / r < f.s.tuning.autoTranslateMinTicks { crossed = i }
            if switched == nil, f.s.autoLevel == 0 { switched = i }
        }
        XCTAssertNotNil(crossed)
        XCTAssertEqual(switched.map { $0 - crossed! }, f.s.tuning.autoHoldFrames - 1)
    }

    // MARK: Delay and placement

    func testPassThroughIsShownAtOnceWithMinimumStep() {
        var f = Feed(s: makeSched(.off, hz: 60))
        f.frame(at: 1.000)
        f.frame(at: 1.002)   // two frames 2 ms apart
        let times = f.s.items.map(\.time)
        XCTAssertEqual(times[0], 1.000)
        XCTAssertEqual(times[1], 1.000 + 0.5 / 60, accuracy: 1e-12, "real frames are at least r/2 apart")
    }

    func testDelayFormulaWithoutVsyncAnchor() {
        // 30 → 60: D = (1 − φmin)·Î + c + L = 0.5/30 + 8 ms + 1/60.
        var f = Feed(s: makeSched(.fixed(2), hz: 60, processing: 0.008, lead: 1.0 / 60))
        f.frame(at: 0)
        let t = 1.0 / 30
        let r = f.frame(at: t)
        let plan = try! XCTUnwrap(r.plan)
        let D = 0.5 / 30 + 0.008 + 1.0 / 60
        XCTAssertEqual(plan.phases, [0.5])
        XCTAssertEqual(plan.delay, D, accuracy: 1e-9)
        XCTAssertEqual(plan.realTime, t + D, accuracy: 1e-9)
        XCTAssertEqual(plan.displayTimes[0], t + D - 0.5 / 30, accuracy: 1e-9, "E − (1 − φ)·gap")
        XCTAssertEqual(f.s.currentMultiplier, 2)
        XCTAssertEqual(f.s.currentDelay, D, accuracy: 1e-9)
        let gen = f.s.items.filter { $0.kind != .real }
        XCTAssertEqual(gen.count, 1)
        XCTAssertFalse(gen[0].ready, "placeholder until markReady")
        XCTAssertEqual(f.s.items.map(\.time), f.s.items.map(\.time).sorted(), "items kept in time order")
    }

    func testSteady30To60OnVsyncGridGivesExactHalfPhase() {
        let r = 1.0 / 60, anchor = 0.0042
        var f = Feed(s: makeSched(.fixed(2), hz: 60, anchor: anchor))
        f.frame(at: 0.001)
        for i in 1..<12 {
            let res = f.frame(at: 0.001 + Double(i) / 30)
            let plan = try! XCTUnwrap(res.plan, "pair \(i)")
            XCTAssertTrue(onGrid(plan.realTime, anchor: anchor, r: r), "real frame snapped to a vsync")
            XCTAssertEqual(plan.phases, [0.5])
            XCTAssertEqual(plan.displayTimes[0], plan.realTime - r, accuracy: 1e-9, "one refresh before the real frame")
        }
    }

    func testGeneratedFramesSitOnVsyncTicksFor24To60() {
        let r = 1.0 / 60, anchor = 0.0
        var f = Feed(s: makeSched(.fixed(4), hz: 60, anchor: anchor))
        f.frame(at: 0)
        var generated = 0, pairs = 0
        var genTicks: [Double] = [], realTicks: [Double] = []
        for i in 1..<60 {
            let res = f.frame(at: Double(i) / 24)
            guard let plan = res.plan else { continue }
            pairs += 1
            generated += plan.phases.count
            XCTAssertTrue(onGrid(plan.realTime, anchor: anchor, r: r))
            XCTAssertLessThanOrEqual(plan.phases.count, 2)
            XCTAssertEqual(plan.phases, plan.phases.sorted())
            XCTAssertEqual(Set(plan.phases).count, plan.phases.count)
            for (p, gt) in zip(plan.phases, plan.displayTimes) {
                XCTAssertTrue(p >= 0.125 && p <= 0.875, "phase \(p)")
                XCTAssertEqual((p * 8).rounded(), p * 8, accuracy: 1e-9, "1/8 grid")
                // Phases come from the tick times, rounded to the 1/8 (or 1/4) grid: the planned time
                // is within gap/16 of its tick, well inside the ±r/2 a view picks with.
                let tick = anchor + ((gt - anchor) / r).rounded() * r
                // within r/4 on the 1/4 grid, gap/16 on the 1/8 grid
                XCTAssertLessThanOrEqual(abs(gt - tick), max(r / 4, res.gap / 16) + 1e-9, "generated frame near its vsync tick")
                XCTAssertLessThan(abs(gt - tick), r / 2)
                XCTAssertTrue(gt > plan.realTime - res.gap && gt < plan.realTime)
                genTicks.append(tick)
            }
            realTicks.append(plan.realTime)
        }
        XCTAssertEqual(genTicks.count, Set(genTicks.map { Int(($0 / r).rounded()) }).count, "one generated frame per tick")
        XCTAssertGreaterThan(pairs, 50)
        // 60/24 = 2.5 refreshes per source frame → about 1.5 in-between ticks per pair.
        let perPair = Double(generated) / Double(pairs)
        XCTAssertTrue(perPair > 1.2 && perPair <= 2, "generated per pair \(perPair)")
    }

    func testFixedMultipleBelowDisplayRatePicksTicksNearestIdealPhase() {
        // x2 at 30 fps on 120 Hz: three ticks available (0.25/0.5/0.75), one wanted → 0.5.
        let r = 1.0 / 120
        var f = Feed(s: makeSched(.fixed(2), hz: 120, anchor: 0))
        f.steady(fps: 30, count: 3)
        let plan = try! XCTUnwrap(f.frame(at: 3.0 / 30).plan)
        XCTAssertEqual(plan.phases, [0.5])
        XCTAssertEqual(plan.displayTimes[0], plan.realTime - 2 * r, accuracy: 1e-9)
    }

    func testUnreachablePhasesAreDroppedBeforeScheduling() {
        // Median 1/30, but this gap is 60 ms: early phases would be due before processing can finish.
        let hz = 120.0
        var f = Feed(s: makeSched(.fixed(4), hz: hz, processing: 0.008, lead: 1 / hz))
        f.steady(fps: 30, count: 6)
        let t = 5.0 / 30 + 0.06
        let res = f.frame(at: t)
        XCTAssertEqual(res.phases, [0.25, 0.5, 0.75])
        let plan = try! XCTUnwrap(res.plan)
        XCTAssertEqual(plan.phases, [0.75])
        let earliest = t + 0.008 + 1 / hz - 0.5 / hz
        XCTAssertTrue(plan.displayTimes.allSatisfy { $0 >= earliest })

        // x2: the only phase is unreachable → the real frame is shown at once, no delay.
        var g = Feed(s: makeSched(.fixed(2), hz: hz, processing: 0.008, lead: 1 / hz))
        g.steady(fps: 30, count: 6)
        let none = g.frame(at: t)
        XCTAssertNil(none.plan)
        XCTAssertEqual(g.s.items.last?.time, t)
        XCTAssertEqual(g.s.currentMultiplier, 1)
        XCTAssertFalse(g.s.items.contains { $0.seq == none.seq && $0.kind != .real })
    }

    func testRealFrameDelayCap() {
        // 6 fps x4 on 60 Hz: D = 0.75 × 167 ms + c + L ≈ 142 ms > 100 ms → pair given up.
        var f = Feed(s: makeSched(.fixed(4), hz: 60))
        let res = f.steady(fps: 6, count: 4)
        XCTAssertFalse(res.phases.isEmpty)
        XCTAssertNil(res.plan)
        XCTAssertEqual(f.s.items.last?.time ?? -1, 3.0 / 6, accuracy: 1e-9, "shown at once")

        var s = makeSched(.fixed(4), hz: 60)
        s.tuning.maxRealFrameDelay = 0.2
        var g = Feed(s: s)
        XCTAssertNotNil(g.steady(fps: 6, count: 4).plan)
    }

    // MARK: Pull

    func testPickBeforeAnyFrame() {
        var s = makeSched(.fixed(2), hz: 60)
        let p = s.pick(target: 1, refreshInterval: 1.0 / 60)
        XCTAssertNil(p.item)
        XCTAssertFalse(p.future)
    }

    func testPickLatestReadyAndKeepPreviousWhileNotReady() {
        let r = 1.0 / 60
        var f = Feed(s: makeSched(.fixed(2), hz: 60))
        let first = f.frame(at: 0)
        XCTAssertEqual(f.s.pick(target: 0, refreshInterval: r).item?.seq, first.seq)
        let second = f.frame(at: 1.0 / 30)
        let plan = try! XCTUnwrap(second.plan)
        let gt = plan.displayTimes[0]

        // Generated frame not ready at its slot: the previous image stays, the link keeps ticking.
        var p = f.s.pick(target: gt, refreshInterval: r)
        XCTAssertEqual(p.item?.seq, first.seq)
        XCTAssertEqual(p.item?.kind, .real)
        XCTAssertTrue(p.future)

        XCTAssertTrue(f.s.markReady(seq: second.seq, phase: 0.5, slot: 3))
        XCTAssertFalse(f.s.markReady(seq: 999, phase: 0.5, slot: 3), "unknown pair")
        XCTAssertFalse(f.s.markReady(seq: second.seq, phase: 0.25, slot: 3), "unknown phase")
        p = f.s.pick(target: gt, refreshInterval: r)
        XCTAssertEqual(p.item?.kind, .generated(phase: 0.5))
        XCTAssertEqual(p.item?.slot, 3)
        XCTAssertEqual(f.s.shownGenerated, 1)
        // Picking again does not count twice.
        _ = f.s.pick(target: gt, refreshInterval: r)
        XCTAssertEqual(f.s.shownGenerated, 1)

        // Within r/2 before the real frame's time it is already eligible.
        p = f.s.pick(target: plan.realTime - 0.49 * r, refreshInterval: r)
        XCTAssertEqual(p.item?.kind, .real)
        XCTAssertEqual(p.item?.seq, second.seq)
        // Nothing new: the newest real frame simply stays; no reason to keep ticking.
        p = f.s.pick(target: plan.realTime + 10 * r, refreshInterval: r)
        XCTAssertEqual(p.item?.seq, second.seq)
        XCTAssertFalse(p.future)
    }

    func testGeneratedFrameThatMissedItsSlotIsNeverShownLate() {
        let r = 1.0 / 120
        var f = Feed(s: makeSched(.fixed(4), hz: 120, anchor: 0))
        f.steady(fps: 30, count: 4)
        let res = f.frame(at: 4.0 / 30)
        let plan = try! XCTUnwrap(res.plan)
        XCTAssertEqual(plan.phases.count, 3)
        let g = plan.displayTimes

        // First generated frame becomes ready only after its slot passed.
        _ = f.s.pick(target: g[0], refreshInterval: r)
        XCTAssertTrue(f.s.markReady(seq: res.seq, phase: plan.phases[0], slot: 1))
        var p = f.s.pick(target: g[1], refreshInterval: r)
        XCTAssertNotEqual(p.item?.kind, .generated(phase: plan.phases[0]), "late frame skipped")
        XCTAssertEqual(p.item?.kind, .real, "previous real frame stays")
        XCTAssertEqual(f.s.shownGenerated, 0)

        // Second one on time; it then stays on screen while the third is not ready.
        XCTAssertTrue(f.s.markReady(seq: res.seq, phase: plan.phases[1], slot: 2))
        p = f.s.pick(target: g[1], refreshInterval: r)
        XCTAssertEqual(p.item?.kind, .generated(phase: plan.phases[1]))
        p = f.s.pick(target: g[2], refreshInterval: r)
        XCTAssertEqual(p.item?.kind, .generated(phase: plan.phases[1]), "already shown: stays")
        XCTAssertEqual(f.s.shownGenerated, 1)

        // Pruning past the slots counts the two never-shown generated frames as dropped.
        _ = f.s.pick(target: plan.realTime, refreshInterval: r)
        let droppedBefore = f.s.items.filter { $0.seq < res.seq && $0.kind != .real && !$0.shown }.count
        _ = f.s.prune(keepAfter: plan.realTime)
        XCTAssertEqual(f.s.droppedGenerated, UInt64(droppedBefore + 2))
    }

    func testCancelGeneratedOnSceneCut() {
        let r = 1.0 / 120
        var f = Feed(s: makeSched(.fixed(4), hz: 120))
        f.steady(fps: 30, count: 4)
        let res = f.frame(at: 4.0 / 30)
        let plan = try! XCTUnwrap(res.plan)
        XCTAssertTrue(f.s.markReady(seq: res.seq, phase: plan.phases[0], slot: 9))
        f.s.cancelGenerated(seq: res.seq)
        // Ready ones stay; the not-ready ones are gone and counted.
        XCTAssertEqual(f.s.droppedGenerated, UInt64(plan.phases.count - 1))
        XCTAssertEqual(f.s.items.filter { $0.seq == res.seq }.count, 2)
        XCTAssertEqual(f.s.pick(target: plan.realTime, refreshInterval: r).item?.kind, .real)
    }

    func testMultiViewEachViewGetsItsNearestFrame() {
        // Fastest view 120 Hz plans the phases; the 60 Hz view sets the lead.
        let fast = 1.0 / 120, slow = 1.0 / 60, anchor = 0.0
        var f = Feed(s: makeSched(.fixed(4), hz: 120, lead: slow, anchor: anchor))
        var fastShown: [Double] = [], slowShown: [Double] = []
        var nextFrame = 0.0, frameIndex = 0
        var tFast = 0.0, tSlow = 0.0
        while tFast < 1.0 {
            while nextFrame <= tFast - slow + 1e-9 {   // arrivals before the views decide
                f.frame(at: nextFrame); f.readyAll()
                frameIndex += 1; nextFrame = Double(frameIndex) / 30
            }
            if let it = f.s.pick(target: tFast, refreshInterval: fast).item {
                XCTAssertLessThanOrEqual(it.time, tFast + fast / 2 + 1e-12)
                if let last = fastShown.last { XCTAssertGreaterThanOrEqual(it.time, last) }
                fastShown.append(it.time)
            }
            if tSlow <= tFast {
                if let it = f.s.pick(target: tSlow, refreshInterval: slow).item {
                    XCTAssertLessThanOrEqual(it.time, tSlow + slow / 2 + 1e-12)
                    if let last = slowShown.last { XCTAssertGreaterThanOrEqual(it.time, last) }
                    slowShown.append(it.time)
                }
                // Pruning waits for the slowest view (as FrameInterpolator.pull does).
                _ = f.s.prune(keepAfter: min(tSlow, tFast) - slow)
                tSlow += slow
            }
            tFast += fast
        }
        let fastDistinct = Set(fastShown).count, slowDistinct = Set(slowShown).count
        XCTAssertGreaterThan(fastDistinct, 100, "≈ 4 images per 30 fps frame on 120 Hz")
        XCTAssertGreaterThan(slowDistinct, 50, "the 60 Hz view still changes every refresh")
        XCTAssertGreaterThan(f.s.shownGenerated, 80)
    }

    // MARK: Housekeeping

    func testPruneKeepsNewestPastAndHardCap() {
        let r = 1.0 / 60
        var f = Feed(s: makeSched(.off, hz: 60))
        for i in 0..<5 { f.frame(at: Double(i) * 0.1) }
        let removed = f.s.prune(keepAfter: 0.25)
        XCTAssertEqual(removed.map(\.seq), [1, 2], "0.0 and 0.1 go; 0.2 is the newest at or before 0.25")
        XCTAssertEqual(f.s.items.map(\.seq), [3, 4, 5])
        XCTAssertEqual(f.s.pick(target: 0.25, refreshInterval: r).item?.seq, 3)

        // Hidden window: nobody pulls; at most 24 items survive, unshown generated ones count as dropped.
        var g = Feed(s: makeSched(.fixed(2), hz: 60))
        g.steady(fps: 30, count: 40)
        let before = g.s.items.count
        XCTAssertGreaterThan(before, 24)
        _ = g.s.prune(keepAfter: -1)
        XCTAssertEqual(g.s.items.count, 24)
        XCTAssertGreaterThan(g.s.droppedGenerated, 0)
    }

    func testReferencedSlotsAndPendingSeqs() {
        var f = Feed(s: makeSched(.fixed(2), hz: 60))
        f.frame(at: 0)
        let res = f.frame(at: 1.0 / 30)
        XCTAssertEqual(f.s.pendingSeqs(), [1, 2])
        XCTAssertTrue(f.s.isReferenced(slot: Int(res.seq % 16), real: true))
        XCTAssertFalse(f.s.isReferenced(slot: 42, real: false))
        XCTAssertTrue(f.s.markReady(seq: res.seq, phase: 0.5, slot: 42))
        XCTAssertTrue(f.s.isReferenced(slot: 42, real: false))
        XCTAssertFalse(f.s.isReferenced(slot: 42, real: true))
    }

    func testResetClearsStateAndCountsUnshown() {
        var f = Feed(s: makeSched(.fixed(4), hz: 120))
        f.steady(fps: 30, count: 3)
        let pendingGen = f.s.items.filter { $0.kind != .real && !$0.shown }.count
        XCTAssertGreaterThan(pendingGen, 0)
        f.s.reset()
        XCTAssertTrue(f.s.items.isEmpty)
        XCTAssertEqual(f.s.medianInterval, 0)
        XCTAssertEqual(f.s.currentMultiplier, 1)
        XCTAssertEqual(f.s.droppedGenerated, UInt64(pendingGen))
        XCTAssertEqual(f.frame(at: 10).skip, .idleGap, "first frame after reset starts a new run")
    }

    // MARK: End to end

    func testSteady30To60EveryVsyncShowsANewImage() {
        let r = 1.0 / 60, anchor = 0.0
        var f = Feed(s: makeSched(.fixed(2), hz: 60, lead: r, anchor: anchor))
        var next = 0.0, idx = 0
        var shownIDs: [UInt64] = []
        var target = 0.0, step = 0
        while target < 2.0 {
            while next <= target - r + 1e-9 { f.frame(at: next); f.readyAll(); idx += 1; next = Double(idx) / 30 }
            if let it = f.s.pick(target: target, refreshInterval: r).item { shownIDs.append(it.id) }
            _ = f.s.prune(keepAfter: target - r)
            step += 1
            target = Double(step) * r
        }
        // After warm-up every refresh shows a different image (gen, real, gen, real, …).
        let tail = Array(shownIDs.suffix(90))
        var changes = 0
        for i in 1..<tail.count where tail[i] != tail[i - 1] { changes += 1 }
        XCTAssertEqual(changes, tail.count - 1)
        XCTAssertEqual(f.s.droppedGenerated, 0)
        XCTAssertGreaterThan(f.s.shownGenerated, 50)
    }

    /// End to end at a steady source rate: every real frame that is due reaches the glass, and
    /// generated frames only fill the vsyncs between two real ones (none planned on a real frame's
    /// own vsync, none ever picked over a real frame due on the same vsync).
    private struct EndToEnd {
        var due = 0, missed = 0, generatedShown: UInt64 = 0, generatedPlanned = 0
        var generatedOnRealTick = 0, generatedBeatReal = 0
    }

    /// `busyEvery`: every n-th pair is not interpolated (the owner skipped it: busy, tiny change):
    /// its real frame is scheduled at once, right behind a delayed one.
    private func runEndToEnd(fps: Double, hz: Double, mode: InterpolationMode, seconds: Double = 3,
                             anchor: Double = 0, busyEvery: Int = 0) -> EndToEnd {
        let r = 1.0 / hz
        var f = Feed(s: makeSched(mode, hz: hz, lead: r, anchor: anchor))
        var next = 0.0, idx = 0, step = 0
        // The view pulls on the same vsync grid the scheduler is anchored to (arrivals are not).
        var target = anchor
        var realScheduled = Set<UInt64>(), realShown = Set<UInt64>()
        var allTimes: [UInt64: (real: Bool, time: Double)] = [:]
        var out = EndToEnd()
        while target < seconds {
            while next <= target - r + 1e-9 {
                let busy = busyEvery > 0 && idx > 0 && idx % busyEvery == 0
                let res = f.frame(at: next, phasesOverride: busy ? [] : nil); f.readyAll()
                for it in f.s.items where it.seq == res.seq {
                    allTimes[it.id] = (it.kind == .real, it.time)
                    if it.kind != .real { out.generatedPlanned += 1 }
                }
                if let real = f.s.items.last(where: { $0.seq == res.seq && $0.kind == .real }) { realScheduled.insert(real.id) }
                idx += 1; next = Double(idx) / fps
            }
            // A real frame due on this vsync that has not been shown yet.
            let dueReal = f.s.items.contains { $0.kind == .real && !$0.shown && $0.ready
                && $0.time >= target - r / 2 && $0.time <= target + r / 2 }
            if let it = f.s.pick(target: target, refreshInterval: r).item {
                if it.kind == .real { realShown.insert(it.id) } else if dueReal { out.generatedBeatReal += 1 }
            }
            _ = f.s.prune(keepAfter: target - r)
            step += 1; target = anchor + Double(step) * r
        }
        // The newest real frame may simply not be due yet.
        let due = realScheduled.filter { allTimes[$0]!.time < target - r }
        out.due = due.count
        out.missed = due.subtracting(realShown).count
        out.generatedShown = f.s.shownGenerated
        let realTimes = allTimes.values.filter(\.real).map(\.time)
        out.generatedOnRealTick = allTimes.values.filter { g in
            !g.real && realTimes.contains { abs($0 - g.time) < r / 2 }
        }.count
        return out
    }

    /// 24 → 60 was the case that lost frames: real frames are snapped to vsyncs 2 or 3 refreshes
    /// apart while the pair spans 2.5 refreshes, so a pair's first tick could be the previous real
    /// frame's own vsync; the pull then showed the newer generated frame there and that real frame
    /// never reached the glass (15 of 71 in 3 s). Checked for the other common rates too.
    func testEveryRealFrameIsShownAndGeneratedFramesOnlyFillGaps() {
        let cases: [(fps: Double, hz: Double)] = [(24, 60), (30, 60), (30, 120), (60, 120), (24, 120)]
        for c in cases {
            for (mode, anchor, busy) in [(InterpolationMode.fixed(4), 0.0, 0), (.fixed(4), 0.0031, 0), (.auto, 0.0, 0),
                                         (.fixed(2), 0.0, 0), (.fixed(4), 0.0, 7), (.fixed(4), 0.0031, 3)] {
                let e = runEndToEnd(fps: c.fps, hz: c.hz, mode: mode, anchor: anchor, busyEvery: busy)
                let label = "\(Int(c.fps))->\(Int(c.hz)) \(mode) anchor \(anchor) busy every \(busy)"
                print("\(label): real frames due \(e.due), never shown \(e.missed), generated planned \(e.generatedPlanned) shown \(e.generatedShown), on a real tick \(e.generatedOnRealTick), beat a real \(e.generatedBeatReal)")
                XCTAssertGreaterThan(e.due, Int(c.fps * 2.5), label)
                XCTAssertEqual(e.missed, 0, "\(label): real frames never shown")
                XCTAssertEqual(e.generatedOnRealTick, 0, "\(label): generated frame planned on a real frame's vsync")
                XCTAssertEqual(e.generatedBeatReal, 0, "\(label): generated frame picked over a due real frame")
                // (x2 at 24 -> 120: the one tick chosen is unreachable for the planned delay; nothing
                // is generated, which is the pre-existing plan, not a lost frame.)
                if mode != .fixed(2) {
                    XCTAssertGreaterThan(e.generatedShown, UInt64(c.fps), "\(label): interpolation still fills the gaps")
                }
            }
        }
    }

    /// The pull itself: a real frame due on this vsync wins over a generated frame planned on the
    /// same vsync, even if the plan ever put one there.
    func testPullPrefersRealFrameOnTheSameVsync() {
        let r = 1.0 / 60, t = 1.0
        var s = makeSched(.fixed(4), hz: 60, anchor: 0)
        s.injectForTest(.init(id: 1, seq: 1, kind: .real, time: t - 2 * r, slot: 1, ready: true))
        s.injectForTest(.init(id: 2, seq: 2, kind: .real, time: t, slot: 2, ready: true))
        // A generated frame of the next pair planned 2 ms after the real one (the old 24 -> 60 collision).
        s.injectForTest(.init(id: 3, seq: 3, kind: .generated(phase: 0.25), time: t + 0.002, slot: 7, ready: true))
        s.injectForTest(.init(id: 4, seq: 3, kind: .generated(phase: 0.5), time: t + r, slot: 8, ready: true))
        XCTAssertEqual(s.pick(target: t - 2 * r, refreshInterval: r).item?.id, 1)
        XCTAssertEqual(s.pick(target: t, refreshInterval: r).item?.id, 2, "real frame due on this vsync must win")
        // The generated frame that lost its slot is skipped (never late), the next one fills the gap.
        XCTAssertEqual(s.pick(target: t + r, refreshInterval: r).item?.id, 4)
        // Once shown, a real frame does not hold back a newer generated one on a later pull.
        XCTAssertEqual(s.pick(target: t + r, refreshInterval: r).item?.id, 4)
    }

    /// Randomised cadence and readiness; checks the never-late and ordering rules on every pull.
    func testRandomisedScheduleInvariants() {
        let seeds = ProcessInfo.processInfo.environment["FUZZ_SEEDS"].flatMap(Int.init).map { max(1, $0 / 10) } ?? 20
        var checks = 0
        for seed in 0..<seeds {
            var rng = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 &+ 7
            func rand() -> Double {
                rng = rng &* 6364136223846793005 &+ 1442695040888963407
                return Double(rng >> 11) / Double(1 << 53)
            }
            let hz = [60.0, 120.0][seed % 2]
            let r = 1 / hz
            let mode: InterpolationMode = [.auto, .fixed(2), .fixed(3), .fixed(4)][seed % 4]
            let fps = [15.0, 24.0, 30.0, 40.0, 60.0][seed % 5]
            var f = Feed(s: makeSched(mode, hz: hz, processing: 0.004 + 0.01 * rand(), lead: r, anchor: 0.0005))
            var readyAt: [UInt64: Double] = [:]   // item id → time its job finishes
            var nextArrival = 0.0
            var lastReal: Double?
            var lastPicked = -Double.infinity
            var seenGen = Set<UInt64>()
            var target = 0.0
            while target < 3.0 {
                let now = target - r
                while nextArrival <= now {
                    let res = f.frame(at: nextArrival)
                    let real = f.s.items.last { $0.seq == res.seq && $0.kind == .real }!
                    checks += 3
                    XCTAssertGreaterThanOrEqual(real.time, nextArrival)
                    XCTAssertLessThanOrEqual(real.time - nextArrival, f.s.tuning.maxRealFrameDelay + r / 2 + 1e-9)
                    if let l = lastReal { XCTAssertGreaterThanOrEqual(real.time - l, r / 2 - 1e-9, "real frames ordered") }
                    lastReal = real.time
                    for it in f.s.items where it.seq == res.seq && it.kind != .real {
                        checks += 1
                        XCTAssertTrue(it.time < real.time && it.time > real.time - res.gap)
                        readyAt[it.id] = nextArrival + 0.002 + 0.03 * rand()
                    }
                    // Irregular cadence with occasional idle gaps.
                    let jitter = (rand() - 0.5) * 0.4 / fps
                    nextArrival += rand() < 0.03 ? 0.3 : 1 / fps + jitter
                }
                for it in f.s.items where !it.ready {
                    if let ra = readyAt[it.id], ra <= now, case let .generated(p) = it.kind {
                        _ = f.s.markReady(seq: it.seq, phase: p, slot: 50)
                    }
                }
                if rand() < 0.01, let gen = f.s.items.first(where: { !$0.ready }) { f.s.cancelGenerated(seq: gen.seq) }
                let (item, _) = f.s.pick(target: target, refreshInterval: r)
                if let it = item {
                    checks += 2
                    XCTAssertLessThanOrEqual(it.time, target + r / 2 + 1e-12)
                    XCTAssertGreaterThanOrEqual(it.time, lastPicked, "a view never goes back in time")
                    lastPicked = it.time
                    if case .generated = it.kind, !seenGen.contains(it.id) {
                        checks += 1
                        XCTAssertGreaterThanOrEqual(it.time, target - r / 2 - 1e-12, "generated frame shown late")
                        seenGen.insert(it.id)
                    }
                }
                _ = f.s.prune(keepAfter: target - r)
                target += r
            }
        }
        print("InterpolationScheduler randomised: \(seeds) seeds, \(checks) checks")
    }
}
