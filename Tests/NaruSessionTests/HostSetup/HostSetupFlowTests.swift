import AppKit
import XCTest
@testable import NaruSession

/// Plays Windows on the Mac side of the share: reacts to a line being run (Enter after the
/// typed text) by writing the files the real scripts would write, from a background thread,
/// with delays — or not at all.
final class SimulatedHost: @unchecked Sendable {
    enum Behaviour {
        case answers(delay: TimeInterval, files: [(String, Data)])
        case fails(delay: TimeInterval, error: String)
        case never
    }
    let directory: URL
    var behaviour: [String: Behaviour] = [:] // keyed by a substring of the line
    private(set) var ranLines: [String] = []
    private let queue = DispatchQueue(label: "simulated-host")

    init(directory: URL) { self.directory = directory }

    func lineRan(_ line: String) {
        ranLines.append(line)
        guard let (_, b) = behaviour.first(where: { line.contains($0.key) }) else { return }
        switch b {
        case .never: break
        case let .answers(delay, files):
            queue.asyncAfter(deadline: .now() + delay) { [directory] in
                for (name, data) in files {
                    // like Windows through rdpdr: create, then write in two pieces
                    let url = directory.appendingPathComponent(name)
                    FileManager.default.createFile(atPath: url.path, contents: nil)
                    if let h = try? FileHandle(forWritingTo: url) {
                        let half = data.count / 2
                        h.write(data.prefix(half)); usleep(20_000); h.write(data.dropFirst(half)); try? h.close()
                    }
                }
            }
        case let .fails(delay, error):
            queue.asyncAfter(deadline: .now() + delay) { [directory] in
                try? Data("{\"error\":\"\(error)\"}".utf8).write(to: directory.appendingPathComponent("q.json"))
                try? Data().write(to: directory.appendingPathComponent("q.done"))
            }
        }
    }
}

/// A target whose Enter "runs" the typed line on the simulated host.
@MainActor
final class HostBackedTarget: HostInputTarget {
    var isConnected = true
    var connectionGeneration = 1
    var firstFrameTime: TimeInterval? = 0
    var unicodeInputAvailable = true
    var hasFocus = true
    let host: SimulatedHost
    private var typed: [UInt16] = []
    private(set) var all: [InjectionEvent] = []
    init(host: SimulatedHost) { self.host = host }
    func releaseHeldKeys() {}
    func send(_ events: [InjectionEvent]) {
        for e in events {
            all.append(e)
            switch e {
            case let .unicode(u, true): typed.append(u)
            case .key(HostKeyCode.leftWin, true): typed = []
            case .key(HostKeyCode.enter, true):
                host.lineRan(String(decoding: typed, as: UTF16.self)); typed = []
            default: break
            }
        }
    }
}

/// Fast real clock for flow tests (the runner's 1.5 s waits shortened by the config).
let fastConfig = RunnerConfig(minimumSettledTime: 0, runDialogDelay: 0.05, keyGap: 0.002, characterGap: 0.0005)

@MainActor
final class HostSetupFlowTests: XCTestCase {
    func wait(_ seconds: TimeInterval, until: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    func makeExecutor(_ base: URL, pasteboard: NSPasteboard? = nil) -> (HostSetupExecutor, HostBackedTarget, SimulatedHost, HostSetupShare) {
        let share = HostSetupShare(sessionID: UUID(), baseDirectory: base)
        try! share.prepare()
        let host = SimulatedHost(directory: share.directory)
        let target = HostBackedTarget(host: host)
        let clock = MainQueueClock.shared
        let injector = RunDialogInjector(target: target, clock: clock, latch: InjectionLatch(), config: fastConfig)
        let watcher = MarkerWatcher(directory: share.directory, clock: clock)
        watcher.pollInterval = 5 // the vnode source has to do the work in these tests
        let exec = HostSetupExecutor(share: share, injector: injector, watcher: watcher,
                                     lender: pasteboard.map { PasteboardLender(pasteboard: $0) })
        return (exec, target, host, share)
    }

    /// Runs effects in order like a flow would, stopping at the first report that is not success.
    func runFlow(_ exec: HostSetupExecutor, _ effects: [HostSetupEffect], timeout: TimeInterval = 10) -> [HostSetupReport] {
        var reports: [HostSetupReport] = []
        var i = 0
        var waiting = false
        func next() {
            guard i < effects.count else { return }
            let e = effects[i]; i += 1
            waiting = true
            exec.perform(e) { r in
                reports.append(r)
                waiting = false
                switch r {
                case .filesPlaced, .lineSent, .markerArrived: next()
                default: break
                }
            }
        }
        next()
        wait(timeout) { !waiting && (i >= effects.count || !(reports.last.map(Self.isSuccess) ?? true)) }
        return reports
    }

    static func isSuccess(_ r: HostSetupReport) -> Bool {
        switch r { case .filesPlaced, .lineSent, .markerArrived: return true; default: return false }
    }

    let readLine = #"cmd /c type \\tsclient\NaruSetup\q.ps1 | powershell -NoProfile -Command - > \\tsclient\NaruSetup\q.out 2>&1"#
    let applyLine = #"cmd /c \\tsclient\NaruSetup\apply.cmd"#

    func testPracticeFlowEndToEnd() {
        let (exec, target, host, share) = makeExecutor(tempDir("flow"))
        defer { share.destroy() }
        let json = Data(#"{"values":{"HKCU\\Software\\NaruSetupTest\\HEVCModePreferred":null}}"#.utf8)
        host.behaviour["q.ps1"] = .answers(delay: 0.3, files: [("q.json", json), ("q.done", Data())])
        host.behaviour["apply.cmd"] = .answers(delay: 0.5, files: [("apply.done", Data("0".utf8))])
        let reports = runFlow(exec, [
            .placeFiles(["q.ps1": Data("Get-ItemProperty".utf8), "apply.cmd": Data("reg add".utf8)]),
            .run(line: readLine, elevated: false),
            .waitForMarker(name: "q.done", seconds: 5),
            .run(line: applyLine, elevated: true),
            .waitForMarker(name: "apply.done", seconds: 5),
        ])
        XCTAssertEqual(reports, [.filesPlaced, .lineSent(elevated: false), .markerArrived(name: "q.done", data: Data()),
                                 .lineSent(elevated: true), .markerArrived(name: "apply.done", data: Data("0".utf8))])
        XCTAssertEqual(host.ranLines, [readLine, applyLine])
        XCTAssertEqual(share.read("q.json"), json)
        XCTAssertTrue(exec.latch.isOpen, "the marker re-opens the latch")
        XCTAssertEqual(exec.latch.violations, 0)
        XCTAssertEqual(target.all.filter { if case .key(HostKeyCode.leftCtrl, true) = $0 { return true }; return false }.count, 1)
    }

    func testMarkerNeverArrivesTimesOut() {
        let (exec, _, host, share) = makeExecutor(tempDir("never"))
        defer { share.destroy() }
        host.behaviour["q.ps1"] = .never
        let start = Date()
        let reports = runFlow(exec, [.run(line: readLine, elevated: false), .waitForMarker(name: "q.done", seconds: 0.8)])
        XCTAssertEqual(reports, [.lineSent(elevated: false), .markerTimedOut(name: "q.done")])
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.8)
    }

    func testElevatedLineWhoseMarkerNeverArrivesKeepsLatchClosed() {
        let (exec, target, host, share) = makeExecutor(tempDir("uac"))
        defer { share.destroy() }
        host.behaviour["apply"] = .never // the user pressed "No" on the UAC prompt
        let reports = runFlow(exec, [.run(line: applyLine, elevated: true), .waitForMarker(name: "apply.done", seconds: 0.5)])
        XCTAssertEqual(reports, [.lineSent(elevated: true), .markerTimedOut(name: "apply.done")])
        XCTAssertFalse(exec.latch.isOpen)
        let n = target.all.count
        // a further line is refused (it would land in the UAC prompt or wherever the focus is)
        var r: [HostSetupReport] = []
        exec.perform(.run(line: "notepad", elevated: false)) { r.append($0) }
        wait(2) { !r.isEmpty }
        XCTAssertEqual(target.all.count, n, "no input while the latch is closed")
        if case .lineNeedsManual(_, _, .busy, _)? = r.first {} else { XCTFail("\(r)") }
        exec.uacWaitEnded()
        XCTAssertTrue(exec.latch.isOpen)
    }

    func testHostFailureIsReportedWithItsPayload() {
        let (exec, _, host, share) = makeExecutor(tempDir("fail"))
        defer { share.destroy() }
        host.behaviour["q.ps1"] = .fails(delay: 0.1, error: "access denied")
        let reports = runFlow(exec, [.run(line: readLine, elevated: false), .waitForMarker(name: "q.done", seconds: 3)])
        XCTAssertEqual(reports.last, .markerArrived(name: "q.done", data: Data()))
        XCTAssertEqual(share.read("q.json"), Data(#"{"error":"access denied"}"#.utf8))
    }

    func testManualPathPutsLineOnClipboardAndRestoresIt() {
        let pb = NSPasteboard(name: NSPasteboard.Name("naru-hostsetup-test-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.setString("the user's own text", forType: .string)
        let (exec, target, host, share) = makeExecutor(tempDir("manual"), pasteboard: pb)
        defer { share.destroy() }
        target.unicodeInputAvailable = false // server without Unicode input: never type
        var reports: [HostSetupReport] = []
        exec.perform(.run(line: readLine, elevated: false)) { reports.append($0) }
        XCTAssertEqual(reports, [.lineNeedsManual(line: readLine, elevated: false, reason: .unicodeUnavailable, onClipboard: true)])
        XCTAssertTrue(target.all.isEmpty)
        XCTAssertEqual(pb.string(forType: .string), readLine)
        // the user pastes it on the remote PC; the host answers
        exec.perform(.waitForMarker(name: "q.done", seconds: 1)) { reports.append($0) }
        host.lineRan(readLine)
        host.behaviour["q.ps1"] = .answers(delay: 0.1, files: [("q.done", Data())])
        host.lineRan(readLine)
        wait(5) { reports.count == 2 }
        XCTAssertEqual(reports.last, .markerArrived(name: "q.done", data: Data()))
        XCTAssertEqual(pb.string(forType: .string), "the user's own text", "clipboard restored")
    }

    func testManualPathDoesNotRestoreOverNewerCopy() {
        let pb = NSPasteboard(name: NSPasteboard.Name("naru-hostsetup-test-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        pb.clearContents(); pb.setString("old", forType: .string)
        let lender = PasteboardLender(pasteboard: pb)
        lender.lend("cmd")
        pb.clearContents(); pb.setString("copied meanwhile", forType: .string)
        XCTAssertFalse(lender.restore())
        XCTAssertEqual(pb.string(forType: .string), "copied meanwhile")
    }

    func testFocusLossFallsBackToManual() {
        let (exec, target, _, share) = makeExecutor(tempDir("focus"))
        defer { share.destroy() }
        var reports: [HostSetupReport] = []
        exec.perform(.run(line: readLine, elevated: true)) { reports.append($0) }
        wait(0.06) { false } // into the Run-dialog wait
        target.hasFocus = false
        wait(3) { !reports.isEmpty }
        XCTAssertEqual(reports, [.lineNeedsManual(line: readLine, elevated: true, reason: .interrupted(.focusLost), onClipboard: false)])
        XCTAssertFalse(target.all.contains(.key(HostKeyCode.enter, down: true)))
        XCTAssertEqual(Array(target.all.suffix(2)), escape)
        XCTAssertTrue(exec.latch.isOpen)
    }

    func testMarkerAlreadyPresentCountsAtOnce() {
        let dir = tempDir("present")
        try? Data().write(to: dir.appendingPathComponent("x.done"))
        let w = MarkerWatcher(directory: dir, clock: MainQueueClock.shared)
        var r: MarkerWatcher.Result?
        w.watch("x.done", timeout: 1) { r = $0 }
        XCTAssertNil(r, "not before it settled")
        wait(1) { r != nil }
        guard case .arrived? = r else { return XCTFail("\(String(describing: r))") }
        XCTAssertEqual(w.activeCount, 0)
    }

    func testPollingFindsMarkerWithoutEvents() {
        // a folder whose vnode source cannot see the write: the marker appears in a sub-step the
        // source does not report (rename into place) — polling must still find it
        let dir = tempDir("poll")
        let w = MarkerWatcher(directory: dir, clock: MainQueueClock.shared)
        w.pollInterval = 0.1
        var r: MarkerWatcher.Result?
        w.watch("y.done", timeout: 3) { r = $0 }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
            let tmp = dir.appendingPathComponent("sub"); try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            try? Data().write(to: tmp.appendingPathComponent("y.done"))
            try? FileManager.default.moveItem(at: tmp.appendingPathComponent("y.done"), to: dir.appendingPathComponent("y.done"))
        }
        wait(4) { r != nil }
        guard case .arrived? = r else { return XCTFail("\(String(describing: r))") }
    }

    func testCancelWatch() {
        let w = MarkerWatcher(directory: tempDir("cancel"), clock: MainQueueClock.shared)
        var r: MarkerWatcher.Result?
        let id = w.watch("z.done", timeout: 5) { r = $0 }
        w.cancel(id)
        XCTAssertEqual(r, .cancelled)
        XCTAssertEqual(w.activeCount, 0)
    }

    func testShareFolderLifecycle() throws {
        let base = tempDir("share")
        let id = UUID()
        let share = HostSetupShare(sessionID: id, baseDirectory: base)
        try share.prepare()
        let perms = try FileManager.default.attributesOfItem(atPath: share.directory.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(perms?.intValue, 0o700)
        try share.place(["a.ps1": Data("x".utf8)])
        try? Data().write(to: share.directory.appendingPathComponent("leftover.done"))
        try share.prepare() // a new flow starts empty
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: share.directory.path), [])
        XCTAssertThrowsError(try share.place(["../evil": Data()]))
        XCTAssertThrowsError(try share.place(["a/b": Data()]))
        XCTAssertNil(share.url(".."))
        // stale folders of other sessions go, live ones stay
        let other = HostSetupShare(sessionID: UUID(), baseDirectory: base)
        try other.prepare()
        try? FileManager.default.createDirectory(at: base.appendingPathComponent("not-a-session"), withIntermediateDirectories: true)
        HostSetupShare.removeStale(baseDirectory: base, keeping: [id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: share.directory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.directory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.appendingPathComponent("not-a-session").path))
        share.destroy()
        XCTAssertFalse(FileManager.default.fileExists(atPath: share.directory.path))
    }
}
