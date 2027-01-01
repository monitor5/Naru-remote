import XCTest
@testable import NaruCore

/// `PromptQueue` (architecture.md §6 latent bug 12): a second prompt waits for the first sheet
/// instead of being rejected.
final class PromptQueueTests: XCTestCase {
    /// The reported case: a certificate prompt during the credential sheet is shown after it.
    func testCertificateDuringCredentialSheetWaits() {
        var q = PromptQueue<String>()
        XCTAssertTrue(q.offer("credentials"))
        XCTAssertFalse(q.offer("certificate")) // queued, not rejected
        XCTAssertEqual(q.waitingCount, 1)
        XCTAssertEqual(q.finished(), "certificate")
        XCTAssertTrue(q.isShowing)
        XCTAssertNil(q.finished())
        XCTAssertFalse(q.isShowing)
        XCTAssertTrue(q.offer("next")) // idle again: shown at once
    }

    func testArrivalOrder() {
        var q = PromptQueue<Int>()
        XCTAssertTrue(q.offer(1))
        XCTAssertFalse(q.offer(2))
        XCTAssertFalse(q.offer(3))
        XCTAssertEqual(q.finished(), 2)
        XCTAssertFalse(q.offer(4))
        XCTAssertEqual(q.finished(), 3)
        XCTAssertEqual(q.finished(), 4)
        XCTAssertNil(q.finished())
    }

    /// Reconnect / teardown: the waiting prompts are returned for their abort replies, and the
    /// queue is idle afterwards; a late `finished` from the torn-down sheet shows nothing.
    func testAbortAllReturnsWaitingAndResets() {
        var q = PromptQueue<String>()
        _ = q.offer("a")
        _ = q.offer("b")
        _ = q.offer("c")
        XCTAssertEqual(q.abortAll(), ["b", "c"])
        XCTAssertFalse(q.isShowing)
        XCTAssertNil(q.finished())
        XCTAssertEqual(q.abortAll(), [])
        XCTAssertTrue(q.offer("d"))
    }

    /// A prompt handed out by `finished` but not shown yet when everything is aborted is stale:
    /// the generation tells the caller not to show it (nor advance the new queue state).
    func testGenerationMarksHandedOutPromptStale() {
        var q = PromptQueue<String>()
        _ = q.offer("a")
        _ = q.offer("b")
        let handedOut = q.finished()
        let gen = q.generation
        XCTAssertEqual(handedOut, "b")
        XCTAssertEqual(q.abortAll(), [])
        XCTAssertNotEqual(q.generation, gen)
        XCTAssertTrue(q.offer("from the new session"))
        XCTAssertTrue(q.isShowing)
    }

    func testFinishedWhenIdleIsHarmless() {
        var q = PromptQueue<String>()
        XCTAssertNil(q.finished())
        XCTAssertTrue(q.offer("a"))
    }
}
