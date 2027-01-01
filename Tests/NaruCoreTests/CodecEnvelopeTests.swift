import XCTest
@testable import NaruCore

/// `MultiMonitorLayout.fitCodecLimits` is the only copy of the H.264 envelope fit now. Golden
/// values were produced by the removed `SessionWindowController.fitCodecLimits` (32808a8),
/// which was the same code (diffed line by line, only the doc comment differed).
final class CodecEnvelopeTests: XCTestCase {
    func testGoldenFits() {
        let golden: [(Int, Int, Int, Int)] = [
            (4112, 2582, 3856, 2422),   // the built-in panel at 2x that ended a real H.264 session
            (4096, 2304, 4096, 2304),   // exactly 36 864 macroblocks
            (4096, 2305, 4094, 2304),
            (4097, 2000, 4096, 1999),
            (3840, 2160, 3840, 2160),
            (5120, 2880, 4096, 2304),
            (6016, 3384, 4096, 2304),
            (7680, 2160, 4096, 1152),
            (3456, 2234, 3456, 2234),
            (0, 100, 0, 100),
            (100, 0, 100, 0),
            (8192, 8192, 3072, 3072),
            (2560, 1600, 2560, 1600),
        ]
        for (w, h, ew, eh) in golden {
            let (fw, fh) = MultiMonitorLayout.fitCodecLimits(width: w, height: h)
            XCTAssertEqual([fw, fh], [ew, eh], "\(w)×\(h)")
        }
        XCTAssertEqual(MultiMonitorLayout.maxCodecWidth, 4096)
        XCTAssertEqual(MultiMonitorLayout.maxCodecMacroblocks, 36_864)
    }
}
