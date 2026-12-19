import XCTest
@testable import NaruCore
@testable import NaruHostTuning

typealias HT = HostTuning

let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

func fixtureData(_ name: String) -> Data {
    try! Data(contentsOf: testsDir.appendingPathComponent("Fixtures/\(name).json"))
}

func fixtureObject(_ name: String) -> [String: Any] {
    try! JSONSerialization.jsonObject(with: fixtureData(name)) as! [String: Any]
}

func facts(_ name: String) -> HT.Facts { try! HT.parseFacts(fixtureData(name)) }

/// Compares with Golden/<name>; UPDATE_GOLDEN=1 rewrites it.
func assertGolden(_ text: String, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
    let url = testsDir.appendingPathComponent("Golden/\(name)")
    if ProcessInfo.processInfo.environment["UPDATE_GOLDEN"] == "1" {
        try! text.write(to: url, atomically: true, encoding: .utf8)
        return
    }
    guard let expected = try? String(contentsOf: url, encoding: .utf8) else {
        XCTFail("missing golden \(name) (run with UPDATE_GOLDEN=1)", file: file, line: line)
        return
    }
    XCTAssertEqual(text, expected, "golden \(name) differs", file: file, line: line)
}

final class GeneratorTests: XCTestCase {
    func testReadScriptGolden() {
        assertGolden(HT.readScript(practice: false), "q.ps1")
        assertGolden(HT.readScript(practice: true), "q-practice.ps1")
        assertGolden(HT.readRunLine(share: HT.shareName).text + "\n", "read-runline.txt")
    }

    func testReadScriptIsStdinSafeAsciiAndReadOnly() {
        for practice in [false, true] {
            let s = HT.readScript(practice: practice)
            XCTAssertTrue(s.unicodeScalars.allSatisfy { $0.value < 128 }, "script must be ASCII (stdin uses the OEM code page)")
            for line in s.components(separatedBy: "\r\n") where !line.isEmpty && !line.hasPrefix("#") {
                XCTAssertTrue(balanced(line), "each statement must be complete on one line: \(line.prefix(80))")
            }
            let lower = s.lowercased()
            for forbidden in ["executionpolicy", "set-itemproperty", "new-itemproperty", "remove-item", "reg add", "reg delete",
                              "setvalue(", "deletevalue", "createsubkey", "opensubkey('", "invoke-webrequest", "start-process",
                              "set-netfirewall", "-encodedcommand"] where forbidden != "opensubkey('" {
                XCTAssertFalse(lower.contains(forbidden), "read script must not contain \(forbidden)")
            }
            // registry keys are opened read-only: OpenSubKey with one argument only
            XCTAssertFalse(s.contains("OpenSubKey($p[1], $true)"))
            XCTAssertTrue(s.contains("New-Object System.Text.UTF8Encoding($false)"), "UTF-8 without BOM")
            XCTAssertTrue(s.contains("-Depth 6"))
            XCTAssertTrue(s.hasSuffix("exit\r\n"))
        }
        XCTAssertTrue(HT.readScript(practice: true).contains(#"Software\NaruSetupTest\Policy|AVC444ModePreferred"#))
        XCTAssertFalse(HT.readScript(practice: false).contains(#"NaruSetupTest\Policy|"#))
    }

    /// Braces, parentheses and quotes balanced on a line (PowerShell -Command - runs line by line).
    func balanced(_ line: String) -> Bool {
        var depth = 0
        var inSingle = false
        var inDouble = false
        var prev: Character = " "
        for ch in line {
            if inSingle { if ch == "'" { inSingle = false }; prev = ch; continue }
            if inDouble { if ch == "\"" && prev != "`" { inDouble = false }; prev = ch; continue }
            switch ch {
            case "'": inSingle = true
            case "\"": inDouble = true
            case "{", "(", "[": depth += 1
            case "}", ")", "]": depth -= 1; if depth < 0 { return false }
            default: break
            }
            prev = ch
        }
        return depth == 0 && !inSingle && !inDouble
    }

    func testRunLinesFit259() {
        for share in [HT.shareName, "Naru-Setup-123456789"] {
            XCTAssertLessThanOrEqual(HT.readRunLine(share: share).text.count, 259)
        }
        for practice in [false, true] {
            let f = facts("D") // nothing set: every item has changes
            let changes = HT.catalog.flatMap { item in
                item.practicePath(practice).map { HT.Change(item: item.id, ref: $0.ref, from: f.value($0.ref) ?? .absent, to: .dword($0.data)) }
            }
            let plan = HT.applyPlan(changes: changes, share: HT.shareName, practice: practice)
            XCTAssertEqual(plan.runLines.count, 1)
            for l in plan.runLines + plan.directLines {
                XCTAssertLessThanOrEqual(l.text.count, 259, l.text)
                XCTAssertTrue(l.fitsRunDialog)
            }
            XCTAssertEqual(plan.runLines[0].elevated, !practice, "HKLM needs elevation, practice (HKCU) does not")
            // every reg command appears in exactly one direct line
            let joined = plan.directLines.map(\.text).joined(separator: "\n")
            for r in plan.regCommands { XCTAssertTrue(joined.contains(r)) }
            XCTAssertGreaterThan(plan.directLines.count, 1)
            // undo of everything also fits
            let undo = changes.map { HT.Change(item: $0.item, ref: $0.ref, from: $0.to, to: .absent) }
            for l in HT.applyPlan(changes: undo, share: HT.shareName, practice: practice).directLines {
                XCTAssertLessThanOrEqual(l.text.count, 259)
            }
        }
    }

    func testApplyPlanGoldenHEVC() {
        let f = facts("A")
        let recs = HT.recommendations(facts: f, observation: nil, goal: .balanced)
        let hevc = recs.first { $0.item == .hevc }!
        XCTAssertEqual(hevc.changes.count, 2)
        let plan = HT.applyPlan(changes: hevc.changes, share: HT.shareName, practice: false)
        assertGolden(String(decoding: plan.files[HT.Files.applyScript]!, as: UTF8.self), "apply-hevc.cmd")
        assertGolden((plan.runLines + plan.directLines).map { "\($0.elevated ? "elevated" : "normal") \($0.text)" }
            .joined(separator: "\n") + "\n", "apply-hevc-lines.txt")
        let cmd = String(decoding: plan.files[HT.Files.applyScript]!, as: UTF8.self)
        XCTAssertTrue(cmd.contains("\r\n"), "CRLF")
        // apply.cmd contains only reg.exe, marker writes, set/rem/echo off
        for line in cmd.components(separatedBy: "\r\n") where !line.isEmpty {
            XCTAssertTrue(line == "@echo off" || line.hasPrefix("rem ") || line.hasPrefix("set \"S=") || line.hasPrefix(">")
                || line.hasPrefix("reg add ") || line.hasPrefix("reg delete "), line)
        }
        XCTAssertEqual(plan.regCommands, [
            #"reg add "HKLM\System\CurrentControlSet\Control\Terminal Server" /v AllowReverseConnectGraphicsCaps /t REG_DWORD /d 1 /f"#,
            #"reg add "HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services" /v HEVCModePreferred /t REG_DWORD /d 1 /f"#,
        ], "the same commands the orchestrator ran by hand on 2026-12-17 (Tools/winhost/README.md)")
    }

    func testUndoRestoresExactly() {
        let ref1 = HT.ValueRef(.hklm, HT.Keys.policy, "HEVCModePreferred")
        let ref2 = HT.ValueRef(.hklm, HT.Keys.policy, "ImageQuality")
        let r = HT.Record(hostKey: "h:3389", computerName: nil, date: Date(), practice: false, entries: [
            .init(item: .hevc, ref: ref1, before: .absent, after: .dword(1), verification: .matched),
            .init(item: .imageQuality, ref: ref2, before: .dword(4), after: .dword(2), verification: .matched),
        ])
        let undo = HT.undoChanges(for: r)
        XCTAssertEqual(undo.map(\.to), [.dword(4), .absent], "newest first; absent → delete")
        let plan = HT.applyPlan(changes: undo, share: HT.shareName, practice: false)
        XCTAssertEqual(plan.regCommands, [
            #"reg add "HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services" /v ImageQuality /t REG_DWORD /d 4 /f"#,
            #"reg delete "HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services" /v HEVCModePreferred /f"#,
        ])
        // a write that never happened is not "undone"
        var r2 = r
        r2.entries[0].verification = .mismatch
        r2.entries[0].observed = .absent
        XCTAssertEqual(HT.undoChanges(for: r2).count, 1)
    }

    func testApplyLogParse() {
        let log = Data("naru-apply 1\r\nadd 0 HKLM\\A\\B\r\ndelete 1 HKLM\\C D\\E\r\n".utf8)
        XCTAssertEqual(HT.parseApplyLog(log), [#"HKLM\A\B"#: 0, #"HKLM\C D\E"#: 1])
    }
}

final class FactsTests: XCTestCase {
    func testFixtureAParsesAndClassifies() throws {
        let f = facts("A")
        XCTAssertEqual(f.os.build, 26300)
        XCTAssertEqual(f.os.ubr, 10251)
        XCTAssertEqual(f.computerName, "DAUSE-PC")
        XCTAssertEqual(f.realGPUs.map(\.name), ["AMD Radeon 780M Graphics"])
        XCTAssertEqual(f.hardwareEncoderName, "AMDh264Encoder")
        XCTAssertEqual(f.lastGraphicsVersion, "0xA0701")
        XCTAssertEqual(f.value(HT.ValueRef(.hklm, HT.Keys.policy, "AVC444ModePreferred")), .dword(1))
        XCTAssertEqual(f.value(HT.ValueRef(.hklm, HT.Keys.policy, "HEVCModePreferred")), .absent)
        XCTAssertEqual(f.adminMember, true)
        XCTAssertEqual(f.elevated, false)
        XCTAssertEqual(f.windowsLabel, "Windows 11 Pro 26300.10251")
        XCTAssertEqual(HT.classify(f), .a)
        XCTAssertTrue(HT.blockReasons(f).isEmpty)
    }

    func testClassesBtoF() {
        XCTAssertEqual(HT.classify(facts("B")), .b)
        XCTAssertEqual(HT.classify(facts("C")), .c)
        XCTAssertEqual(HT.classify(facts("D")), .d)
        XCTAssertEqual(HT.classify(facts("E")), .e)
        XCTAssertEqual(HT.blockReasons(facts("E")), [.domainJoined, .mdmManaged])
        XCTAssertEqual(HT.hardwareClass(facts("E")), .a)
        XCTAssertEqual(HT.classify(facts("F")), .f)
        XCTAssertTrue(HT.blockReasons(facts("F")).contains(.homeEdition))
    }

    func testRoundTripCodable() throws {
        for name in ["A", "B", "C", "D", "E", "F"] {
            let f = facts(name)
            let data = try JSONEncoder().encode(f)
            XCTAssertEqual(try JSONDecoder().decode(HT.Facts.self, from: data), f, name)
        }
    }

    func testTolerantParsing() throws {
        // PowerShell 5.1 quirks: one-element arrays unwrapped, numbers as text, negative DWORD, BOM.
        let json = #"{"os":{"build":"26100","edition":"Professional"},"gpus":{"name":"NVIDIA RTX 4060","vendor":"NVIDIA"},"cpus":{"name":"x","cores":"6"},"values":{"id":"HKLM\\K\\V","exists":true,"kind":"DWord","data":-1},"events":{"id":170,"props":"1"},"unknownField":[1,2]}"#
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data(json.utf8))
        let f = try HT.parseFacts(data)
        XCTAssertEqual(f.os.build, 26100)
        XCTAssertEqual(f.gpus.map(\.name), ["NVIDIA RTX 4060"])
        XCTAssertEqual(f.totalCores, 6)
        XCTAssertEqual(f.values[#"HKLM\K\V"#], .dword(0xFFFF_FFFF))
        XCTAssertTrue(f.hardwareEncoderSeen)
        // missing everything: still parses
        let empty = try HT.parseFacts(Data("{}".utf8))
        XCTAssertNil(empty.os.build)
        XCTAssertEqual(HT.classify(empty), .d)
        XCTAssertThrowsError(try HT.parseFacts(Data("not json".utf8)))
        XCTAssertThrowsError(try HT.parseFacts(Data("[1]".utf8)))
        // error entries are unreadable, never absent
        let e = try HT.parseFacts(Data(#"{"values":[{"id":"HKLM\\K\\V","exists":false,"error":"denied"}]}"#.utf8))
        XCTAssertEqual(e.values[#"HKLM\K\V"#], .unreadable("denied"))
    }

    func testISODates() {
        XCTAssertNotNil(HT.parseISO("2026-12-17T10:44:50.1234567Z"))
        XCTAssertNotNil(HT.parseISO("2026-12-17T10:44:50Z"))
    }
}

final class RecommendationTests: XCTestCase {
    func states(_ name: String, goal: OptimizationGoal = .balanced, obs: HT.SessionObservation? = nil) -> [HT.ItemID: HT.ItemState] {
        Dictionary(uniqueKeysWithValues: HT.recommendations(facts: facts(name), observation: obs, goal: goal).map { ($0.item, $0.state) })
    }

    func testUserPCAlreadyOptimized() {
        // design §8: the user's PC must show the A-items as already applied.
        let s = states("A", obs: HT.SessionObservation(desktopWidth: 1920, desktopHeight: 1080))
        XCTAssertEqual(s[.hwgpu], .applied)
        XCTAssertEqual(s[.hwenc], .applied)
        XCTAssertEqual(s[.avc444], .applied)
        XCTAssertEqual(s[.fps60], .applied)
        XCTAssertEqual(s[.udp], .applied, "SelectTransport absent = UDP or TCP")
        XCTAssertEqual(s[.compression], .applied, "MaxCompressionLevel 3 is set")
        XCTAssertEqual(s[.hevc], .optional, "1080p: HEVC not needed")
        XCTAssertEqual(s[.imageQuality], .optional)
        // a display above 4096×2304 makes HEVC recommended
        let big = states("A", obs: HT.SessionObservation(desktopWidth: 4112, desktopHeight: 2582))
        XCTAssertEqual(big[.hevc], .recommended)
        XCTAssertEqual(states("A", goal: .sharp)[.imageQuality], .recommended)
    }

    func testClassRules() {
        let b = states("B")
        XCTAssertEqual(b[.hwgpu], .applied, "absent on a client edition = hardware renderer (ADMX)")
        XCTAssertEqual(b[.hwenc], .recommended)
        XCTAssertEqual(b[.avc444], .optional, "battery")
        XCTAssertEqual(b[.fps60], .optional, "battery / encoder unconfirmed")
        XCTAssertEqual(b[.hevc], .optional)
        let c = states("C")
        XCTAssertEqual(c[.hwgpu], .applied)
        XCTAssertEqual(c[.hwenc], .notApplicable(.noGPU))
        XCTAssertEqual(c[.avc444], .optional)
        XCTAssertEqual(c[.fps60], .optional)
        XCTAssertEqual(c[.hevc], .notApplicable(.buildTooOld))
        XCTAssertEqual(c[.udp], .recommended, "SelectTransport = 1 (TCP only)")
        let d = states("D")
        XCTAssertEqual(d[.avc444], .notApplicable(.lowSpecHost))
        XCTAssertEqual(d[.fps60], .notApplicable(.lowSpecHost))
        XCTAssertEqual(d[.compression], .notApplicable(.lowSpecHost))
        for (_, st) in states("E") { XCTAssertEqual(st, .blocked([.domainJoined, .mdmManaged])) }
        for (_, st) in states("F") {
            guard case .blocked(let r) = st else { return XCTFail() }
            XCTAssertTrue(r.contains(.homeEdition))
        }
    }

    func testPendingRestart() {
        let f = facts("A")
        let ref = HT.ValueRef(.hklm, HT.Keys.winStations, "DWMFRAMEINTERVAL")
        let rec = HT.Record(hostKey: "h", computerName: nil, date: HT.parseISO(f.lastBoot)!.addingTimeInterval(60), practice: false,
                            entries: [.init(item: .fps60, ref: ref, before: .absent, after: .dword(15), verification: .matched)])
        let s = HT.recommendations(facts: f, observation: nil, goal: .balanced, records: [rec])
        XCTAssertEqual(s.first { $0.item == .fps60 }?.state, .pendingRestart)
    }
}

final class DiagnoseTests: XCTestCase {
    func ids(_ o: HT.SessionObservation) -> [HT.FindingID] { HT.diagnose(observation: o).map(\.id) }

    func testFindings() {
        XCTAssertEqual(ids(.init(gfxCapsVersion: 0xA0701, codec: "ClearCodec", desktopWidth: 4112, desktopHeight: 2582)), [.noHEVCForLargeDesktop])
        XCTAssertEqual(ids(.init(gfxCapsVersion: 0xB0200, codec: "HEVC", hardwareDecode: true, desktopWidth: 4112, desktopHeight: 2582)), [.hevcActive])
        XCTAssertEqual(ids(.init(gfxCapsVersion: 0xA0701, codec: "AVC420", desktopWidth: 1920, desktopHeight: 1080)), [.avc444Off])
        XCTAssertEqual(ids(.init(gfxCapsVersion: 0xA0701, codec: "AVC444v2", fpsWhileMoving: 30, decodeMs: 4)), [.fpsCappedAt30])
        XCTAssertEqual(ids(.init(codec: "AVC444v2", fpsWhileMoving: 12, decodeMs: 3, rttMs: 10)), [.softwareEncoding])
        XCTAssertEqual(ids(.init(codec: "AVC444v2", rttMs: 140, transport: .tcp)), [.poorLink, .udpMayHelp])
        XCTAssertEqual(ids(.init(codec: "AVC444v2", hardwareDecode: false)), [.softwareDecode])
        XCTAssertEqual(ids(.init(gfxCapsVersion: 0xA0701, codec: "AVC444v2", hardwareDecode: true, fpsWhileMoving: 72, decodeMs: 4,
                                 rttMs: 12, transport: .udp, desktopWidth: 1920, desktopHeight: 1080)), [])
        // H.264 envelope
        XCTAssertFalse(HT.exceedsH264Envelope(width: 4096, height: 2304))
        XCTAssertTrue(HT.exceedsH264Envelope(width: 4112, height: 2582))
        XCTAssertTrue(HT.exceedsH264Envelope(width: 3840, height: 2560))
    }
}

final class OptimizerTests: XCTestCase {
    func testCustomAndAutoAdjustOff() {
        var p = ConnectionProfile(host: "x")
        p.performance.codec = .progressive
        let e = NaruOptimizer.effective(profile: p, context: .init())
        XCTAssertEqual(e.performance, p.performance, "auto-adjust off: untouched")
        p.optimization.autoAdjust = true
        p.optimization.goal = .custom
        XCTAssertEqual(NaruOptimizer.effective(profile: p, context: .init()).performance, p.performance)
    }

    func testPresets() {
        var p = ConnectionProfile(host: "x")
        p.optimization.autoAdjust = true
        p.optimization.goal = .balanced
        var e = NaruOptimizer.effective(profile: p, context: .init(desktopWidth: 1920, desktopHeight: 1080))
        XCTAssertEqual(e.performance.codec, .avc444)
        XCTAssertEqual(e.largeDesktopPolicy, .preferH264)
        e = NaruOptimizer.effective(profile: p, context: .init(hostSendsHEVC: true, desktopWidth: 4112, desktopHeight: 2582))
        XCTAssertEqual(e.performance.codec, .hevc)
        XCTAssertEqual(e.largeDesktopPolicy, .nativeResolution)
        // balanced follows the host: class D → low spec; bad link → smooth
        e = NaruOptimizer.effective(profile: p, context: .init(hostClass: .d))
        XCTAssertEqual(e.goal, .lowSpec)
        XCTAssertEqual(e.performance.codec, .avc444)
        XCTAssertFalse(e.performance.wallpaper)
        e = NaruOptimizer.effective(profile: p, context: .init(observation: .init(rttMs: 150)))
        XCTAssertEqual(e.goal, .smooth)
        XCTAssertEqual(e.performance.frameInterpolation, .auto)
        p.optimization.goal = .sharp
        e = NaruOptimizer.effective(profile: p, context: .init(hostClass: .d))
        XCTAssertEqual(e.goal, .sharp, "an explicit goal wins")
        XCTAssertEqual(e.performance.codec, .avc444)
        // UDP is never changed by a goal
        for g in OptimizationGoal.allCases {
            p.optimization.goal = g
            p.performance.udpTransport = true
            XCTAssertTrue(NaruOptimizer.effective(profile: p, context: .init()).performance.udpTransport)
        }
    }

    func testProfileDecodesWithoutOptimization() throws {
        let p = ConnectionProfile(host: "h")
        var obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as! [String: Any]
        obj["optimization"] = nil
        let q = try JSONDecoder().decode(ConnectionProfile.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertEqual(q.optimization, OptimizationSettings())
        XCTAssertEqual(q.optimization.goal, .balanced)
        XCTAssertTrue(q.optimization.notifyOnConnect)
        XCTAssertFalse(q.optimization.autoAdjust)
        obj["optimization"] = ["goal": "weird"]
        let r = try JSONDecoder().decode(ConnectionProfile.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertEqual(r.optimization.goal, .balanced)
    }
}

final class StoreTests: XCTestCase {
    func testStoreRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ht-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HostTuningStore(directory: dir)
        let key = HT.hostKey(host: "Host.Example", port: 3389)
        XCTAssertEqual(key, "host.example:3389")
        store.saveFacts(facts("A"), hostKey: key)
        var r = HT.Record(hostKey: key, computerName: "X", date: Date(timeIntervalSince1970: 1_000_000), practice: true, entries: [])
        store.save(record: r)
        r.undone = Date(timeIntervalSince1970: 2_000_000)
        store.save(record: r)
        let file = HostTuningStore(directory: dir).load(hostKey: key)
        XCTAssertEqual(file.facts, facts("A"))
        XCTAssertEqual(file.records.count, 1)
        XCTAssertEqual(file.records[0].undone, Date(timeIntervalSince1970: 2_000_000))
        XCTAssertTrue(file.activeRecords.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("host.example_3389.json").path))
    }
}

/// Runs a `q.json` read from a real host through the model (set NARU_REAL_QJSON to its path).
final class RealHostFileTests: XCTestCase {
    func testRealHostFile() throws {
        guard let path = ProcessInfo.processInfo.environment["NARU_REAL_QJSON"] else { throw XCTSkip("no file") }
        let f = try HT.parseFacts(Data(contentsOf: URL(fileURLWithPath: path)))
        print("REAL class=\(HT.classify(f)) block=\(HT.blockReasons(f)) hwenc=\(f.hardwareEncoderName ?? "-") gfx=\(f.lastGraphicsVersion ?? "-") label=\(f.windowsLabel)")
        for r in HT.recommendations(facts: f, observation: nil, goal: .balanced) {
            print("REAL \(r.item) \(r.state) changes=\(r.changes.count)")
        }
    }
}

/// Writes the plan files for the real-host steps B (practice) and C (one real item) into
/// NARU_PLAN_OUT/<step>/ (set by the orchestrator; skipped otherwise).
final class RealHostPlanTests: XCTestCase {
    func testEmitPlans() throws {
        guard let out = ProcessInfo.processInfo.environment["NARU_PLAN_OUT"] else { throw XCTSkip("no dir") }
        func emit(_ name: String, _ changes: [HT.Change], practice: Bool) throws {
            let dir = URL(fileURLWithPath: out).appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let plan = HT.applyPlan(changes: changes, share: HT.shareName, practice: practice)
            for (n, d) in plan.files { try d.write(to: dir.appendingPathComponent(n)) }
            let lines = plan.runLines.map { "\($0.elevated ? "elevated" : "normal")\t\($0.marker)\t\($0.text)" }
            try (lines.joined(separator: "\n") + "\n").write(to: dir.appendingPathComponent("LINES.txt"), atomically: true, encoding: .utf8)
        }
        let ids: [HT.ItemID] = [.avc444, .fps60]
        let practice = HT.catalog.filter { ids.contains($0.id) }.flatMap { item in
            item.practicePath(true).map { HT.Change(item: item.id, ref: $0.ref, from: .absent, to: .dword($0.data)) }
        }
        try emit("b-apply", practice, practice: true)
        try emit("b-undo", practice.map { HT.Change(item: $0.item, ref: $0.ref, from: $0.to, to: .absent) }
                 + [HT.Change(item: .avc444, ref: HT.ValueRef(.hkcu, HT.practiceRoot, ""), from: .dword(0), to: .absent)], practice: true)
        let st = HT.ValueRef(.hklm, HT.Keys.policy, "SelectTransport")
        try emit("c-apply", [HT.Change(item: .udp, ref: st, from: .absent, to: .dword(2))], practice: false)
        try emit("c-undo", [HT.Change(item: .udp, ref: st, from: .dword(2), to: .absent)], practice: false)
    }
}

final class SelfTestSwitchTests: XCTestCase {
    func testSelfTestOffersSelectTransportOnly() {
        let f = facts("A")
        let all = HT.recommendations(facts: f, observation: nil, goal: .balanced)
        let before = all.first { $0.item == .udp }!
        HT.selfTestWritesAbsentDefault = true
        defer { HT.selfTestWritesAbsentDefault = false }
        let after = HT.recommendations(facts: f, observation: nil, goal: .balanced)
        let udp = after.first { $0.item == .udp }!
        XCTAssertTrue(before.changes.isEmpty)
        XCTAssertEqual(udp.changes.count, 1)
        XCTAssertEqual(udp.changes[0].ref.name, "SelectTransport")
        XCTAssertEqual(udp.changes[0].from, .absent)
        XCTAssertEqual(udp.changes[0].to, .dword(2))
        XCTAssertEqual(after.filter { $0.item != .udp }.map(\.changes), all.filter { $0.item != .udp }.map(\.changes))
    }
}
