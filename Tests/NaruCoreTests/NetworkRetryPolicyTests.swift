import XCTest
@testable import NaruCore

/// `NetworkRetryPolicy` against `SessionWindowController.scheduleNetworkRetry` at 32808a8:
/// 2, 4, 8, 16, 30 s, then nothing until a connect resets the count.
final class NetworkRetryPolicyTests: XCTestCase {
    func testDelaysThenGiveUp() {
        var p = NetworkRetryPolicy()
        var got: [TimeInterval?] = []
        var counts: [Int] = []
        for _ in 0..<7 {
            got.append(p.nextDelay())
            counts.append(p.retries)
        }
        XCTAssertEqual(got, [2, 4, 8, 16, 30, nil, nil])
        XCTAssertEqual(counts, [1, 2, 3, 4, 5, 5, 5]) // the log line's "automatic retry %d"
    }

    func testResetOnConnect() {
        var p = NetworkRetryPolicy()
        _ = p.nextDelay(); _ = p.nextDelay(); _ = p.nextDelay()
        p.reset()
        XCTAssertEqual(p.retries, 0)
        XCTAssertEqual(p.nextDelay(), 2)
        for _ in 0..<10 { _ = p.nextDelay() }
        XCTAssertNil(p.nextDelay())
        p.reset()
        XCTAssertEqual(p.nextDelay(), 2)
    }
}
