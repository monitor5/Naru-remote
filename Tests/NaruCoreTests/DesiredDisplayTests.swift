import XCTest
@testable import NaruCore

/// `DesiredDisplay.compute` against `SessionWindowController.desiredDisplay` at 84f2036. The
/// table was printed by a verbatim copy of the old method; an equivalence run over 43 008
/// combinations matched it before it was replaced.
final class DesiredDisplayTests: XCTestCase {
    typealias Row = (sizing: DisplaySettings.Sizing, retina: Bool, scale: Int, policy: DisplaySettings.LargeDesktopPolicy,
                     backing: Double, w: Double, h: Double, demoted: Bool, hevc: Bool,
                     ew: Int, eh: Int, desktop: Int, device: Int)

    static let golden: [Row] = [
        (.followWindow, true, 0, .nativeResolution, 2.0, 1512.0, 945.0, false, false, 3024, 1890, 200, 180),
        (.followWindow, true, 0, .nativeResolution, 2.0, 2056.0, 1291.0, false, false, 4112, 2582, 200, 180),
        (.followWindow, true, 0, .preferH264, 2.0, 2056.0, 1291.0, false, false, 3856, 2422, 200, 180),
        (.followWindow, true, 0, .preferH264, 2.0, 2056.0, 1291.0, false, true, 4112, 2582, 200, 180),
        (.followWindow, true, 0, .preferH264, 2.0, 2056.0, 1291.0, true, false, 2056, 1291, 100, 100),
        (.followWindow, true, 0, .nativeResolution, 1.0, 1920.0, 1080.0, false, false, 1920, 1080, 100, 100),
        (.followWindow, false, 0, .nativeResolution, 2.0, 1512.0, 945.0, false, false, 1512, 945, 100, 100),
        (.followWindow, true, 150, .nativeResolution, 2.0, 1512.0, 945.0, false, false, 3024, 1890, 150, 100),
        (.followWindow, true, 600, .nativeResolution, 2.0, 1512.0, 945.0, false, false, 3024, 1890, 500, 180),
        (.followWindow, true, 50, .nativeResolution, 1.0, 1512.0, 945.0, false, false, 1512, 945, 100, 100),
        (.followWindow, true, 0, .nativeResolution, 2.0, 50.0, 40.0, false, false, 200, 200, 200, 180),
        (.followWindow, true, 0, .nativeResolution, 2.0, 5000.0, 4000.0, false, false, 8192, 8000, 200, 180),
        (.followWindow, true, 0, .nativeResolution, 2.0, 1000.5, 700.25, false, false, 2000, 1401, 200, 180),
        (.followWindow, true, 0, .nativeResolution, 1.5, 1001.0, 701.0, false, false, 1502, 1052, 100, 100),
        (.fixed, true, 0, .preferH264, 2.0, 999.0, 999.0, false, false, 4112, 2583, 200, 180),
        (.fixed, true, 0, .nativeResolution, 1.0, 999.0, 999.0, true, false, 4112, 2583, 100, 100),
    ]

    func testGolden() {
        for (i, r) in Self.golden.enumerated() {
            var d = DisplaySettings()
            d.sizing = r.sizing; d.useRetinaResolution = r.retina; d.remoteScalePercent = r.scale; d.largeDesktopPolicy = r.policy
            if r.sizing == .fixed { d.fixedWidth = 4112; d.fixedHeight = 2583 }
            let got = DesiredDisplay.compute(d, backingScale: r.backing, viewWidth: r.w, viewHeight: r.h,
                                             retinaDemoted: r.demoted, hevcSession: r.hevc)
            XCTAssertEqual(got, RemoteDisplay(width: r.ew, height: r.eh, desktopScale: r.desktop, deviceScale: r.device), "row \(i)")
        }
    }

    /// The HEVC question costs a stats snapshot: it is asked only where the envelope can apply.
    func testHEVCAskedOnlyForPreferH264FollowWindow() {
        for sizing in DisplaySettings.Sizing.allCases {
            for policy in DisplaySettings.LargeDesktopPolicy.allCases {
                var d = DisplaySettings()
                d.sizing = sizing; d.largeDesktopPolicy = policy
                var asked = false
                _ = DesiredDisplay.compute(d, backingScale: 2, viewWidth: 100, viewHeight: 100, retinaDemoted: false,
                                           hevcSession: { asked = true; return false }())
                XCTAssertEqual(asked, sizing == .followWindow && policy == .preferH264)
            }
        }
    }
}
