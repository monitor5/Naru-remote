import XCTest
@testable import NaruCore

final class LinkPolicyTests: XCTestCase {
    /// Real host 2026-12-17: TCP on a LAN, quiet desktop. Reported 512 → 4377 → 12 900 kbit/s
    /// while only a trickle flowed. None of these may read as a slow link.
    func testQuietDesktopOverTcpIsUnknownNotSlow() {
        for (reported, flowing) in [(512, 40), (4377, 300), (12_900, 900)] {
            let bw = LinkPolicy.trustedBandwidth(reportedKbps: reported, inKbps: flowing)
            XCTAssertEqual(bw, 0)
            XCTAssertFalse(LinkPolicy.isSlowLink(bandwidthKbps: bw, rttMs: 2))
            XCTAssertTrue(LinkPolicy.isFastLink(bandwidthKbps: bw, rttMs: 2))
            XCTAssertEqual(LinkPolicy.grade(rttMs: 2, bandwidthKbps: bw, fps: 60, decodeMs: 2.5), .good)
        }
    }
    /// A link that is really 4 Mbit/s: the stream fills it, so the figure is believed.
    func testSaturatedSlowLinkIsSlow() {
        let bw = LinkPolicy.trustedBandwidth(reportedKbps: 4000, inKbps: 3600)
        XCTAssertEqual(bw, 4000)
        XCTAssertTrue(LinkPolicy.isSlowLink(bandwidthKbps: bw, rttMs: 30))
        XCTAssertEqual(LinkPolicy.grade(rttMs: 30, bandwidthKbps: bw, fps: 30, decodeMs: 3), .poor)
    }
    func testHighFigureProvesCapacity() {
        XCTAssertEqual(LinkPolicy.trustedBandwidth(reportedKbps: 345_000, inKbps: 100), 345_000)
        XCTAssertEqual(LinkPolicy.trustedBandwidth(reportedKbps: 0, inKbps: 5000), 0)
    }
    func testBoundaries() {
        XCTAssertEqual(LinkPolicy.trustedBandwidth(reportedKbps: 8000, inKbps: 4000), 8000) // exactly half
        XCTAssertEqual(LinkPolicy.trustedBandwidth(reportedKbps: 8000, inKbps: 3999), 0)
        XCTAssertTrue(LinkPolicy.isSlowLink(bandwidthKbps: 0, rttMs: 151))
        XCTAssertFalse(LinkPolicy.isSlowLink(bandwidthKbps: 0, rttMs: 150))
        XCTAssertFalse(LinkPolicy.isFastLink(bandwidthKbps: 0, rttMs: 80))
        XCTAssertTrue(LinkPolicy.isSlowDecode(fps: 60, decodeMs: 14.1))
        XCTAssertFalse(LinkPolicy.isSlowDecode(fps: 60, decodeMs: 11.2)) // 4K AVC444, M1 Max
        XCTAssertFalse(LinkPolicy.isSlowDecode(fps: 5, decodeMs: 40))
        XCTAssertEqual(LinkPolicy.grade(rttMs: 90, bandwidthKbps: 0, fps: 60, decodeMs: 3), .fair)
        XCTAssertEqual(LinkPolicy.grade(rttMs: 10, bandwidthKbps: 15_000, fps: 60, decodeMs: 3), .fair)
    }
}
