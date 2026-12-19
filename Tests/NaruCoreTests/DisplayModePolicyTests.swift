import XCTest
@testable import NaruCore

/// `DisplayModePolicy` with a fake clock, pinned to the controller's `h264Session` bookkeeping
/// and `modeSwitchNeeded` at eb5fd98 (a randomized run of 90 000 events against a verbatim copy
/// of the old code matched every decision and state before the move).
final class DisplayModePolicyTests: XCTestCase {
    static func display(_ w: Int, _ h: Int) -> RemoteDisplay { RemoteDisplay(width: w, height: h, desktopScale: 200, deviceScale: 180) }
    static func layout(_ sizes: [(Int, Int)]) -> RemoteLayout {
        var x = 0
        let ms = sizes.enumerated().map { (i, s) -> RemoteMonitor in
            defer { x += s.0 }
            return RemoteMonitor(displayID: UInt32(i + 1), rect: PixelRect(x: x, y: 0, width: s.0, height: s.1), isPrimary: i == 0,
                                 desktopScale: 100, deviceScale: 100, physicalWidthMM: 0, physicalHeightMM: 0, orientation: 0,
                                 source: MMRect(x: 0, y: 0, width: 100, height: 100))
        }
        return RemoteLayout(monitors: ms, bounds: PixelRect(x: 0, y: 0, width: x, height: 3000), warnings: [])
    }

    func testConstants() {
        XCTAssertEqual(DisplayModePolicy.settle, 1.0)
        XCTAssertEqual(DisplayModePolicy.minInterval, 3.0)
        let p = DisplayModePolicy()
        XCTAssertFalse(p.h264Session)
        XCTAssertEqual(p.lastSizeChange, 0)
        XCTAssertEqual(p.lastModeSwitch, -100)
    }

    /// The 4112×2582 / 4096×2304 boundary, single display and per monitor.
    func testFitsCodec() {
        XCTAssertFalse(DisplayModePolicy.fitsCodec(Self.display(4112, 2582)))
        XCTAssertTrue(DisplayModePolicy.fitsCodec(Self.display(4096, 2304)))
        XCTAssertFalse(DisplayModePolicy.fitsCodec(Self.display(4096, 2305)))
        XCTAssertFalse(DisplayModePolicy.fitsCodec(Self.display(4098, 1000)))
        XCTAssertTrue(DisplayModePolicy.fitsCodec(Self.display(3024, 1890)))
        // per monitor: a 7680-wide desktop of two monitors inside the envelope fits
        XCTAssertTrue(DisplayModePolicy.fitsCodec(Self.layout([(3840, 2160), (3840, 2160)])))
        XCTAssertFalse(DisplayModePolicy.fitsCodec(Self.layout([(4112, 2582), (1920, 1080)])))
        XCTAssertFalse(DisplayModePolicy.fitsCodec(Self.layout([(7680, 2160)])))
        XCTAssertTrue(DisplayModePolicy.fitsCodec(Self.layout([])))
    }

    func testH264SessionBookkeeping() {
        var p = DisplayModePolicy()
        p.connectStarted(codecAllowsH264: true, layout: nil, display: Self.display(3024, 1890))
        XCTAssertTrue(p.h264Session)
        p.connectStarted(codecAllowsH264: true, layout: nil, display: Self.display(4112, 2582))
        XCTAssertFalse(p.h264Session)
        p.connectStarted(codecAllowsH264: false, layout: nil, display: Self.display(1920, 1080))
        XCTAssertFalse(p.h264Session)
        // a connect-time layout decides over the display
        p.connectStarted(codecAllowsH264: true, layout: Self.layout([(1920, 1080), (1920, 1080)]), display: Self.display(4112, 2582))
        XCTAssertTrue(p.h264Session)
        p.connectStarted(codecAllowsH264: true, layout: Self.layout([(4112, 2582)]), display: Self.display(1920, 1080))
        XCTAssertFalse(p.h264Session)
        // auto-reconnect: the planned layout (multi) or the requested display; missing → false
        p.autoReconnected(codecAllowsH264: true, multiActive: false, plannedLayout: nil, requestedDisplay: Self.display(1920, 1080))
        XCTAssertTrue(p.h264Session)
        p.autoReconnected(codecAllowsH264: true, multiActive: false, plannedLayout: Self.layout([(1920, 1080)]), requestedDisplay: nil)
        XCTAssertFalse(p.h264Session)
        p.autoReconnected(codecAllowsH264: true, multiActive: true, plannedLayout: Self.layout([(1920, 1080)]), requestedDisplay: nil)
        XCTAssertTrue(p.h264Session)
        p.autoReconnected(codecAllowsH264: true, multiActive: true, plannedLayout: nil, requestedDisplay: Self.display(1920, 1080))
        XCTAssertFalse(p.h264Session)
        p.autoReconnected(codecAllowsH264: false, multiActive: true, plannedLayout: Self.layout([(1920, 1080)]), requestedDisplay: nil)
        XCTAssertFalse(p.h264Session)
    }

    private func need(_ p: DisplayModePolicy, inside: Bool, policy: DisplaySettings.LargeDesktopPolicy = .nativeResolution,
                      allows: Bool = true, hevc: Bool = false, multi: Bool = false, now: Double) -> Double? {
        p.switchNeeded(inside: inside, largeDesktopPolicy: policy, codecAllowsH264: allows, hevcSession: hevc,
                       multiActive: multi, now: now)
    }

    func testSwitchNeededGates() {
        var p = DisplayModePolicy()
        p.connectStarted(codecAllowsH264: true, layout: nil, display: Self.display(1920, 1080)) // H.264 session
        XCTAssertNil(need(p, inside: false, policy: .preferH264, now: 100))
        XCTAssertNil(need(p, inside: false, allows: false, now: 100))
        XCTAssertNil(need(p, inside: false, hevc: true, now: 100))                 // HEVC single: live resize
        XCTAssertEqual(need(p, inside: false, hevc: true, multi: true, now: 100), 0) // HEVC multi: H.264 rule
        XCTAssertNil(need(p, inside: true, now: 100))                              // H.264 and inside: live
        XCTAssertEqual(need(p, inside: false, now: 100), 0)                        // leaving the envelope: now
    }

    /// minInterval after a switch; settle after the last size change for the way back in.
    func testTiming() {
        var p = DisplayModePolicy()
        p.connectStarted(codecAllowsH264: true, layout: nil, display: Self.display(1920, 1080))
        p.switched(now: 50)
        XCTAssertEqual(need(p, inside: false, now: 51), 2)        // 50 + 3 − 51
        XCTAssertEqual(need(p, inside: false, now: 53), 0)
        XCTAssertEqual(need(p, inside: false, now: 60), 0)
        // not an H.264 session: going back inside waits for both the interval and the settle time
        p.connectStarted(codecAllowsH264: true, layout: nil, display: Self.display(4112, 2582))
        XCTAssertNil(need(p, inside: false, now: 60))
        p.sizeChanged(now: 52.5)
        XCTAssertEqual(need(p, inside: true, now: 52.75), 0.75)   // interval 0.25 vs settle 0.75
        XCTAssertEqual(need(p, inside: true, now: 51), 2.5)       // interval 2 vs settle 53.5 − 51 = 2.5
        p.sizeChanged(now: 70)
        XCTAssertEqual(need(p, inside: true, now: 70.25), 0.75)
        XCTAssertEqual(need(p, inside: true, now: 72), 0)
        // fresh policy: lastModeSwitch −100, lastSizeChange 0
        var q = DisplayModePolicy()
        q.connectStarted(codecAllowsH264: true, layout: nil, display: Self.display(4112, 2582))
        XCTAssertEqual(need(q, inside: true, now: 0.5), 0.5)
        XCTAssertEqual(need(q, inside: true, now: 2), 0)
    }

    func testHEVCAskedOnlyPastTheFirstGuard() {
        let p = DisplayModePolicy()
        for policy in DisplaySettings.LargeDesktopPolicy.allCases {
            for allows in [false, true] {
                var asked = false
                _ = p.switchNeeded(inside: true, largeDesktopPolicy: policy, codecAllowsH264: allows,
                                   hevcSession: { asked = true; return false }(), multiActive: false, now: 0)
                XCTAssertEqual(asked, policy == .nativeResolution && allows)
            }
        }
    }
}
