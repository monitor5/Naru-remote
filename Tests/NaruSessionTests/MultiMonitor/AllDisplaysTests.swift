import XCTest
@testable import NaruCore
@testable import NaruSession

// "All displays" (MonitorMode.all): one full-screen remote monitor per connected display,
// hot-plug follows the hardware; .multi keeps using only displays with an entry.

private func allSettings(notch: Bool = false) -> DisplaySettings {
    var s = DisplaySettings()
    s.monitorMode = .all
    s.useNotchArea = notch
    return s
}

/// The built-in panelDisplay of the test desk, marked built-in but not main (main = MSI) so the
/// "built-in if ambiguous" rule is distinguishable from "main display".
private var panelDisplay: LocalDisplay { var d = builtIn; d.isBuiltIn = true; d.isMain = false; return d }
private var msiMain: LocalDisplay { var d = msi; d.isMain = true; return d }

final class AllDisplaysTests: XCTestCase {
    private func primaryDisplay(_ p: MonitorPlan) -> UInt32? {
        guard let id = p.layout().primary?.displayID else { return nil }
        return p.slot(for: id)?.display.displayID
    }

    func testOneDisplay() {
        let p = MonitorPlan.make(settings: allSettings(), displays: [panelDisplay])
        XCTAssertEqual(p.slots.count, 1)
        XCTAssertEqual(p.slots[0].form, .fullScreen)
        XCTAssertEqual(primaryDisplay(p), 1)
        XCTAssertTrue(p.notes.isEmpty)
        // notch honoured: below the housing by default, the whole panelDisplay with the option
        let off = p.layout().monitors[0].rect
        let on = MonitorPlan.make(settings: allSettings(notch: true), displays: [panelDisplay]).layout().monitors[0].rect
        XCTAssertEqual(off.height, Int((1329 - 38) * 2))
        XCTAssertEqual(on.height, 1329 * 2)
        XCTAssertEqual(off.width, on.width)
    }

    func testTwoDisplaysPrimaryFollowsSessionWindow() {
        let displays = [panelDisplay, msiMain]
        let onPanel = MonitorPlan.make(settings: allSettings(), displays: displays, primaryDisplayUUID: panelDisplay.uuid)
        XCTAssertEqual(onPanel.slots.count, 2)
        XCTAssertTrue(onPanel.slots.allSatisfy { $0.form == .fullScreen && $0.column == 0 })
        XCTAssertEqual(primaryDisplay(onPanel), 1)
        let onMSI = MonitorPlan.make(settings: allSettings(), displays: displays, primaryDisplayUUID: msi.uuid)
        XCTAssertEqual(primaryDisplay(onMSI), 5)
        // unknown window display → the built-in, even though the MSI is the main display
        let unknown = MonitorPlan.make(settings: allSettings(), displays: displays, primaryDisplayUUID: nil)
        XCTAssertEqual(primaryDisplay(unknown), 1)
        // no built-in at all → the main display
        let noPanel = MonitorPlan.make(settings: allSettings(), displays: [lg, msiMain], primaryDisplayUUID: "gone")
        XCTAssertEqual(primaryDisplay(noPanel), 5)
        for plan in [onPanel, onMSI, unknown, noPanel] { assertValid(plan.layout()) }
    }

    func testThreeDisplaysEqualsTheArrangement() {
        var b = panelDisplay; b.isMain = true
        let displays = [b, lg, msi]
        let p = MonitorPlan.make(settings: allSettings(), displays: displays, primaryDisplayUUID: b.uuid)
        XCTAssertEqual(p.slots.count, 3)
        let l = p.layout()
        assertValid(l)
        // exactly the multi layout with every display full screen
        let multi = MonitorPlan.make(settings: settings([entry(b, primary: true), entry(lg), entry(msi)]), displays: displays)
        XCTAssertEqual(l.monitors.map(\.rect).sorted { ($0.x, $0.y) < ($1.x, $1.y) },
                       multi.layout().monitors.map(\.rect).sorted { ($0.x, $0.y) < ($1.x, $1.y) })
        XCTAssertEqual(Set(p.slots.map(\.display.displayID)), [1, 3, 5])
    }

    func testHotPlugSequence() {
        let steps: [[LocalDisplay]] = [[panelDisplay], [panelDisplay, msiMain], [panelDisplay, lg, msiMain], [panelDisplay, lg], [panelDisplay], [panelDisplay, msiMain]]
        let expected = [1, 2, 3, 2, 1, 2]
        var idOfDisplay: [UInt32: UUID] = [:]
        for (i, displays) in steps.enumerated() {
            let p = MonitorPlan.make(settings: allSettings(), displays: displays, primaryDisplayUUID: panelDisplay.uuid)
            XCTAssertEqual(p.slots.count, expected[i], "step \(i)")
            XCTAssertEqual(Set(p.slots.map(\.display.displayID)), Set(displays.map(\.id)), "step \(i): every display, nothing else")
            XCTAssertEqual(primaryDisplay(p), 1, "step \(i): primary stays on the session window's display")
            assertValid(p.layout())
            // a display keeps its entry id (= its view key in the session) across re-plans
            for s in p.slots {
                if let old = idOfDisplay[s.display.displayID] { XCTAssertEqual(old, s.entryID, "step \(i)") }
                idOfDisplay[s.display.displayID] = s.entryID
            }
        }
    }

    func testPrimaryDisplayUnpluggedAndBack() {
        let gone = MonitorPlan.make(settings: allSettings(), displays: [panelDisplay, lg], primaryDisplayUUID: msi.uuid)
        XCTAssertEqual(primaryDisplay(gone), 1, "built-in takes over")
        let back = MonitorPlan.make(settings: allSettings(), displays: [panelDisplay, lg, msiMain], primaryDisplayUUID: msi.uuid)
        XCTAssertEqual(primaryDisplay(back), 5)
    }

    func testProfileEntriesAreIgnoredInAllMode() {
        var s = allSettings()
        s.monitors = [entry(lg, .window, columns: 1, primary: true, w: 800, h: 600), entry(msi, columns: 3)]
        let p = MonitorPlan.make(settings: s, displays: [panelDisplay, lg, msiMain], primaryDisplayUUID: panelDisplay.uuid)
        XCTAssertEqual(p.slots.count, 3)
        XCTAssertTrue(p.slots.allSatisfy { $0.form == .fullScreen && $0.column == 0 })
        XCTAssertEqual(primaryDisplay(p), 1)
    }

    func testMultiDoesNotAutoAddDisplays() {
        let s = settings([entry(panelDisplay, primary: true), entry(msi)])
        let before = MonitorPlan.make(settings: s, displays: [panelDisplay, msiMain])
        let after = MonitorPlan.make(settings: s, displays: [panelDisplay, lg, msiMain])
        XCTAssertEqual(before.slots.count, 2)
        XCTAssertEqual(after.slots.count, 2)
        XCTAssertFalse(after.slots.contains { $0.display.displayID == lg.id })
        XCTAssertEqual(before.layout(), after.layout())
    }

    func testWindowsOverride() {
        let p = MonitorPlan.make(settings: allSettings(), displays: [panelDisplay, msiMain], primaryDisplayUUID: panelDisplay.uuid,
                                 allDisplaysForm: .window)
        XCTAssertEqual(p.slots.count, 2)
        XCTAssertTrue(p.slots.allSatisfy { $0.form == .window })
        // windows of two thirds of each display (the default window size)
        XCTAssertEqual(p.slots.first { $0.display.displayID == 5 }?.display.contentWidth, 1280)
        assertValid(p.layout())
    }

    func testStableIDs() {
        XCTAssertEqual(MonitorPlan.stableID(forDisplay: msi.uuid).uuidString, msi.uuid)
        XCTAssertEqual(MonitorPlan.stableID(forDisplay: "display-7"), MonitorPlan.stableID(forDisplay: "display-7"))
        XCTAssertNotEqual(MonitorPlan.stableID(forDisplay: "display-7"), MonitorPlan.stableID(forDisplay: "display-8"))
    }

    func testModelAllMode() throws {
        var d = DisplaySettings()
        d.monitorMode = .all
        XCTAssertTrue(d.usesMultipleMonitors, "no entries needed")
        d.sizing = .fixed
        XCTAssertFalse(d.usesMultipleMonitors)
        d.sizing = .followWindow
        let back = try JSONDecoder().decode(DisplaySettings.self, from: JSONEncoder().encode(d))
        XCTAssertEqual(back.monitorMode, .all)
        let old = try JSONDecoder().decode(DisplaySettings.self, from: Data(#"{"monitorMode":"multi"}"#.utf8))
        XCTAssertEqual(old.monitorMode, .multi)
        XCTAssertFalse(old.usesMultipleMonitors)
        let unknown = try JSONDecoder().decode(DisplaySettings.self, from: Data(#"{"monitorMode":"everything"}"#.utf8))
        XCTAssertEqual(unknown.monitorMode, .single)
    }
}

/// Devices & Audio → "Uncompressed audio" (audio.md: `format:1` = PCM only).
final class AudioArgumentsTests: XCTestCase {
    private func args(_ change: (inout ConnectionProfile) -> Void) -> [String] {
        var p = ConnectionProfile(name: "t", host: "h")
        change(&p)
        return ConnectionArguments.build(for: p)
    }

    func testDefaultIsCompressedNegotiation() throws {
        let a = args { $0.redirection.microphone = true }
        XCTAssertTrue(a.contains("/sound:sys:mac"))
        XCTAssertTrue(a.contains("/microphone:sys:mac"))
        XCTAssertFalse(a.contains { $0.contains("format:") })
        let decoded = try JSONDecoder().decode(RedirectionSettings.self, from: Data("{}".utf8))
        XCTAssertFalse(decoded.uncompressedAudio)
        let junk = try JSONDecoder().decode(RedirectionSettings.self, from: Data(#"{"uncompressedAudio":"yes"}"#.utf8))
        XCTAssertFalse(junk.uncompressedAudio, "an unreadable value falls back to off, the profile still loads")
    }

    func testUncompressed() throws {
        let a = args { $0.redirection.uncompressedAudio = true; $0.redirection.microphone = true }
        XCTAssertTrue(a.contains("/sound:sys:mac,format:1"))
        XCTAssertTrue(a.contains("/microphone:sys:mac,format:1"))
        XCTAssertFalse(a.contains("/sound:sys:mac"))
        XCTAssertEqual(a.filter { $0.hasPrefix("/audio-mode:") }, ["/audio-mode:redirect"])
        let noMic = args { $0.redirection.uncompressedAudio = true }
        XCTAssertFalse(noMic.contains { $0.hasPrefix("/microphone") })
        let remote = args { $0.redirection.uncompressedAudio = true; $0.redirection.audioOutput = .remote }
        XCTAssertFalse(remote.contains { $0.hasPrefix("/sound") })
        XCTAssertTrue(remote.contains("/audio-mode:server"))
        var r = RedirectionSettings(); r.uncompressedAudio = true
        XCTAssertTrue(try JSONDecoder().decode(RedirectionSettings.self, from: JSONEncoder().encode(r)).uncompressedAudio)
    }
}
