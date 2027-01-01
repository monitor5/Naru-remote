import XCTest
@testable import NaruCore
@testable import NaruHostTuning

/// The flow state machine against the simulated host.
final class FlowTests: XCTestCase {
    let practiceRoot = #"HKCU\Software\NaruSetupTest"#

    func makeDriver(_ fixture: String, kind: HT.FlowKind, practice: Bool = false, goal: OptimizationGoal = .balanced,
                    obs: HT.SessionObservation? = nil, records: [HT.Record] = []) -> Driver {
        let host = SimHost(fixture: fixtureObject(fixture))
        let flow = HT.Flow(kind: kind, hostKey: "pc:3389", practice: practice, goal: goal, observation: obs, records: records,
                           clock: { Date(timeIntervalSince1970: 1_800_000_000) })
        return Driver(host: host, flow: flow)
    }

    func start(_ d: Driver, manual: Bool = false) {
        d.send(.start)
        XCTAssertEqual(d.flow.step, .explain)
        d.send(.userChose(manual ? .startManual : .startAutomatic))
    }

    // MARK: practice mode: the whole loop without elevation

    func testPracticeFullLoop() throws {
        let d = makeDriver("D", kind: .applyRecommended, practice: true, goal: .balanced)
        let before = d.host.registry
        start(d)
        XCTAssertEqual(d.flow.step, .review)
        XCTAssertEqual(d.facts.count, 1)
        XCTAssertTrue(d.flow.facts!.practice)
        // D: no GPU → only optional items (udp is applied). Pick two by hand.
        d.send(.userChose(.select([.avc444, .compression, .udp])))
        XCTAssertEqual(d.flow.selection, [], "not selectable on a class-D PC")
        d.send(.userChose(.select([.imageQuality])))
        XCTAssertEqual(d.flow.selection, [])

        // use B (GPU) instead for a meaningful practice run
        let b = makeDriver("B", kind: .applyRecommended, practice: true)
        let regBefore = b.host.registry
        start(b)
        XCTAssertEqual(b.flow.step, .review)
        // hwgpu: absent on a client edition already means "hardware" (ADMX) → applied, not selected
        XCTAssertEqual(b.flow.selection, [.hwenc])
        b.send(.userChose(.toggle(.avc444)))
        b.send(.userChose(.toggle(.fps60)))
        b.send(.userChose(.toggle(.hwgpu))) // not selectable
        XCTAssertEqual(b.flow.selection, [.hwenc, .avc444, .fps60])
        b.send(.userChose(.reviewChanges))
        XCTAssertEqual(b.flow.step, .confirm)
        let plan = try XCTUnwrap(b.flow.plan)
        XCTAssertFalse(plan.runLines[0].elevated)
        XCTAssertTrue(plan.regCommands.allSatisfy { $0.contains(#""HKCU\Software\NaruSetupTest\"#) })
        b.send(.userChose(.confirm(force: false)))
        // record saved BEFORE the write ran
        XCTAssertEqual(b.registryAtSave.count, 2)
        XCTAssertEqual(b.registryAtSave[0].count, regBefore.count, "registry unchanged when the record was saved")
        XCTAssertEqual(b.flow.step, .result)
        XCTAssertEqual(b.flow.result?.outcome, .applied)
        XCTAssertEqual(b.flow.result?.matched, [.hwenc, .avc444, .fps60])
        XCTAssertEqual(b.flow.result?.restartItems, [.hwenc, .avc444, .fps60])
        XCTAssertEqual(b.host.get(HT.ValueRef(.hkcu, HT.practiceRoot + #"\Policy"#, "AVC444ModePreferred")), .dword(1))
        XCTAssertEqual(b.host.uacPrompts, 0)
        XCTAssertTrue(b.host.unknown.isEmpty, "\(b.host.unknown)")
        let rec = try XCTUnwrap(b.flow.record)
        XCTAssertTrue(rec.fullyVerified)
        XCTAssertTrue(rec.createdPracticeRoot)
        XCTAssertEqual(rec.entries.compactMap(\.exitCode), [0, 0, 0])
        // the real HKLM values were never touched
        XCTAssertEqual(b.host.get(HT.ValueRef(.hklm, HT.Keys.policy, "AVC444ModePreferred")), .absent)

        // undo from the result screen
        b.send(.userChose(.undo))
        XCTAssertEqual(b.flow.step, .undoReview)
        XCTAssertEqual(b.flow.plan?.regCommands.last, #"reg delete "HKCU\Software\NaruSetupTest" /f"#)
        b.send(.userChose(.confirm(force: false)))
        XCTAssertEqual(b.flow.result?.outcome, .undone)
        XCTAssertFalse(b.host.keyExists(practiceRoot), "test key removed")
        XCTAssertEqual(b.host.registry.count, regBefore.count)
        XCTAssertEqual(Set(b.host.registry.keys), Set(regBefore.keys))
        XCTAssertNotNil(b.saved[rec.id]?.undone, "original record marked undone")
        XCTAssertTrue(b.host.unknown.isEmpty, "\(b.host.unknown)")
        _ = before
    }

    // MARK: HEVC setup on a real (simulated) host, judged after reconnect

    func testHEVCSetupSuccessAndFailure() throws {
        for works in [true, false] {
            let d = makeDriver("A", kind: .hevc, obs: .init(desktopWidth: 4112, desktopHeight: 2582))
            d.reconnectObservation = works
                ? .init(gfxCapsVersion: 0xB0200, codec: "HEVC", hardwareDecode: true, desktopWidth: 4112, desktopHeight: 2582)
                : .init(gfxCapsVersion: 0xA0701, codec: "ClearCodec", desktopWidth: 4112, desktopHeight: 2582)
            start(d)
            XCTAssertEqual(d.flow.visibleRecommendations.map(\.item), [.hevc])
            XCTAssertEqual(d.flow.selection, [.hevc])
            d.send(.userChose(.reviewChanges))
            d.send(.userChose(.confirm(force: false)))
            XCTAssertEqual(d.host.uacPrompts, 1)
            XCTAssertTrue(d.effects.contains(.askUserToConfirmUAC))
            XCTAssertEqual(d.flow.result?.outcome, .applied)
            XCTAssertEqual(d.flow.result?.reconnectItems, [.hevc])
            XCTAssertTrue(d.flow.result!.offersReconnect)
            XCTAssertEqual(d.host.get(HT.ValueRef(.hklm, HT.Keys.terminalServer, "AllowReverseConnectGraphicsCaps")), .dword(1))
            d.send(.userChose(.reconnectNow))
            XCTAssertEqual(d.flow.step, .result)
            XCTAssertEqual(d.flow.result?.hevcConfirmed, works)
            if !works {
                // offer undo → read → review → undo: both values deleted again (they were absent)
                d.send(.userChose(.undo))
                XCTAssertEqual(d.flow.step, .undoReview)
                d.send(.userChose(.confirm(force: false)))
                XCTAssertEqual(d.flow.result?.outcome, .undone)
                XCTAssertEqual(d.host.get(HT.ValueRef(.hklm, HT.Keys.terminalServer, "AllowReverseConnectGraphicsCaps")), .absent)
                XCTAssertEqual(d.host.get(HT.ValueRef(.hklm, HT.Keys.policy, "HEVCModePreferred")), .absent)
                XCTAssertEqual(d.host.uacPrompts, 2)
            }
            XCTAssertTrue(d.host.unknown.isEmpty, "\(d.host.unknown)")
        }
    }

    // MARK: failure injection

    func testMarkerNeverArrives() {
        let d = makeDriver("A", kind: .check)
        d.host.runsReads = false
        start(d)
        XCTAssertEqual(d.flow.step, .readFailed(.timeout))
        // manual path: the user runs it this time
        d.host.runsReads = true
        d.send(.userChose(.useManual))
        XCTAssertEqual(d.flow.step, .review)
        XCTAssertNotNil(d.flow.manualLine)
    }

    func testCorruptResult() {
        let d = makeDriver("A", kind: .check)
        d.host.corruptRead = true
        start(d)
        XCTAssertEqual(d.flow.step, .readFailed(.badResult))
    }

    func testCannotTypeGoesManual() {
        let d = makeDriver("A", kind: .check)
        d.send(.start)
        let fx = d.flow.handle(.userChose(.startAutomatic))
        XCTAssertTrue(fx.contains { if case .run = $0 { return true }; return false })
        d.process(d.flow.handle(.runFailed("session window not key")))
        XCTAssertEqual(d.flow.runFailure, "session window not key")
        XCTAssertEqual(d.flow.step, .review, "manual path; the simulated user ran the line")
    }

    func testUACDeclined() {
        let d = makeDriver("B", kind: .applyRecommended)
        d.host.acceptsUAC = false
        start(d)
        d.send(.userChose(.reviewChanges))
        d.send(.userChose(.confirm(force: false)))
        XCTAssertEqual(d.flow.step, .applyNotConfirmed)
        XCTAssertTrue(d.flow.consentTimedOut)
        XCTAssertEqual(d.host.share[HT.Files.applyDone], nil, "no apply.done")
        XCTAssertEqual(d.flow.record?.entries.map(\.verification), [.mismatch])
        // retry, accepted this time
        d.host.acceptsUAC = true
        d.send(.userChose(.retry))
        XCTAssertEqual(d.flow.result?.outcome, .applied)
        XCTAssertEqual(d.savedOrder.map(\.id).uniqued().count, 1, "one record, updated")
    }

    func testElevatedCmdCannotReachShareThenDirectLines() {
        let d = makeDriver("D", kind: .applyRecommended)
        // D has nothing applicable; use C (TCP-only policy → udp recommended) instead
        _ = d
        let c = makeDriver("C", kind: .applyRecommended)
        c.host.elevatedSeesShare = false
        start(c)
        XCTAssertEqual(c.flow.selection, [.udp])
        c.send(.userChose(.reviewChanges))
        c.send(.userChose(.confirm(force: false)))
        XCTAssertEqual(c.flow.step, .applyNotConfirmed)
        c.send(.userChose(.useDirectLines))
        XCTAssertEqual(c.flow.result?.outcome, .applied)
        XCTAssertEqual(c.host.get(HT.ValueRef(.hklm, HT.Keys.policy, "SelectTransport")), .dword(2))
        XCTAssertTrue(c.host.ranLines.contains { $0.text.hasPrefix("cmd /c reg add") && $0.elevated })
        XCTAssertTrue(c.host.unknown.isEmpty, "\(c.host.unknown)")
    }

    func testPartialApply() {
        let d = makeDriver("B", kind: .applyRecommended)
        d.host.failing = [#"HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services\AVCHardwareEncodePreferred"#.lowercased()]
        start(d)
        d.send(.userChose(.toggle(.avc444)))
        d.send(.userChose(.reviewChanges))
        d.send(.userChose(.confirm(force: false)))
        XCTAssertEqual(d.flow.result?.outcome, .partiallyApplied)
        XCTAssertEqual(d.flow.result?.matched, [.avc444])
        XCTAssertEqual(d.flow.result?.failed, [.hwenc])
        XCTAssertEqual(d.flow.record?.entries.compactMap(\.exitCode), [1, 0])
        // undo only touches what was written
        d.send(.userChose(.undo))
        XCTAssertEqual(d.flow.plan?.regCommands.count, 1)
        d.send(.userChose(.confirm(force: false)))
        XCTAssertEqual(d.flow.result?.outcome, .undone)
        XCTAssertEqual(d.host.get(HT.ValueRef(.hklm, HT.Keys.policy, "AVC444ModePreferred")), .absent)
    }

    func testValueChangedBySomeoneElseBeforeUndo() throws {
        let d = makeDriver("B", kind: .applyRecommended)
        start(d)
        d.send(.userChose(.toggle(.avc444)))
        d.send(.userChose(.reviewChanges))
        d.send(.userChose(.confirm(force: false)))
        let rec = try XCTUnwrap(d.flow.record)
        XCTAssertTrue(rec.fullyVerified)
        // an administrator changes one value afterwards
        d.host.set(HT.Keys.policy.withHive, "AVCHardwareEncodePreferred", .dword(0))

        let u = Driver(host: d.host, flow: HT.Flow(kind: .undo, hostKey: "pc:3389", records: [rec]))
        u.send(.start)
        u.send(.userChose(.startAutomatic))
        XCTAssertEqual(u.flow.step, .undoReview)
        XCTAssertEqual(u.flow.conflicts.count, 1)
        XCTAssertEqual(u.flow.conflicts[0].found, .dword(0))
        XCTAssertEqual(u.flow.plan?.regCommands, [#"reg delete "HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services" /v AVC444ModePreferred /f"#])
        u.send(.userChose(.confirm(force: false)))
        XCTAssertEqual(u.flow.result?.outcome, .undone)
        XCTAssertEqual(u.flow.result?.conflicts.count, 1)
        XCTAssertEqual(d.host.get(HT.ValueRef(.hklm, HT.Keys.policy, "AVCHardwareEncodePreferred")), .dword(0), "left alone")
        XCTAssertEqual(d.host.get(HT.ValueRef(.hklm, HT.Keys.policy, "AVC444ModePreferred")), .absent)

        // with force, the other value is restored too
        let u2 = Driver(host: d.host, flow: HT.Flow(kind: .undo, hostKey: "pc:3389", records: [rec]))
        u2.send(.start)
        u2.send(.userChose(.startAutomatic))
        XCTAssertEqual(u2.flow.step, .undoReview)
        u2.send(.userChose(.confirm(force: true)))
        XCTAssertEqual(d.host.get(HT.ValueRef(.hklm, HT.Keys.policy, "AVCHardwareEncodePreferred")), .absent)
    }

    func testUndoWithNothingToDo() {
        let d = makeDriver("A", kind: .undo, records: [])
        start(d)
        XCTAssertEqual(d.flow.result?.outcome, .nothingToDo)
    }

    func testBlockedHostNeverWrites() {
        let d = makeDriver("E", kind: .applyRecommended)
        start(d)
        XCTAssertEqual(d.flow.step, .review)
        XCTAssertFalse(d.flow.writable)
        XCTAssertEqual(d.flow.blockReasons, [.domainJoined, .mdmManaged])
        d.send(.userChose(.toggle(.hevc)))
        d.send(.userChose(.reviewChanges))
        XCTAssertEqual(d.flow.step, .review)
        XCTAssertEqual(d.host.uacPrompts, 0)
        XCTAssertFalse(d.host.ranLines.contains { $0.elevated })
    }

    func testCancelStopsWaiting() {
        let d = makeDriver("A", kind: .check)
        d.send(.start)
        let fx = d.flow.handle(.cancel)
        XCTAssertEqual(fx, [.stopWaiting, .finished])
        XCTAssertEqual(d.flow.step, .cancelled)
        XCTAssertEqual(d.flow.handle(.userChose(.startAutomatic)), [])
    }

    func testReadsNeverElevateAndClearStaleMarkers() {
        let d = makeDriver("A", kind: .check)
        d.host.share[HT.Files.readDone] = Data() // stale from an earlier run
        d.host.share[HT.Files.readResult] = Data("{\"stale\":true}".utf8)
        d.host.runsReads = false
        start(d)
        XCTAssertEqual(d.flow.step, .readFailed(.timeout), "a stale q.done must not count")
        XCTAssertFalse(d.host.ranLines.contains { $0.elevated })
    }
}

extension String {
    var withHive: String { "HKLM\\" + self }
}

extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var s = Set<Element>()
        return filter { s.insert($0).inserted }
    }
}
