import XCTest
@testable import NaruSession

/// RDPSession hands the engine's `naru_rect` array to the renderer as `DirtyRect` by rebinding
/// the pointer: the two must stay layout-identical.
final class DirtyRectLayoutTests: XCTestCase {
    func testDirtyRectHasTheLayoutOfNaruRect() {
        XCTAssertTrue(RDPSession.dirtyRectMatchesEngine)
    }
}
