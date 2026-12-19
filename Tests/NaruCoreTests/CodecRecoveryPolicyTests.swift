import XCTest
@testable import NaruCore

/// `CodecRecoveryPolicy` with a fake clock, pinned to `SessionWindowController.noteVideoCodec` at
/// 3c82df5 (a randomized run of 120 000 ticks against a verbatim copy of the old code matched
/// every recovery, AV1 note, codec memory note and state field before the move).
final class CodecRecoveryPolicyTests: XCTestCase {
    static func v(failures: UInt64 = 0, run: UInt32 = 0, closed: UInt32 = 0, codec: String = "HEVC 4:2:0",
                  caps: UInt32 = 0x000A0600, failed: UInt32 = 0x10) -> VideoCodecSample {
        VideoCodecSample(capsVersion: caps, codec: codec, codecFailures: failures, failureRun: run,
                         gfxChannelClosed: closed, lastFailedCodec: failed, refreshRequests: 0)
    }

    func testConstants() {
        XCTAssertEqual(CodecRecoveryPolicy.minInterval, 60)
        XCTAssertEqual(CodecRecoveryPolicy.av1CodecID, 0x01)
        let p = CodecRecoveryPolicy()
        XCTAssertEqual(p.lastRecovery, -1000)
    }

    /// A failure run must still be open at two ticks in a row.
    func testTwoTicksInARow() {
        var p = CodecRecoveryPolicy()
        XCTAssertNil(p.tick(Self.v(failures: 3, run: 3), now: 100))
        XCTAssertEqual(p.codecFailuresSeen, 3)
        XCTAssertEqual(p.tick(Self.v(failures: 9, run: 9), now: 102), .recover(av1Failed: false))
        XCTAssertEqual([p.codecFailuresSeen, UInt64(p.gfxClosedSeen)], [0, 0])
        XCTAssertEqual(p.lastRecovery, 102)
        // a run that closed between the ticks starts over
        var q = CodecRecoveryPolicy()
        XCTAssertNil(q.tick(Self.v(failures: 3, run: 3), now: 100))
        XCTAssertNil(q.tick(Self.v(failures: 3, run: 0), now: 102))
        XCTAssertEqual(q.codecFailuresSeen, 0)
        XCTAssertNil(q.tick(Self.v(failures: 4, run: 1), now: 104))
        XCTAssertEqual(q.tick(Self.v(failures: 5, run: 2), now: 106), .recover(av1Failed: false))
        // failures counted but no run open at the first tick: codecFailuresSeen stays 0
        var r = CodecRecoveryPolicy()
        XCTAssertNil(r.tick(Self.v(failures: 0, run: 1), now: 0))   // run open but 0 failures counted
        XCTAssertNil(r.tick(Self.v(failures: 0, run: 1), now: 2))
    }

    func testGraphicsChannelClosed() {
        var p = CodecRecoveryPolicy()
        XCTAssertEqual(p.tick(Self.v(closed: 1), now: 10), .recover(av1Failed: false))
        XCTAssertEqual(p.gfxClosedSeen, 0)          // reset after a recovery: the same count fires again…
        XCTAssertNil(p.tick(Self.v(closed: 1), now: 20))   // …but only after 60 s
        XCTAssertEqual(p.gfxClosedSeen, 1)
        XCTAssertNil(p.tick(Self.v(closed: 1), now: 80))   // seen now: no new close
        XCTAssertEqual(p.tick(Self.v(closed: 2), now: 82), .recover(av1Failed: false))
    }

    /// At most once a minute (strictly more than 60 s).
    func testOncePerMinute() {
        var p = CodecRecoveryPolicy()
        XCTAssertEqual(p.tick(Self.v(closed: 1), now: 100), .recover(av1Failed: false))
        XCTAssertNil(p.tick(Self.v(closed: 2), now: 160))
        XCTAssertEqual(p.gfxClosedSeen, 2)
        XCTAssertEqual(p.tick(Self.v(closed: 3), now: 160.5), .recover(av1Failed: false))
        // the first recovery may happen at once (lastRecovery −1000)
        var q = CodecRecoveryPolicy()
        XCTAssertEqual(q.tick(Self.v(closed: 1), now: -939), .recover(av1Failed: false))
        var r = CodecRecoveryPolicy()
        XCTAssertNil(r.tick(Self.v(closed: 1), now: -940))
    }

    func testAV1() {
        var p = CodecRecoveryPolicy()
        _ = p.tick(Self.v(failures: 1, run: 1, codec: "AV1", failed: 0x01), now: 0)
        XCTAssertEqual(p.tick(Self.v(failures: 2, run: 2, codec: "AV1", failed: 0x01), now: 2), .recover(av1Failed: true))
        var q = CodecRecoveryPolicy()
        XCTAssertEqual(q.tick(Self.v(closed: 1, failed: 0x01), now: 0), .recover(av1Failed: true))  // last failure decides
    }

    func testRemembersCodec() {
        XCTAssertTrue(CodecRecoveryPolicy.remembersCodec(Self.v()))
        XCTAssertFalse(CodecRecoveryPolicy.remembersCodec(Self.v(caps: 0)))
        XCTAssertFalse(CodecRecoveryPolicy.remembersCodec(Self.v(codec: "")))
    }
}
