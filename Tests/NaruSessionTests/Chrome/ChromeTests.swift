import XCTest
@testable import NaruSession

final class EdgeRevealTests: XCTestCase {
    let screen = CGRect(x: 0, y: 0, width: 2056, height: 1329)

    func testHotZone() {
        let z = EdgeRevealDetector.hotZone(screenFrame: screen)
        XCTAssertEqual(z.width, 720 * 1, accuracy: 0.01)          // 40 % of 2056 = 822 → capped at 720
        XCTAssertEqual(z.midX, 1028, accuracy: 0.01)
        XCTAssertEqual(z.maxY, 1329)
        let small = EdgeRevealDetector.hotZone(screenFrame: CGRect(x: 0, y: 0, width: 640, height: 480))
        XCTAssertEqual(small.width, 320)
        let msi = EdgeRevealDetector.hotZone(screenFrame: CGRect(x: -1920, y: 249, width: 1920, height: 1080))
        XCTAssertEqual(msi.midX, -960)
        XCTAssertEqual(msi.width, 720)
    }

    func testDwellReveals() {
        var d = EdgeRevealDetector()
        let top = CGPoint(x: 1028, y: 1329)
        XCTAssertNil(d.update(time: 0, pointer: top, screenFrame: screen, overBar: false))
        XCTAssertNil(d.update(time: 0.3, pointer: top, screenFrame: screen, overBar: false))
        XCTAssertEqual(d.update(time: 0.46, pointer: top, screenFrame: screen, overBar: false), .reveal)
    }

    /// Throwing the pointer to the top edge and clicking a remote title bar within ~0.3 s does
    /// not reveal the bar; neither do the corners (caption buttons) however long.
    func testThrowAndClickAndCornersDoNotReveal() {
        var d = EdgeRevealDetector()
        XCTAssertNil(d.update(time: 0, pointer: CGPoint(x: 1000, y: 1329), screenFrame: screen, overBar: false))
        XCTAssertNil(d.update(time: 0.3, pointer: CGPoint(x: 1000, y: 1329), screenFrame: screen, overBar: false))
        XCTAssertNil(d.update(time: 0.35, pointer: CGPoint(x: 1000, y: 1300), screenFrame: screen, overBar: false)) // moved down
        XCTAssertNil(d.update(time: 0.9, pointer: CGPoint(x: 1000, y: 1329), screenFrame: screen, overBar: false)) // dwell restarts
        XCTAssertFalse(d.revealed)
        for t in stride(from: 0.0, to: 3.0, by: 0.1) {
            XCTAssertNil(d.update(time: 10 + t, pointer: CGPoint(x: 2050, y: 1329), screenFrame: screen, overBar: false))
            XCTAssertNil(d.update(time: 20 + t, pointer: CGPoint(x: 10, y: 1329), screenFrame: screen, overBar: false))
        }
        // 3 pt below the edge never counts (the pointer is not pressed against it)
        XCTAssertNil(d.update(time: 30, pointer: CGPoint(x: 1028, y: 1326), screenFrame: screen, overBar: false))
        XCTAssertNil(d.update(time: 31, pointer: CGPoint(x: 1028, y: 1326), screenFrame: screen, overBar: false))
    }

    func testPushRevealsQuickly() {
        var d = EdgeRevealDetector()
        let top = CGPoint(x: 1028, y: 1329)
        XCTAssertNil(d.update(time: 0, pointer: top, screenFrame: screen, upwardDelta: 10, overBar: false))
        XCTAssertEqual(d.update(time: 0.1, pointer: top, screenFrame: screen, upwardDelta: 16, overBar: false), .reveal)
    }

    func testHideAfterLeavingUnlessPinnedOrHeld() {
        var d = EdgeRevealDetector()
        _ = d.forceReveal()
        let away = CGPoint(x: 500, y: 500)
        XCTAssertNil(d.update(time: 0, pointer: away, screenFrame: screen, overBar: false))
        XCTAssertNil(d.update(time: 0.5, pointer: away, screenFrame: screen, overBar: false))
        XCTAssertEqual(d.update(time: 0.81, pointer: away, screenFrame: screen, overBar: false), .hide)
        _ = d.forceReveal()
        d.pinned = true
        XCTAssertNil(d.update(time: 5, pointer: away, screenFrame: screen, overBar: false))
        XCTAssertNil(d.update(time: 9, pointer: away, screenFrame: screen, overBar: false))
        d.pinned = false
        XCTAssertNil(d.update(time: 10, pointer: away, screenFrame: screen, overBar: false, holdOpen: true)) // not connected / menu open
        XCTAssertNil(d.update(time: 20, pointer: away, screenFrame: screen, overBar: false, holdOpen: true))
        XCTAssertNil(d.update(time: 21, pointer: away, screenFrame: screen, overBar: true))
        XCTAssertNil(d.update(time: 21.5, pointer: away, screenFrame: screen, overBar: false))
        XCTAssertEqual(d.update(time: 22.4, pointer: away, screenFrame: screen, overBar: false), .hide)
    }
}

final class ShortcutTests: XCTestCase {
    func testShortcutsUniqueAndFreeOfSystemOnes() {
        let codes = ChromeAction.allCases.compactMap(\.keyCode)
        XCTAssertEqual(codes.count, Set(codes).count)
        XCTAssertTrue(Set(codes).isDisjoint(with: SystemControlOptionCommandShortcuts.keyCodes))
        // today's escape hatches stay (F W L I R) and the new ones are added (D M Esc)
        XCTAssertTrue(ChromeAction.escapeHatchKeyCodes.isSuperset(of: [3, 13, 37, 34, 15]))
        XCTAssertEqual(ChromeAction.escapeHatchKeyCodes.subtracting([3, 13, 37, 34, 15]), [2, 46, 53])
        XCTAssertEqual(ChromeAction.forShortcut(keyCode: 53), .releaseKeyboard)
        XCTAssertEqual(ChromeAction.forShortcut(keyCode: 3), .toggleFullScreen)
        XCTAssertNil(ChromeAction.forShortcut(keyCode: 0))
    }

    func testQualityGrade() {
        XCTAssertEqual(LinkGrade.grade(rttMs: nil, bandwidthKbps: nil, fps: nil, decodeMs: nil), .unknown)
        XCTAssertEqual(LinkGrade.grade(rttMs: 12, bandwidthKbps: 90_000, fps: 60, decodeMs: 2), .good)
        XCTAssertEqual(LinkGrade.grade(rttMs: 95, bandwidthKbps: 0, fps: 30, decodeMs: 4), .fair)
        XCTAssertEqual(LinkGrade.grade(rttMs: 20, bandwidthKbps: 6_000, fps: 30, decodeMs: 4), .poor)
        XCTAssertEqual(LinkGrade.grade(rttMs: 20, bandwidthKbps: 0, fps: 40, decodeMs: 20), .poor)
    }

    func testRecovery() {
        let now: [(uuid: String, id: UInt32, isMain: Bool)] = [("BUILTIN", 1, true), ("MSI", 5, false)]
        XCTAssertEqual(FullScreenRecovery.decide(windowDisplayUUID: "MSI", connected: now), .stay)
        XCTAssertEqual(FullScreenRecovery.decide(windowDisplayUUID: "LG", connected: now), .leaveFullScreen(onDisplay: 1))
        XCTAssertEqual(FullScreenRecovery.decide(windowDisplayUUID: "LG", connected: []), .wait)
    }

    @MainActor func testPreferences() {
        let suite = "naru.chrome.tests.\(getpid())"
        let d = UserDefaults(suiteName: suite)!
        let p = ChromePreferences(defaults: d)
        XCTAssertEqual(p.barPosition, .top)
        XCTAssertTrue(p.takeHint()); XCTAssertTrue(p.takeHint()); XCTAssertTrue(p.takeHint())
        XCTAssertFalse(p.takeHint(), "shown the first three times only")
        let q = ChromePreferences(defaults: UserDefaults(suiteName: suite + ".b")!)
        q.suppressHint()
        XCTAssertFalse(q.takeHint())
        p.barPosition = .hidden
        XCTAssertEqual(p.barPosition, .hidden)
        UserDefaults.standard.removePersistentDomain(forName: suite)
        UserDefaults.standard.removePersistentDomain(forName: suite + ".b")
    }

    func testKoreanTableComplete() {
        // every key used with tr() has a Korean entry
        let keys = ["chrome.leaveFullScreen", "chrome.enterFullScreen", "chrome.minimize", "chrome.displays", "chrome.useAllDisplays",
                    "chrome.useOneWindow", "chrome.library", "chrome.hud", "chrome.disconnect", "chrome.more", "chrome.reconnect",
                    "chrome.ctrlAltDel", "chrome.notchArea", "chrome.captureShortcuts", "chrome.releaseKeyboard", "chrome.pin",
                    "chrome.unpin", "chrome.barHidden", "chrome.shortcuts", "chrome.quality.good", "chrome.quality.fair",
                    "chrome.quality.poor", "chrome.quality.unknown", "chrome.hint", "chrome.hint.dismiss",
                    "chrome.state.connecting", "chrome.state.reconnecting", "chrome.state.disconnected",
                    "chrome.hevcSetup", "chrome.remotePCOptimization"]
        for k in keys { XCTAssertNotNil(ChromeL10n.korean[k], k) }
        XCTAssertEqual(Set(keys), Set(ChromeL10n.korean.keys))
    }
}
