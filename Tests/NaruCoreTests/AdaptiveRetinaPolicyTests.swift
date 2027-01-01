import XCTest
@testable import NaruCore

/// `AdaptiveRetinaPolicy` with a fake clock, pinned to `SessionWindowController.adaptiveRetinaTick`
/// at f99270d (a randomized run of 240 000 ticks against a verbatim copy of the old code matched
/// state and switches at every step).
final class AdaptiveRetinaPolicyTests: XCTestCase {
    static let bad = LinkSample(rttMs: 200, bandwidthKbps: 0, fps: 60, decodeMs: 3)        // slow link (RTT)
    static let badDecode = LinkSample(rttMs: 5, bandwidthKbps: 0, fps: 60, decodeMs: 15)   // slow decoder
    static let good = LinkSample(rttMs: 5, bandwidthKbps: 0, fps: 60, decodeMs: 3)
    static let fair = LinkSample(rttMs: 100, bandwidthKbps: 0, fps: 60, decodeMs: 3)       // neither slow nor fast

    func testConstants() {
        XCTAssertEqual(AdaptiveRetinaPolicy.interval, 2)
        XCTAssertEqual(AdaptiveRetinaPolicy.demoteTicks, 3)
        XCTAssertEqual(AdaptiveRetinaPolicy.promoteTicks, 15)
        XCTAssertEqual(AdaptiveRetinaPolicy.minDwell, 60)
    }

    /// Three bad ticks in a row demote; a good tick in between starts the count again.
    func testDemoteAfterThreeBadTicks() {
        var p = AdaptiveRetinaPolicy()
        var t = 1000.0
        func tick(_ q: LinkSample) -> Bool? { t += 2; return p.tick(q, now: t) }
        XCTAssertNil(tick(Self.bad)); XCTAssertNil(tick(Self.bad)); XCTAssertNil(tick(Self.good))
        XCTAssertEqual(p.badTicks, 0)
        XCTAssertNil(tick(Self.bad)); XCTAssertNil(tick(Self.badDecode))
        XCTAssertEqual(tick(Self.bad), true)
        XCTAssertTrue(p.demoted)
        XCTAssertEqual(p.lastSwitch, 1012)
        XCTAssertEqual([p.badTicks, p.goodTicks], [0, 0])
        // a fair link does not count as bad either
        var q = AdaptiveRetinaPolicy()
        for i in 0..<20 { XCTAssertNil(q.tick(Self.fair, now: Double(i))) }
        XCTAssertFalse(q.demoted)
    }

    /// Back to 2x after 15 good ticks in a row, and not before 60 s after the demotion.
    func testPromoteNeedsFifteenGoodTicksAndDwell() {
        var p = AdaptiveRetinaPolicy()
        for i in 1...3 { _ = p.tick(Self.bad, now: 100 + Double(i) * 2) }
        XCTAssertTrue(p.demoted)
        XCTAssertEqual(p.lastSwitch, 106)
        // 14 good, one fair: start again
        var t = 106.0
        for _ in 0..<14 { t += 2; XCTAssertNil(p.tick(Self.good, now: t)) }
        t += 2; XCTAssertNil(p.tick(Self.fair, now: t))
        XCTAssertEqual(p.goodTicks, 0)
        // 15 good ticks end at 106 + 30 + 30 = 166 ≥ 106 + 60
        for i in 0..<15 {
            t += 2
            let r = p.tick(Self.good, now: t)
            if i < 14 { XCTAssertNil(r) } else { XCTAssertEqual(r, false) }
        }
        XCTAssertFalse(p.demoted)
        XCTAssertEqual(p.lastSwitch, 166)
    }

    /// 15 good ticks before the dwell is over: wait (the count keeps climbing) until 60 s.
    func testDwellHoldsPromotion() {
        var p = AdaptiveRetinaPolicy()
        for i in 1...3 { _ = p.tick(Self.bad, now: Double(i)) }   // demoted at 3
        var t = 3.0
        var promotedAt: Double?
        while promotedAt == nil, t < 200 {
            t += 2
            if p.tick(Self.good, now: t) == false { promotedAt = t }
        }
        XCTAssertEqual(promotedAt, 63)
        // the clock starts at 0, so a session younger than 60 s cannot promote at first either
        var q = AdaptiveRetinaPolicy()
        XCTAssertEqual(q.lastSwitch, 0)
        for i in 1...3 { _ = q.tick(Self.bad, now: Double(i)) }
        XCTAssertTrue(q.demoted)
    }

    /// A decoder that is too slow at 2x and fine at 1x (4K AVC444, measured 20.6 / 6.1 ms) must
    /// not switch the desktop back and forth every minute (it was 19 switches in 10 minutes).
    func testFailedReturnsBackOff() {
        var p = AdaptiveRetinaPolicy()
        var switches: [Double] = []
        for i in 1...300 {
            let t = Double(i) * 2
            let q = LinkSample(rttMs: 2, bandwidthKbps: 0, fps: 45, decodeMs: p.demoted ? 6.1 : 20.6)
            if p.tick(q, now: t) != nil { switches.append(t) }
        }
        XCTAssertEqual(switches, [6, 66, 72, 312, 318])
        XCTAssertEqual(p.dwell, 960)
    }

    /// 2x that held for a while: the next trouble is a new event, back to the short wait.
    func testLastingReturnResetsBackoff() {
        var p = AdaptiveRetinaPolicy()
        var t = 0.0
        func run(_ q: LinkSample, until demoted: Bool) { while p.demoted != demoted { t += 2; _ = p.tick(q, now: t) } }
        run(Self.badDecode, until: true); run(Self.good, until: false); run(Self.badDecode, until: true)
        XCTAssertEqual(p.dwell, 240)
        run(Self.good, until: false)
        for _ in 0..<60 { t += 2; _ = p.tick(Self.good, now: t) }
        run(Self.bad, until: true)
        XCTAssertEqual(p.dwell, 60)
    }

    func testReset() {
        var p = AdaptiveRetinaPolicy()
        for i in 1...3 { _ = p.tick(Self.bad, now: Double(i)) }
        _ = p.tick(Self.good, now: 10)
        XCTAssertEqual(p.goodTicks, 1)
        p.reset(enabled: true)          // reconnect: counts restart, the decision stays
        XCTAssertTrue(p.demoted)
        XCTAssertEqual([p.badTicks, p.goodTicks], [0, 0])
        XCTAssertEqual(p.lastSwitch, 3)
        p.reset(enabled: false)         // feature off: back to 2x (lastSwitch kept)
        XCTAssertFalse(p.demoted)
        XCTAssertEqual(p.lastSwitch, 3)
    }
}
