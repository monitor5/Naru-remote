import AppKit
import XCTest
@testable import NaruCore
@testable import NaruSession

@MainActor
final class ObserverTests: XCTestCase {
    func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// A notification storm with unchanged geometry (EDR headroom changes) never reports and
    /// reads the geometry at most once per interval.
    func testStormWithoutGeometryChange() {
        let center = NotificationCenter()
        var current = real
        let obs = DisplayArrangementObserver(interval: 0.1, source: { current }, center: center)
        var reports: [[LocalDisplay]] = []
        obs.onChange = { reports.append($0) }
        obs.start()
        let end = Date().addingTimeInterval(1.0)
        var posted = 0
        while Date() < end {
            for _ in 0..<50 { center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil); posted += 1 }
            spin(0.01)
        }
        spin(0.3)
        print("storm: posted \(posted), reads \(obs.readCount)")
        XCTAssertEqual(obs.notificationCount, posted)
        XCTAssertTrue(reports.isEmpty)
        XCTAssertLessThanOrEqual(obs.readCount, 13) // ~1 s / 0.1 s, plus slack
        _ = current
        current = real
    }

    /// A real change is reported once, after it settled, with the new arrangement.
    func testChangeReportedOnceAfterSettling() {
        let center = NotificationCenter()
        var current = real
        let obs = DisplayArrangementObserver(interval: 0.1, source: { current }, center: center)
        var reports: [[LocalDisplay]] = []
        obs.onChange = { reports.append($0) }
        obs.start()
        // display unplugged, macOS rearranges in two steps
        current = [builtIn, msi]
        center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        spin(0.05)
        var moved = msi
        moved.frame = MMRect(x: -1920, y: 249, width: 1920, height: 1080)
        current = [builtIn, moved]
        center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        for _ in 0..<20 { center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil) }
        spin(0.6)
        XCTAssertEqual(reports.count, 1)
        XCTAssertEqual(reports.first, [builtIn, moved])
        XCTAssertEqual(obs.displays, [builtIn, moved])
        // back and forth within one interval: nothing reported
        current = real
        center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        spin(0.05)
        current = [builtIn, moved]
        spin(0.5)
        XCTAssertEqual(reports.count, 1)
        obs.stop()
        current = real
        center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        spin(0.4)
        XCTAssertEqual(reports.count, 1, "stopped observers stay quiet")
    }

    /// The real NSScreen arrangement can be read and laid out (whatever is connected now).
    func testRealScreens() {
        let displays = DisplayArrangement.current()
        XCTAssertFalse(displays.isEmpty)
        for d in displays { XCTAssertFalse(d.uuid.isEmpty); XCTAssertGreaterThan(d.backingScale, 0) }
        let layout = MultiMonitorLayout.compute(displays: displays)
        print("NSScreen now:", displays.map { "\($0.name) \($0.frame) @\($0.backingScale)x inset \($0.topInset)" })
        print("layout now:", layout.monitors, layout.bounds)
        assertValid(layout)
    }
}


@MainActor
final class SettledDetectorTests: XCTestCase {
    func spin(_ s: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    func testHoldsDuringConfigurationThenReports() {
        var v = 1
        let d = SettledChangeDetector(interval: 0.05, maxHold: 2, read: { v })
        var got: [Int] = []
        d.onChange = { got.append($0) }
        d.beginConfiguration()
        v = 2                   // half-way through a reconfiguration
        spin(0.3)
        XCTAssertEqual(got, [], "no read while configuring")
        XCTAssertEqual(d.readCount, 0)
        v = 3
        d.endConfiguration()
        spin(0.3)
        XCTAssertEqual(got, [3])
        XCTAssertEqual(d.value, 3)
    }

    func testMaxHoldWithoutEnd() {
        var v = 1
        let d = SettledChangeDetector(interval: 0.05, maxHold: 0.2, read: { v })
        var got: [Int] = []
        d.onChange = { got.append($0) }
        d.beginConfiguration()
        v = 5
        spin(0.6)
        XCTAssertEqual(got, [5], "a lost end flag does not block forever")
    }

    func testManualRefreshIsImmediate() {
        var v = 1
        let d = SettledChangeDetector(interval: 10, read: { v })
        var got: [Int] = []
        d.onChange = { got.append($0) }
        v = 7
        XCTAssertTrue(d.refreshNow())
        XCTAssertEqual(got, [7])
        XCTAssertFalse(d.refreshNow())
    }

    /// The display "unplugged" case: the observer's list follows a changed hardware list
    /// (injected), and the real CG reconfiguration callback can be registered (read-only).
    func testUnplugSimulatedAndRealRegistration() {
        var current = real
        let obs = DisplayArrangementObserver(interval: 0.05, source: { current }, center: NotificationCenter(), useCoreGraphics: true)
        var reports: [[LocalDisplay]] = []
        obs.onChange = { reports.append($0) }
        obs.start()
        XCTAssertEqual(obs.displays.map(\.name), ["Built-in", "27USD35", "MSI MP273U"])
        current = [builtIn, msi] // 27USD35 unplugged; no notification at all (lost/early) …
        XCTAssertTrue(obs.refreshNow()) // … the manual refresh still picks it up
        XCTAssertEqual(obs.displays.map(\.name), ["Built-in", "MSI MP273U"])
        XCTAssertEqual(reports.count, 1)
        obs.stop()
        // live hardware: what macOS reports right now
        let live = DisplayArrangement.current()
        print("live displays now:", live.map(\.name))
        XCTAssertEqual(live.map(\.id), NSScreen.screens.compactMap { DisplayArrangement.displayID(of: $0) })
    }
}
