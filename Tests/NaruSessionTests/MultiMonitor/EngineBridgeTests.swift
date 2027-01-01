import XCTest
@testable import NaruCore
@testable import NaruSession

/// MonitorEngineBridge: RemoteLayout -> engine monitors, report mapping, the live-layout heuristic
/// from the real Windows 11 host (multimon.md §6).
final class EngineBridgeTests: XCTestCase {
    func testRealArrangementToEngine() {
        let l = MultiMonitorLayout.compute(displays: real)
        let e = MonitorEngineBridge.engineMonitors(from: l)
        XCTAssertEqual(e.count, 3)
        XCTAssertTrue(e[0].isPrimary)
        XCTAssertEqual(e[0].rect, PixelRect(x: 0, y: 0, width: 4112, height: 2582))
        XCTAssertEqual(e.filter(\.isPrimary).count, 1)
        XCTAssertTrue(e.allSatisfy { $0.width % 2 == 0 && $0.desktopScale == 200 && $0.deviceScale == 180 })
        XCTAssertGreaterThan(e[0].physicalWidthMM, 0)
        // built-in below two externals side by side: an L/T shape -> not taken live by Windows
        XCTAssertFalse(MonitorEngineBridge.windowsTakesLive(e))
    }

    func testPrimaryFirstWhateverTheOrder() {
        let l = MultiMonitorLayout.compute(displays: real, options: LayoutOptions(primaryID: 5))
        let e = MonitorEngineBridge.engineMonitors(from: l)
        XCTAssertTrue(e[0].isPrimary)
        XCTAssertEqual(e[0].left, 0); XCTAssertEqual(e[0].top, 0)
    }

    func testReportMapping() {
        let l = MultiMonitorLayout.compute(displays: real)
        let sent = MonitorEngineBridge.engineMonitors(from: l)
        // what the engine reports when the server honoured it: same rectangles, origin = union
        let r = ServerMonitorLayout(desktopWidth: 7680, desktopHeight: 4742, originX: 0, originY: -2160,
                                    monitors: sent, source: .resetGraphics, verdict: .honoured, sent: sent,
                                    requestedCount: 3)
        XCTAssertTrue(r.matches(l))
        for m in l.monitors {
            let rep = r.reported(for: m)!
            XCTAssertEqual(r.framebufferRect(of: rep), l.framebufferRect(of: m))
        }
        // the server kept one monitor
        var single = r
        single.verdict = .single
        single.monitors = [EngineMonitor(left: 0, top: 0, width: 4112, height: 2582, isPrimary: true)]
        XCTAssertFalse(single.matches(l))
        XCTAssertNotNil(single.reported(for: l.primary!))
        XCTAssertNil(single.reported(for: l.monitors[1]))
    }

    func testWindowsLiveHeuristic() {
        func m(_ x: Int32, _ y: Int32, _ w: UInt32 = 1920, _ h: UInt32 = 1080, p: Bool = false) -> EngineMonitor {
            EngineMonitor(left: x, top: y, width: w, height: h, isPrimary: p)
        }
        // observed honoured live on Windows 11 26300
        XCTAssertTrue(MonitorEngineBridge.windowsTakesLive([m(0, 0, p: true), m(-1920, 0)]))
        XCTAssertTrue(MonitorEngineBridge.windowsTakesLive([m(0, 0, p: true), m(0, -1080)]))
        XCTAssertTrue(MonitorEngineBridge.windowsTakesLive([m(0, 0, p: true), m(-1280, 0, 1280, 1024), m(1920, 0, 1600, 900)]))
        XCTAssertTrue(MonitorEngineBridge.windowsTakesLive([m(0, 0, 2560, 1440, p: true), m(2560, 0, 2560, 1440), m(5120, 0, 2560, 1440)]))
        XCTAssertTrue(MonitorEngineBridge.windowsTakesLive([m(0, 0, p: true), m(0, 1080), m(0, 2160)]))
        // observed ignored live (honoured only at connect)
        XCTAssertFalse(MonitorEngineBridge.windowsTakesLive([m(0, 0, 2560, 1600, p: true), m(-1920, 0), m(0, -1080)]))
        XCTAssertFalse(MonitorEngineBridge.windowsTakesLive([m(0, 0, p: true), m(1920, 0), m(0, 1080)]))
        XCTAssertFalse(MonitorEngineBridge.windowsTakesLive([m(0, 0, p: true), m(1920, 0), m(0, 1080), m(1920, 1080)]))
    }
}
