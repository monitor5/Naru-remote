import XCTest
@testable import HostSetupCore

@MainActor
final class InjectorTests: XCTestCase {
    var clock: VirtualClock!
    var target: RecordingTarget!
    var latch: InjectionLatch!
    var injector: RunDialogInjector!
    var outcome: RunDialogInjector.Outcome?

    override func setUp() async throws {
        await MainActor.run {
            clock = VirtualClock()
            target = RecordingTarget(clock: clock)
            latch = InjectionLatch()
            injector = RunDialogInjector(target: target, clock: clock, latch: latch)
            outcome = nil
        }
    }

    func start(_ line: String, elevated: Bool = false) {
        injector.run(line: line, elevated: elevated) { [unowned self] in self.outcome = $0 }
    }

    let readLine = #"cmd /c type \\tsclient\NaruSetup\q.ps1 | powershell -NoProfile -Command - > \\tsclient\NaruSetup\q.out 2>&1"#

    func testReadLineExactSequenceAndTiming() {
        let t0 = clock.now
        start(readLine)
        clock.advance(10)
        XCTAssertEqual(outcome, .sent(elevated: false))
        XCTAssertEqual(target.events, winR + unicodeEvents(readLine) + [k(HostKeyCode.enter, true), k(HostKeyCode.enter, false)])
        XCTAssertEqual(RunLineScript.typedText(target.events), readLine)
        // released the user's held keys before the first event
        XCTAssertEqual(target.releaseCalls, [t0])
        // Win+R: 40 ms between events
        let times = target.log.map(\.t)
        XCTAssertEqual(times[1] - times[0], 0.04, accuracy: 1e-9)
        XCTAssertEqual(times[3] - times[2], 0.04, accuracy: 1e-9)
        // first character 1.5 s after Win up
        XCTAssertEqual(times[4] - times[3], 1.5, accuracy: 1e-9)
        // 12 ms per character
        XCTAssertEqual(times[6] - times[4], 0.012, accuracy: 1e-9)
        // Enter after the last character
        let enterAt = target.log.firstIndex { $0.e == k(HostKeyCode.enter, true) }!
        XCTAssertGreaterThan(target.log[enterAt].t, target.log[enterAt - 1].t)
        XCTAssertTrue(latch.isOpen)
        XCTAssertFalse(injector.isRunning)
    }

    func testElevatedUsesCtrlShiftEnterAndClosesLatch() {
        let line = #"cmd /c \\tsclient\NaruSetup\apply.cmd"#
        start(line, elevated: true)
        clock.advance(10)
        XCTAssertEqual(outcome, .sent(elevated: true))
        let tail = Array(target.events.suffix(6))
        XCTAssertEqual(tail, [k(HostKeyCode.leftCtrl, true), k(HostKeyCode.leftShift, true), k(HostKeyCode.enter, true),
                              k(HostKeyCode.enter, false), k(HostKeyCode.leftShift, false), k(HostKeyCode.leftCtrl, false)])
        XCTAssertFalse(latch.isOpen)
        // nothing more goes out while the latch is closed: not another line, not anything
        let count = target.events.count
        var second: RunDialogInjector.Outcome?
        injector.run(line: "notepad", elevated: false) { second = $0 }
        clock.advance(10)
        XCTAssertEqual(second, .refused(.latchClosed))
        XCTAssertEqual(target.events.count, count)
        XCTAssertEqual(latch.violations, 0)
        latch.open()
        injector.run(line: "notepad", elevated: false) { second = $0 }
        clock.advance(10)
        XCTAssertEqual(second, .sent(elevated: false))
    }

    func testWaitsUntilThreeSecondsAfterFirstFrame() {
        target.firstFrameTime = clock.now - 1 // drawn 1 s ago
        start("notepad")
        clock.advance(1.9)
        XCTAssertTrue(target.events.isEmpty, "nothing before 3 s after the first frame")
        clock.advance(0.2)
        XCTAssertFalse(target.events.isEmpty)
        XCTAssertEqual(target.events.first, k(HostKeyCode.leftWin, true))
        clock.advance(10)
        XCTAssertEqual(outcome, .sent(elevated: false))
    }

    func testNoFrameYetRefusesAfterMaximumWait() {
        target.firstFrameTime = nil
        start("notepad")
        clock.advance(30)
        guard case .refused(.settling)? = outcome else { return XCTFail("\(String(describing: outcome))") }
        XCTAssertTrue(target.events.isEmpty)
    }

    func testFrameArrivesDuringWait() {
        target.firstFrameTime = nil
        start("notepad")
        clock.advance(2)
        target.firstFrameTime = clock.now
        clock.advance(20)
        XCTAssertEqual(outcome, .sent(elevated: false))
        XCTAssertGreaterThanOrEqual(target.log.first!.t - target.firstFrameTime!, 3)
    }

    func testFocusLostWhileTypingAbortsAndClosesRunDialog() {
        start("powershell -NoProfile")
        // Win+R + 1.5 s + 5 characters
        clock.advance(0.12 + 1.5 + 0.012 * 4 + 0.001)
        XCTAssertEqual(RunLineScript.typedText(target.events), "power")
        target.hasFocus = false
        clock.advance(10)
        XCTAssertEqual(outcome, .aborted(.focusLost, runDialogOpened: true))
        XCTAssertEqual(target.events, winR + unicodeEvents("power") + escape)
        XCTAssertFalse(target.events.contains(k(HostKeyCode.enter, true)))
    }

    func testFocusLostWithWinHeldReleasesWin() {
        start("notepad")
        XCTAssertEqual(target.events, [k(HostKeyCode.leftWin, true)])
        target.hasFocus = false
        clock.advance(10)
        XCTAssertEqual(outcome, .aborted(.focusLost, runDialogOpened: false))
        XCTAssertEqual(target.events, [k(HostKeyCode.leftWin, true), k(HostKeyCode.leftWin, false)])
    }

    func testUserCancelDuringRunDialogWait() {
        start("notepad")
        clock.advance(0.5)
        injector.cancel()
        XCTAssertEqual(outcome, .aborted(.cancelled, runDialogOpened: true))
        XCTAssertEqual(target.events, winR + escape)
        clock.advance(10)
        XCTAssertEqual(target.events, winR + escape, "no events after the abort")
    }

    func testCancelAfterEnterStartedIsIgnored() {
        start("notepad", elevated: true)
        // to just after Ctrl down (commit passed)
        let enterStart = 0.12 + 1.5 + 0.012 * 7
        clock.advance(enterStart + 0.001)
        XCTAssertEqual(target.events.last, k(HostKeyCode.leftCtrl, true))
        injector.cancel()
        clock.advance(10)
        XCTAssertEqual(outcome, .sent(elevated: true), "Ctrl/Shift must not be left down")
        XCTAssertEqual(target.events.suffix(1), [k(HostKeyCode.leftCtrl, false)])
    }

    func testReconnectWhileTypingSendsNothingMore() {
        start("notepad")
        clock.advance(0.12 + 1.5 + 0.001)
        let sent = target.events
        target.connectionGeneration += 1 // the engine reconnected (input queue cleared)
        clock.advance(10)
        XCTAssertEqual(outcome, .aborted(.reconnected, runDialogOpened: true))
        XCTAssertEqual(target.events, sent, "nothing goes to the new connection")
    }

    func testDisconnectWhileWaiting() {
        start("notepad")
        clock.advance(0.5)
        target.isConnected = false
        clock.advance(10)
        XCTAssertEqual(outcome, .aborted(.disconnected, runDialogOpened: true))
        XCTAssertEqual(target.events, winR)
    }

    func testNoUnicodeMeansNoInput() {
        target.unicodeInputAvailable = false
        start("notepad")
        clock.advance(10)
        XCTAssertEqual(outcome, .refused(.unicodeUnavailable))
        XCTAssertTrue(target.events.isEmpty)
        XCTAssertTrue(target.releaseCalls.isEmpty)
    }

    func testNoFocusRefuses() {
        target.hasFocus = false
        start("notepad")
        XCTAssertEqual(outcome, .refused(.noFocus))
        XCTAssertTrue(target.events.isEmpty)
    }

    func testLineLimits() {
        XCTAssertNil(RunLineScript.check(String(repeating: "a", count: 259)))
        XCTAssertEqual(RunLineScript.check(String(repeating: "a", count: 260)), .tooLong(260))
        XCTAssertEqual(RunLineScript.check("a\nb"), .controlCharacter)
        XCTAssertEqual(RunLineScript.check(""), .empty)
        start(String(repeating: "a", count: 260))
        XCTAssertEqual(outcome, .refused(.line(.tooLong(260))))
        XCTAssertTrue(target.events.isEmpty)
    }

    func testBusyWhileRunning() {
        start("notepad")
        var second: RunDialogInjector.Outcome?
        injector.run(line: "calc", elevated: false) { second = $0 }
        XCTAssertEqual(second, .refused(.busy))
        clock.advance(10)
        XCTAssertEqual(outcome, .sent(elevated: false))
    }

    func testNonASCIIAndSurrogatePairs() {
        let line = "echo 한글 😀"
        start(line)
        clock.advance(10)
        XCTAssertEqual(RunLineScript.typedText(target.events), line)
        // the emoji is a surrogate pair: high↓ high↑ low↓ low↑
        let units = Array("😀".utf16)
        let tail = target.events.dropLast(2).suffix(4)
        XCTAssertEqual(Array(tail), [.unicode(units[0], down: true), .unicode(units[0], down: false),
                                     .unicode(units[1], down: true), .unicode(units[1], down: false)])
    }

    func testEveryKeyDownHasAnUp() {
        for elevated in [false, true] {
            target = RecordingTarget(clock: clock)
            injector = RunDialogInjector(target: target, clock: clock, latch: InjectionLatch())
            start("cmd /c echo x", elevated: elevated)
            clock.advance(10)
            var down = Set<UInt32>()
            for e in target.events {
                if case let .key(c, d) = e { if d { down.insert(c) } else { XCTAssertNotNil(down.remove(c)) } }
            }
            XCTAssertTrue(down.isEmpty)
        }
    }
}
