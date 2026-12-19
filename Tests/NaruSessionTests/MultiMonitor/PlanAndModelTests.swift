import XCTest
@testable import NaruCore
@testable import NaruSession

func entry(_ d: LocalDisplay, _ form: MonitorEntry.Form = .fullScreen, columns: Int = 1, primary: Bool = false,
           w: Double? = nil, h: Double? = nil) -> MonitorEntry {
    MonitorEntry(displayUUID: d.uuid, displayName: d.name, form: form, columns: columns, windowWidth: w, windowHeight: h, isPrimary: primary)
}

func settings(_ entries: [MonitorEntry], notch: Bool = false) -> DisplaySettings {
    var s = DisplaySettings()
    s.monitorMode = .multi
    s.monitors = entries
    s.useNotchArea = notch
    return s
}

final class PlanTests: XCTestCase {
    func testAllFullScreenEqualsDisplayLayout() {
        let plan = MonitorPlan.make(settings: settings([entry(builtIn, primary: true), entry(lg), entry(msi)]), displays: real)
        XCTAssertTrue(plan.notes.isEmpty)
        let l = plan.layout()
        assertValid(l)
        XCTAssertEqual(l.monitors.map(\.rect), MultiMonitorLayout.compute(displays: real).monitors.map(\.rect))
        XCTAssertEqual(plan.slot(for: l.primary!.displayID)?.display.displayID, 1)
    }

    func testSplitFourKIntoTwoColumns() {
        // MSI as two side-by-side remote monitors + built-in full screen
        let plan = MonitorPlan.make(settings: settings([entry(builtIn, primary: true), entry(msi, columns: 2)]), displays: [builtIn, msi])
        let l = plan.layout()
        print("split:", l.monitors)
        assertValid(l)
        XCTAssertEqual(l.monitors.count, 3)
        let cols = l.monitors.filter { plan.slot(for: $0.displayID)?.display.displayID == 5 }.map(\.rect).sorted { $0.x < $1.x }
        XCTAssertEqual(cols, [PixelRect(x: 3840, y: -2160, width: 1920, height: 2160), PixelRect(x: 5760, y: -2160, width: 1920, height: 2160)])
        XCTAssertEqual(l.monitors.first { $0.rect.x == 3840 }!.physicalWidthMM, 299)
    }

    func testWindowedMonitorsUseContentSize() {
        let st = settings([entry(builtIn, .window, primary: true, w: 1200, h: 800), entry(msi, .window)])
        let plan = MonitorPlan.make(settings: st, displays: [builtIn, msi], windowSizes: [:])
        let l = plan.layout()
        print("windows:", l.monitors)
        assertValid(l)
        XCTAssertEqual(l.monitors[0].rect.width, 2400)
        XCTAssertEqual(l.monitors[0].rect.height, 1600)
        XCTAssertEqual(l.monitors[1].rect.width, 2560)  // 2/3 of 1920 pt at 2x
        XCTAssertEqual(l.monitors[1].rect.height, 1440)
        // a live resize of the first window changes only that monitor's size
        let resized = MonitorPlan.make(settings: st, displays: [builtIn, msi],
                                       windowSizes: [plan.slots[0].entryID: (1000, 700)]).layout()
        XCTAssertEqual(resized.monitors[0].rect.width, 2000)
        XCTAssertEqual(resized.monitors[1].rect.size, l.monitors[1].rect.size)
        assertValid(resized)
    }

    func testMixedFullAndWindow() {
        let plan = MonitorPlan.make(settings: settings([entry(builtIn, .window, w: 1400, h: 900), entry(lg, primary: true), entry(msi)]), displays: real)
        let l = plan.layout()
        assertValid(l)
        XCTAssertEqual(l.monitors.count, 3)
        XCTAssertEqual(l.primary!.rect, PixelRect(x: 0, y: 0, width: 3840, height: 2160))
    }

    func testAbsentDisplays() {
        // saved on the 3-display desk, opened with only the built-in + MSI
        let s = settings([entry(builtIn, .window, w: 1000, h: 700), entry(lg, primary: true), entry(msi), entry(lg, .window)])
        let plan = MonitorPlan.make(settings: s, displays: [builtIn, msi])
        XCTAssertTrue(plan.notes.contains(.displayAbsentSkipped(entry: s.monitors[1].id, name: "27USD35")))
        XCTAssertTrue(plan.notes.contains(.displayAbsentMovedToMain(entry: s.monitors[3].id, name: "27USD35")))
        XCTAssertTrue(plan.notes.contains(.primaryReassigned))
        let l = plan.layout()
        assertValid(l)
        XCTAssertEqual(l.monitors.count, 3) // built-in window, MSI full, the LG window moved to the built-in
        XCTAssertEqual(plan.slot(for: l.primary!.displayID)?.display.displayID, 1) // main display's entry
        // nothing usable
        let none = MonitorPlan.make(settings: settings([entry(lg)]), displays: [builtIn])
        XCTAssertTrue(none.slots.isEmpty)
        XCTAssertEqual(none.notes.last, .nothingUsable)
    }

    func testConflicts() {
        let s = settings([entry(msi), entry(msi, columns: 2), entry(msi, .window), entry(builtIn, primary: true), entry(builtIn, primary: true)])
        let plan = MonitorPlan.make(settings: s, displays: [builtIn, msi])
        XCTAssertEqual(plan.slots.count, 2)
        XCTAssertEqual(plan.notes.filter { if case .conflictingEntrySkipped = $0 { return true } else { return false } }.count, 3)
        assertValid(plan.layout())
    }

    func testNotchAreaOption() {
        let off = MonitorPlan.make(settings: settings([entry(builtIn, primary: true)]), displays: [builtIn]).layout()
        let on = MonitorPlan.make(settings: settings([entry(builtIn, primary: true)], notch: true), displays: [builtIn]).layout()
        XCTAssertEqual(off.primary!.rect.height, 2582)
        XCTAssertEqual(on.primary!.rect.height, 2658)
        // windows never use the band
        let w = MonitorPlan.make(settings: settings([entry(builtIn, .window, primary: true, w: 2056, h: 1329)], notch: true), displays: [builtIn]).layout()
        XCTAssertEqual(w.primary!.rect.height, 2658) // content size as asked (the window itself sits below the menu bar)
    }
}

final class ModelTests: XCTestCase {
    func testOldProfilesDecodeWithDefaults() throws {
        let json = #"{"sizing":"followWindow","fixedWidth":1920,"fixedHeight":1080,"startFullScreen":false}"#
        let d = try JSONDecoder().decode(DisplaySettings.self, from: Data(json.utf8))
        XCTAssertEqual(d.monitorMode, .single)
        XCTAssertEqual(d.monitors, [])
        XCTAssertFalse(d.useNotchArea)
        XCTAssertFalse(d.usesMultipleMonitors)
    }

    func testRoundTripAndTolerance() throws {
        var d = settings([entry(builtIn, .window, primary: true, w: 1200, h: 800), entry(msi, columns: 2)], notch: true)
        d.remoteScalePercent = 150
        let back = try JSONDecoder().decode(DisplaySettings.self, from: JSONEncoder().encode(d))
        XCTAssertEqual(back, d)
        XCTAssertTrue(back.usesMultipleMonitors)
        // unknown mode/form, bad columns, an unreadable entry: the rest survives
        let json = #"{"monitorMode":"hologram","useNotchArea":true,"monitors":[{"displayUUID":"A","form":"floating","columns":9},{"form":"window"},{"displayUUID":"B","form":"window","windowWidth":800,"windowHeight":600,"isPrimary":true}]}"#
        let f = try JSONDecoder().decode(DisplaySettings.self, from: Data(json.utf8))
        XCTAssertEqual(f.monitorMode, .single)
        XCTAssertTrue(f.useNotchArea)
        XCTAssertEqual(f.monitors.count, 2)
        XCTAssertEqual(f.monitors[0].form, .fullScreen)
        XCTAssertEqual(f.monitors[0].columns, 3)
        XCTAssertEqual(f.monitors[1].windowWidth, 800)
        XCTAssertTrue(f.monitors[1].isPrimary)
    }

    func testFixedSizingDisablesMultiMonitor() {
        var d = settings([entry(builtIn)])
        XCTAssertTrue(d.usesMultipleMonitors)
        d.sizing = .fixed
        XCTAssertFalse(d.usesMultipleMonitors)
        d.sizing = .followWindow
        d.monitors = []
        XCTAssertFalse(d.usesMultipleMonitors)
    }
}

extension PixelRect { var size: [Int] { [width, height] } }
