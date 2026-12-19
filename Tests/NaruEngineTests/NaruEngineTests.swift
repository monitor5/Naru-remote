import XCTest
import NaruEngineTestCases

/// Runs the facade's C/ObjC test cases (Tests/NaruEngineTestCases). Each case prints its own
/// per-check FAIL lines to stdout; here only the totals are asserted.
final class NaruEngineTests: XCTestCase {
    private func run(_ name: String, minChecks: Int, _ body: (UnsafeMutablePointer<Int32>) -> Int32) {
        var checks: Int32 = 0
        let failures = body(&checks)
        XCTAssertEqual(failures, 0, "\(name): \(failures) of \(checks) checks failed (see FAIL lines above)")
        XCTAssertGreaterThanOrEqual(Int(checks), minChecks, "\(name): fewer checks ran than before the move")
    }

    func testInputRing() { run("input ring", minChecks: 33, naru_test_input_ring) }
    func testHeldInputCarriedToNewSession() { run("held input", minChecks: 20, naru_test_held_input) }
    func testMonitors() { run("monitors", minChecks: 40, naru_test_monitors) }
    func testClipConvert() { run("clip convert", minChecks: 184, naru_test_clip_convert) }
    func testReconnectPolicy() { run("reconnect policy", minChecks: 24, naru_test_reconnect_policy) }
    func testLivenessVerdict() { run("liveness verdict", minChecks: 44, naru_test_liveness_verdict) }
}
