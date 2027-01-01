import AppKit
import XCTest
@testable import NaruSession
@testable import NaruCore
@testable import NaruHostTuning
@testable import NaruHostTuningTests  // SimHost, the optimizer's simulated Windows PC

/// The optimizer's fixtures (Tests/NaruHostTuningTests/Fixtures).
func optimizerFixture(_ name: String) -> [String: Any] {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../NaruHostTuningTests/Fixtures/\(name).json").standardized
    return try! JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
}

/// Windows as far as the runtime can tell: the injected keys reach a Run dialog; Enter runs the line
/// on the optimizer agent's SimHost (a registry + the script semantics) over the REAL share folder:
/// files are read from it before, and written back (payload first, markers last) after a delay,
/// from another thread — as rdpdr would.
@MainActor
final class SimHostTarget: HostInputTarget {
    var isConnected = true
    var connectionGeneration = 1
    var firstFrameTime: TimeInterval? = 0
    var unicodeInputAvailable = true
    var hasFocus = true
    let sim: SimHost
    let folder: URL
    var delay: TimeInterval = 0.15
    private var typed: [UInt16] = []
    private var held = Set<UInt32>()
    private(set) var all: [InjectionEvent] = []
    private(set) var ran: [HostTuning.RunLine] = []

    init(sim: SimHost, folder: URL) { self.sim = sim; self.folder = folder }
    func releaseHeldKeys() {}

    func send(_ events: [InjectionEvent]) {
        for e in events {
            all.append(e)
            switch e {
            case let .key(c, true):
                if c == HostKeyCode.leftWin { typed = [] }
                if c == HostKeyCode.enter {
                    let elevated = held.contains(HostKeyCode.leftCtrl) && held.contains(HostKeyCode.leftShift)
                    runOnHost(HostTuning.RunLine(text: String(decoding: typed, as: UTF16.self), elevated: elevated))
                }
                held.insert(c)
            case let .key(c, false): held.remove(c)
            case let .unicode(u, true): typed.append(u)
            default: break
            }
        }
    }

    func runOnHost(_ line: HostTuning.RunLine) {
        ran.append(line)
        let fm = FileManager.default
        sim.share = [:] // the share is exactly what is in the folder now
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] {
            sim.share[name] = try? Data(contentsOf: folder.appendingPathComponent(name))
        }
        let before = sim.share
        sim.run(line, share: HostTuning.shareName)
        let changed = sim.share.filter { before[$0.key] != $0.value }
        let isMarker = { (n: String) in n.hasSuffix(".done") || n.hasSuffix(".started") }
        let ordered = changed.keys.sorted { (isMarker($0) ? 1 : 0, $0) < (isMarker($1) ? 1 : 0, $1) }
        let folder = folder
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
            for name in ordered { try? changed[name]!.write(to: folder.appendingPathComponent(name)) }
        }
    }
}

@MainActor
final class RecordingRuntimeHost: HostTuningRuntimeHost {
    var injecting: [Bool] = []
    var consent: [Bool] = []
    var reconnectRequests = 0
    var finished = 0
    var pasteboardChanges = 0
    var runtimeClipboardRedirected = true
    var records: [HostTuning.Record] = []
    var facts: [HostTuning.Facts] = []
    func runtimeInjecting(_ active: Bool) { injecting.append(active) }
    func runtimeAwaitingConsent(_ waiting: Bool) { consent.append(waiting) }
    func runtimeRequestReconnect() { reconnectRequests += 1 }
    func runtimeFinished() { finished += 1 }
    func runtimePasteboardChanged() { pasteboardChanges += 1 }
    func runtimeSave(record: HostTuning.Record) { records.append(record) }
    func runtimeSave(facts: HostTuning.Facts, hostKey: String) { self.facts.append(facts) }
}

@MainActor
final class PracticeFlowTests: XCTestCase {
    struct Rig {
        let model: HostTuningFlowModel
        let runtime: HostTuningRuntime
        let target: SimHostTarget
        let host: RecordingRuntimeHost
        let share: HostSetupShare
    }

    func makeRig(_ fixture: String, kind: HostTuning.FlowKind, practice: Bool, pasteboard: NSPasteboard? = nil) -> Rig {
        let share = HostSetupShare(sessionID: UUID(), baseDirectory: tempDir("practice"))
        try! share.prepare()
        let sim = SimHost(fixture: optimizerFixture(fixture))
        let target = SimHostTarget(sim: sim, folder: share.directory)
        let clock = MainQueueClock.shared
        let injector = RunDialogInjector(target: target, clock: clock, latch: InjectionLatch(), config: fastConfig)
        let watcher = MarkerWatcher(directory: share.directory, clock: clock)
        watcher.settleTime = 0.05
        var flow = HostTuning.Flow(kind: kind, hostKey: "pc:3389", share: HostTuning.shareName, practice: practice)
        flow.timeouts.read = 5
        flow.timeouts.consent = 3
        flow.timeouts.applyDone = 5
        flow.timeouts.manual = 5
        let model = HostTuningFlowModel(flow: flow, title: "test")
        let runtime = HostTuningRuntime(model: model, share: share, injector: injector, watcher: watcher,
                                        lender: pasteboard.map { PasteboardLender(pasteboard: $0) })
        let host = RecordingRuntimeHost()
        runtime.host = host
        return Rig(model: model, runtime: runtime, target: target, host: host, share: share)
    }

    func wait(_ seconds: TimeInterval, until: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    func testPracticeApplyVerifyUndoThroughTheRuntime() throws {
        let r = makeRig("B", kind: .applyRecommended, practice: true)
        defer { r.share.destroy() }
        r.model.send(.start)
        r.model.choose(.startAutomatic)
        wait(8) { r.model.flow.step == .review }
        XCTAssertEqual(r.model.flow.step, .review, r.runtime.log.joined(separator: "\n"))
        XCTAssertEqual(r.host.facts.count, 1)
        XCTAssertTrue(r.model.flow.facts?.practice ?? false)
        r.model.choose(.toggle(.avc444))
        r.model.choose(.toggle(.fps60))
        r.model.choose(.reviewChanges)
        XCTAssertEqual(r.model.flow.step, .confirm)
        r.model.choose(.confirm(force: false))
        XCTAssertEqual(r.host.records.count, 1, "the record is saved before the write is typed")
        wait(15) { r.model.flow.step == .result }
        XCTAssertEqual(r.model.flow.step, .result, r.runtime.log.joined(separator: "\n"))
        if ProcessInfo.processInfo.environment["HS_DEBUG"] != nil {
            print("LOG", r.runtime.log.joined(separator: "\n"))
            print("RAN", r.target.ran.map { "\($0.elevated) \($0.text)" })
            print("UNKNOWN", r.target.sim.unknown)
            print("SHARE", r.target.sim.share.keys.sorted(), try! FileManager.default.contentsOfDirectory(atPath: r.share.directory.path).sorted())
            print("RECORD", String(describing: r.model.flow.record))
        }
        XCTAssertEqual(r.model.flow.result?.outcome, .applied)
        XCTAssertEqual(r.target.sim.get(HostTuning.ValueRef(.hkcu, HostTuning.practiceRoot + #"\Policy"#, "AVC444ModePreferred")), .dword(1))
        XCTAssertEqual(r.target.sim.uacPrompts, 0, "practice mode never elevates")
        XCTAssertTrue(r.target.sim.unknown.isEmpty, "\(r.target.sim.unknown)")
        // read, apply, read-back — every line typed through Win+R, no Ctrl+Shift+Enter
        let read = HostTuning.readRunLine(share: HostTuning.shareName).text
        XCTAssertEqual(r.target.ran.map(\.text).first, read)
        XCTAssertEqual(r.target.ran.count, 3)
        XCTAssertEqual(r.target.ran.last?.text, read)
        XCTAssertFalse(r.target.all.contains(.key(HostKeyCode.leftShift, down: true)))
        XCTAssertEqual(r.host.injecting, [true, false, true, false, true, false])
        XCTAssertEqual(r.runtime.latch.violations, 0)

        // undo: read current state, delete what was created, verify
        r.model.choose(.undo)
        wait(8) { r.model.flow.step == .undoReview }
        XCTAssertEqual(r.model.flow.step, .undoReview, r.runtime.log.joined(separator: "\n"))
        r.model.choose(.confirm(force: false))
        wait(15) { r.model.flow.step == .result && r.model.flow.result?.outcome == .undone }
        XCTAssertEqual(r.model.flow.result?.outcome, .undone, r.runtime.log.joined(separator: "\n"))
        XCTAssertFalse(r.target.sim.keyExists(#"HKCU\Software\NaruSetupTest"#))
        r.model.choose(.done)
        XCTAssertEqual(r.host.finished, 1)
        XCTAssertTrue(r.runtime.isFinished)
    }

    func testHEVCElevatedClosesLatchUntilStartedMarkerThenVerifiesAfterReconnect() throws {
        let r = makeRig("B", kind: .hevc, practice: false)
        defer { r.share.destroy() }
        r.model.send(.start)
        r.model.choose(.startAutomatic)
        wait(8) { r.model.flow.step == .review }
        XCTAssertEqual(r.model.flow.step, .review, r.runtime.log.joined(separator: "\n"))
        r.model.choose(.select([.hevc]))
        r.model.choose(.reviewChanges)
        r.model.choose(.confirm(force: false))
        // typed with Ctrl+Shift+Enter; the latch is closed while the UAC prompt is up
        wait(5) { r.target.ran.count == 2 && r.host.injecting.last == false }
        XCTAssertEqual(r.target.ran.last?.elevated, true)
        wait(15) { r.model.flow.step == .result }
        XCTAssertEqual(r.model.flow.step, .result, r.runtime.log.joined(separator: "\n"))
        XCTAssertEqual(r.target.sim.uacPrompts, 1)
        XCTAssertEqual(r.model.flow.result?.reconnectItems, [.hevc])
        XCTAssertTrue(r.runtime.latch.isOpen, "a marker after the elevated line re-opened it")
        XCTAssertEqual(r.host.consent, [true, false], "prompt shown after the elevated line, gone with its marker")
        XCTAssertEqual(r.runtime.latch.violations, 0)
        // the read-back after the write was typed only after the started/done markers arrived
        XCTAssertEqual(r.target.ran.count, 3)
        r.model.choose(.reconnectNow)
        XCTAssertEqual(r.host.reconnectRequests, 1)
        r.runtime.reconnected(HostTuning.SessionObservation(gfxCapsVersion: 0xB0200, codec: "HEVC 4:2:0", hardwareDecode: true,
                                                            desktopWidth: 4112, desktopHeight: 2582))
        XCTAssertEqual(r.model.flow.result?.hevcConfirmed, true)
    }

    func testUACDeclinedKeepsLatchClosedAndReadBackGoesManual() throws {
        let pb = NSPasteboard(name: NSPasteboard.Name("naru-hostsetup-test-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        pb.clearContents(); pb.setString("mine", forType: .string)
        let r = makeRig("B", kind: .hevc, practice: false, pasteboard: pb)
        defer { r.share.destroy() }
        r.target.sim.acceptsUAC = false // the user presses "No"
        r.model.send(.start)
        r.model.choose(.startAutomatic)
        wait(8) { r.model.flow.step == .review }
        r.model.choose(.select([.hevc]))
        r.model.choose(.reviewChanges)
        r.model.choose(.confirm(force: false))
        wait(5) { r.target.ran.count == 2 && r.host.injecting.last == false }
        let eventsAfterElevated = r.target.all.count
        // consent timeout (3 s here) → the flow wants a read-back; typing is refused (latch) → manual
        wait(8) { r.model.flow.manualLine != nil }
        XCTAssertNotNil(r.model.flow.manualLine, r.runtime.log.joined(separator: "\n"))
        XCTAssertEqual(r.target.all.count, eventsAfterElevated, "nothing typed while the prompt may be up")
        XCTAssertFalse(r.runtime.latch.isOpen)
        XCTAssertEqual(pb.string(forType: .string), r.model.flow.manualLine?.text, "line lent to the clipboard")
        XCTAssertEqual(r.host.pasteboardChanges, 1)
        r.runtime.cancel()
        XCTAssertEqual(pb.string(forType: .string), "mine", "clipboard restored on cancel")
        XCTAssertEqual(r.runtime.latch.violations, 0)
    }

    func testUnicodeUnavailableGoesStraightToManual() {
        let r = makeRig("B", kind: .check, practice: true)
        defer { r.share.destroy() }
        r.target.unicodeInputAvailable = false
        r.model.send(.start)
        r.model.choose(.startAutomatic)
        XCTAssertEqual(r.model.flow.step, .reading(.manual))
        XCTAssertTrue(r.target.all.isEmpty)
        XCTAssertNotNil(r.model.flow.runFailure)
        // the user runs it by hand on the remote PC
        r.target.runOnHost(r.model.flow.manualLine!)
        wait(8) { r.model.flow.step == .review }
        XCTAssertEqual(r.model.flow.step, .review, r.runtime.log.joined(separator: "\n"))
    }
}
