import XCTest
@testable import NaruCore
@testable import NaruSession

/// The real arrangement of the test Mac (2026-12-17), from NSScreen/CoreGraphics:
/// built-in Retina XDR 2056x1329 pt @2x 120 Hz (main, notch inset 38 pt),
/// 27USD35 1920x1080 pt @2x at (0,1329), MSI MP273U 1920x1080 pt @2x at (1920,1329).
let builtIn = LocalDisplay(id: 1, uuid: "37D8832A-2D66-02CA-B9F7-8F30A301B230",
                           frame: MMRect(x: 0, y: 0, width: 2056, height: 1329), topInset: 38, backingScale: 2,
                           physicalWidthMM: 344.70, physicalHeightMM: 222.82, isMain: true, name: "Built-in")
let lg = LocalDisplay(id: 3, uuid: "9690311C-F054-4032-AC23-E799A4B2D901",
                      frame: MMRect(x: 0, y: 1329, width: 1920, height: 1080), backingScale: 2,
                      physicalWidthMM: 598.38, physicalHeightMM: 330.51, name: "27USD35")
let msi = LocalDisplay(id: 5, uuid: "4508CAD6-13E9-42C3-A7E0-22D7322C95CD",
                       frame: MMRect(x: 1920, y: 1329, width: 1920, height: 1080), backingScale: 2,
                       physicalWidthMM: 598.38, physicalHeightMM: 340.77, name: "MSI MP273U")
let real = [builtIn, lg, msi]

func d(_ id: UInt32, _ x: Double, _ y: Double, _ w: Double, _ h: Double, scale: Double = 2, main: Bool = false,
       inset: Double = 0, rot: Int = 0, mm: (Double, Double) = (0, 0)) -> LocalDisplay {
    LocalDisplay(id: id, frame: MMRect(x: x, y: y, width: w, height: h), topInset: inset, backingScale: scale,
                 physicalWidthMM: mm.0, physicalHeightMM: mm.1, rotation: rot, isMain: main)
}

/// Invariants every layout must satisfy (MS-RDPBCGR 2.2.1.3.6, MS-RDPEDISP 2.2.2.2.1).
func assertValid(_ l: RemoteLayout, contiguous: Bool = true, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertFalse(l.monitors.isEmpty, file: file, line: line)
    XCTAssertEqual(l.monitors.filter(\.isPrimary).count, 1, "exactly one primary", file: file, line: line)
    XCTAssertTrue(l.monitors.first!.isPrimary, "primary first", file: file, line: line)
    XCTAssertEqual(l.primary!.rect.x, 0, file: file, line: line)
    XCTAssertEqual(l.primary!.rect.y, 0, file: file, line: line)
    XCTAssertLessThanOrEqual(l.monitors.count, 16, file: file, line: line)
    for m in l.monitors {
        XCTAssertEqual(m.rect.width % 2, 0, "even width \(m)", file: file, line: line)
        XCTAssertTrue((200...8192).contains(m.rect.width), "\(m)", file: file, line: line)
        XCTAssertTrue((200...8192).contains(m.rect.height), "\(m)", file: file, line: line)
        XCTAssertTrue((100...500).contains(m.desktopScale), file: file, line: line)
        XCTAssertTrue([100, 140, 180].contains(m.deviceScale), file: file, line: line)
        XCTAssertTrue(m.physicalWidthMM == 0 || (10...10_000).contains(m.physicalWidthMM), file: file, line: line)
        XCTAssertEqual(m.orientation, 0, file: file, line: line)
    }
    XCTAssertFalse(l.hasOverlap, "overlap in \(l.monitors)", file: file, line: line)
    if contiguous { XCTAssertTrue(l.isContiguous, "not contiguous: \(l.monitors)", file: file, line: line) }
    XCTAssertLessThanOrEqual(l.bounds.width, 32766, file: file, line: line)
    XCTAssertLessThanOrEqual(l.bounds.height, 32766, file: file, line: line)
    // bounds is the exact union
    XCTAssertEqual(l.bounds.x, l.monitors.map(\.rect.x).min(), file: file, line: line)
    XCTAssertEqual(l.bounds.maxY, l.monitors.map(\.rect.maxY).max(), file: file, line: line)
}

final class RealArrangementTests: XCTestCase {
    func testRealRetinaAvoidingNotch() {
        let l = MultiMonitorLayout.compute(displays: real)
        print("REAL retina:", l.monitors, "bounds", l.bounds)
        assertValid(l)
        XCTAssertEqual(l.monitors.map(\.displayID), [1, 3, 5])
        XCTAssertEqual(l.monitor(for: 1)!.rect, PixelRect(x: 0, y: 0, width: 4112, height: 2582))
        XCTAssertEqual(l.monitor(for: 3)!.rect, PixelRect(x: 0, y: -2160, width: 3840, height: 2160))
        XCTAssertEqual(l.monitor(for: 5)!.rect, PixelRect(x: 3840, y: -2160, width: 3840, height: 2160))
        XCTAssertEqual(l.bounds, PixelRect(x: 0, y: -2160, width: 7680, height: 4742))
        XCTAssertEqual(l.monitor(for: 1)!.desktopScale, 200)
        XCTAssertEqual(l.monitor(for: 1)!.deviceScale, 180)
        // physical size: notch band removed from the height (222.82 * 1291/1329)
        XCTAssertEqual(l.monitor(for: 1)!.physicalWidthMM, 345)
        XCTAssertEqual(l.monitor(for: 1)!.physicalHeightMM, 216)
        XCTAssertEqual(l.monitor(for: 3)!.physicalWidthMM, 598)
        XCTAssertEqual(l.totalArea, 4112 * 2582 + 2 * 3840 * 2160)
        XCTAssertTrue(l.warnings.isEmpty, "\(l.warnings)")
        // framebuffer placement: externals at the top, built-in below them
        XCTAssertEqual(l.framebufferRect(of: l.monitor(for: 3)!), PixelRect(x: 0, y: 0, width: 3840, height: 2160))
        XCTAssertEqual(l.framebufferRect(of: l.monitor(for: 1)!), PixelRect(x: 0, y: 2160, width: 4112, height: 2582))
    }

    func testRealUsingNotchAreaIsPlainMultiplication() {
        let l = MultiMonitorLayout.compute(displays: real, options: LayoutOptions(useNotchArea: true))
        assertValid(l)
        for m in l.monitors {
            let disp = real.first { $0.id == m.displayID }!
            // Cocoa -> y-down, times 2, primary (built-in, top at 1329) at 0
            XCTAssertEqual(m.rect.x, Int(disp.frame.x * 2))
            XCTAssertEqual(m.rect.y, Int((1329 - disp.frame.maxY) * 2))
            XCTAssertEqual(m.rect.width, Int(disp.frame.width * 2))
            XCTAssertEqual(m.rect.height, Int(disp.frame.height * 2))
        }
    }

    func testRealPointResolution() {
        let l = MultiMonitorLayout.compute(displays: real, options: LayoutOptions(retina: false))
        assertValid(l)
        XCTAssertEqual(l.monitor(for: 1)!.rect, PixelRect(x: 0, y: 0, width: 2056, height: 1291))
        XCTAssertEqual(l.monitor(for: 3)!.rect, PixelRect(x: 0, y: -1080, width: 1920, height: 1080))
        XCTAssertEqual(l.monitor(for: 5)!.rect, PixelRect(x: 1920, y: -1080, width: 1920, height: 1080))
        XCTAssertTrue(l.monitors.allSatisfy { $0.desktopScale == 100 && $0.deviceScale == 100 })
    }

    func testRealWithExternalPrimary() {
        let l = MultiMonitorLayout.compute(displays: real, options: LayoutOptions(primaryID: 5))
        print("REAL primary=MSI:", l.monitors, "bounds", l.bounds)
        assertValid(l)
        XCTAssertEqual(l.monitor(for: 5)!.rect, PixelRect(x: 0, y: 0, width: 3840, height: 2160))
        XCTAssertEqual(l.monitor(for: 3)!.rect, PixelRect(x: -3840, y: 0, width: 3840, height: 2160))
        XCTAssertEqual(l.monitor(for: 1)!.rect, PixelRect(x: -3840, y: 2160, width: 4112, height: 2582))
        XCTAssertEqual(l.bounds, PixelRect(x: -3840, y: 0, width: 7680, height: 4742))
    }

    func testRealSubsets() {
        let two = MultiMonitorLayout.compute(displays: [lg, msi])
        assertValid(two)
        XCTAssertEqual(two.monitors.map(\.rect), [PixelRect(x: 0, y: 0, width: 3840, height: 2160),
                                                  PixelRect(x: 3840, y: 0, width: 3840, height: 2160)])
        let one = MultiMonitorLayout.compute(displays: [builtIn])
        assertValid(one)
        XCTAssertEqual(one.bounds, PixelRect(x: 0, y: 0, width: 4112, height: 2582))
        // Built-in + MSI only: they touch over 136 pt (1920..2056)
        let bm = MultiMonitorLayout.compute(displays: [builtIn, msi])
        assertValid(bm)
        XCTAssertEqual(bm.monitor(for: 5)!.rect, PixelRect(x: 3840, y: -2160, width: 3840, height: 2160))
    }

    func testRealInputRoundTrip() {
        let l = MultiMonitorLayout.compute(displays: real)
        // top-left of the built-in usable area (just below the notch band)
        XCTAssertEqual(l.framebufferPoint(displayID: 1, viewX: 0, viewY: 0)!.x, 0)
        XCTAssertEqual(l.framebufferPoint(displayID: 1, viewX: 0, viewY: 0)!.y, 2160)
        XCTAssertEqual(l.framebufferPoint(displayID: 1, viewX: 2055.9, viewY: 1290.9)!.x, 4111)
        XCTAssertEqual(l.framebufferPoint(displayID: 1, viewX: 2055.9, viewY: 1290.9)!.y, 4741)
        XCTAssertEqual(l.framebufferPoint(displayID: 5, viewX: 0, viewY: 0)!.x, 3840)
        XCTAssertEqual(l.framebufferPoint(displayID: 5, viewX: 0, viewY: 0)!.y, 0)
        // out-of-view points are clamped to the monitor
        XCTAssertEqual(l.framebufferPoint(displayID: 3, viewX: -50, viewY: 5000)!.y, 2159)
        // inverse
        for (id, vx, vy) in [(UInt32(1), 100.25, 200.5), (3, 1919.5, 0.5), (5, 10, 1079.5)] {
            let fb = l.framebufferPoint(displayID: id, viewX: vx, viewY: vy)!
            let back = l.localPoint(framebufferX: fb.x, y: fb.y)!
            XCTAssertEqual(back.displayID, id)
            let m = l.monitor(for: id)!
            XCTAssertEqual(back.x, m.source.minX + vx, accuracy: 0.5)
            XCTAssertEqual(back.y, m.source.maxY - vy, accuracy: 0.5)
        }
        XCTAssertNil(l.localPoint(framebufferX: 5000, y: 3000)) // dead area right of the built-in
    }
}

final class SyntheticArrangementTests: XCTestCase {
    /// Uniform scale, no notch: the layout is the Cocoa arrangement flipped and multiplied.
    func checkMultiplication(_ ds: [LocalDisplay], primary: UInt32, scale: Int, file: StaticString = #filePath, line: UInt = #line) {
        let l = MultiMonitorLayout.compute(displays: ds, options: LayoutOptions(primaryID: primary))
        assertValid(l, file: file, line: line)
        let p = ds.first { $0.id == primary }!
        for m in l.monitors {
            let f = ds.first { $0.id == m.displayID }!.frame
            XCTAssertEqual(m.rect, PixelRect(x: Int((f.x - p.frame.x)) * scale, y: Int(p.frame.maxY - f.maxY) * scale,
                                             width: Int(f.width) * scale, height: Int(f.height) * scale), file: file, line: line)
        }
    }

    func testRightLeftAboveBelowUniform() {
        let p = d(1, 0, 0, 1512, 982, main: true)
        checkMultiplication([p, d(2, 1512, 0, 1920, 1080)], primary: 1, scale: 2)          // right, bottoms... tops differ
        checkMultiplication([p, d(2, -1920, -98, 1920, 1080)], primary: 1, scale: 2)       // left, bottom-aligned? no: offset
        checkMultiplication([p, d(2, -200, 982, 1920, 1080)], primary: 1, scale: 2)        // above
        checkMultiplication([p, d(2, 300, -1080, 1920, 1080)], primary: 1, scale: 2)       // below
    }

    func testNegativeOrigins() {
        let p = d(1, 0, 0, 1920, 1080, scale: 1, main: true)
        let l = MultiMonitorLayout.compute(displays: [p, d(2, -2560, -360, 2560, 1440, scale: 1), d(3, 0, 1080, 1920, 1080, scale: 1)])
        assertValid(l)
        XCTAssertEqual(l.monitor(for: 2)!.rect, PixelRect(x: -2560, y: 0, width: 2560, height: 1440))
        XCTAssertEqual(l.monitor(for: 3)!.rect, PixelRect(x: 0, y: -1080, width: 1920, height: 1080))
        XCTAssertEqual(l.bounds, PixelRect(x: -2560, y: -1080, width: 4480, height: 2520))
        XCTAssertEqual(l.framebufferRect(of: l.primary!), PixelRect(x: 2560, y: 1080, width: 1920, height: 1080))
    }

    func testLShapeThreeDisplays() {
        // A primary, B to its right, C below A (L), uniform 1x
        let ds = [d(1, 0, 0, 1920, 1080, scale: 1, main: true), d(2, 1920, 0, 1920, 1080, scale: 1), d(3, 0, -1080, 1920, 1080, scale: 1)]
        checkMultiplication(ds, primary: 1, scale: 1)
        // L shape with the corner display as primary, mixed scale
        let mixed = [d(1, 0, 0, 1920, 1080, scale: 2, main: true), d(2, 1920, 0, 1920, 1080, scale: 1), d(3, 0, -1080, 1920, 1080, scale: 1)]
        let l = MultiMonitorLayout.compute(displays: mixed)
        print("L mixed:", l.monitors)
        assertValid(l)
        XCTAssertEqual(l.monitor(for: 1)!.rect, PixelRect(x: 0, y: 0, width: 3840, height: 2160))
        XCTAssertEqual(l.monitor(for: 2)!.rect, PixelRect(x: 3840, y: 0, width: 1920, height: 1080))   // top-aligned kept
        XCTAssertEqual(l.monitor(for: 3)!.rect, PixelRect(x: 0, y: 2160, width: 1920, height: 1080))   // left-aligned kept
        XCTAssertEqual(l.monitor(for: 2)!.desktopScale, 100)
        XCTAssertEqual(l.monitor(for: 1)!.desktopScale, 200)
    }

    func testMixedScaleAlignment() {
        let mbp = d(1, 0, 0, 1728, 1117, scale: 2, main: true)                    // 3456 x 2234 px
        // 1x external to the right, bottom-aligned
        var l = MultiMonitorLayout.compute(displays: [mbp, d(2, 1728, 0, 1920, 1080, scale: 1)])
        assertValid(l)
        XCTAssertEqual(l.monitor(for: 2)!.rect, PixelRect(x: 3456, y: 2234 - 1080, width: 1920, height: 1080))
        // top-aligned
        l = MultiMonitorLayout.compute(displays: [mbp, d(2, 1728, 37, 1920, 1080, scale: 1)])
        XCTAssertEqual(l.monitor(for: 2)!.rect.y, 0)
        // centred
        l = MultiMonitorLayout.compute(displays: [mbp, d(2, 1728, 18.5, 1920, 1080, scale: 1)])
        XCTAssertEqual(l.monitor(for: 2)!.rect.y, (2234 - 1080) / 2)
        // arbitrary offset: measured in the anchor's pixels (10 pt below the top -> 20 px)
        l = MultiMonitorLayout.compute(displays: [mbp, d(2, 1728, 27, 1920, 1080, scale: 1)])
        XCTAssertEqual(l.monitor(for: 2)!.rect.y, 20)
        // 1x display much taller hanging far above: still overlaps the anchor's edge
        l = MultiMonitorLayout.compute(displays: [mbp, d(2, 1728, 1100, 1080, 1920, scale: 1)])
        assertValid(l)
        XCTAssertGreaterThan(l.monitor(for: 2)!.rect.maxY, 0)
        // 1x primary with 2x neighbour above
        l = MultiMonitorLayout.compute(displays: [d(1, 0, 0, 1920, 1080, scale: 1, main: true), d(2, 100, 1080, 1728, 1117, scale: 2)])
        assertValid(l)
        XCTAssertEqual(l.monitor(for: 2)!.rect, PixelRect(x: 100, y: -2234, width: 3456, height: 2234))
    }

    func testPortraitRotation() {
        // a 27" 16:9 panel rotated 90 degrees: NSScreen frame is portrait, mm reported landscape
        let p = d(1, 0, 0, 2560, 1440, scale: 1, main: true, mm: (597, 336))
        let rot = d(2, 2560, -240, 1440, 2560, scale: 1, rot: 90, mm: (597, 336))
        let l = MultiMonitorLayout.compute(displays: [p, rot])
        assertValid(l)
        let m = l.monitor(for: 2)!
        XCTAssertEqual(m.rect, PixelRect(x: 2560, y: -880, width: 1440, height: 2560)) // 880 pt higher than the primary's top, 1x
        XCTAssertEqual(m.orientation, 0)
        XCTAssertEqual(m.physicalWidthMM, 336)
        XCTAssertEqual(m.physicalHeightMM, 597)
    }

    func testMixedGrid2x2() {
        // TL 2x primary, TR 1x, BL 1x, BR 2x: mixed scales cannot keep the grid exact
        let ds = [d(1, 0, 0, 1920, 1080, scale: 2, main: true), d(2, 1920, 0, 1920, 1080, scale: 1),
                  d(3, 0, -1080, 1920, 1080, scale: 1), d(4, 1920, -1080, 1920, 1080, scale: 2)]
        let l = MultiMonitorLayout.compute(displays: ds)
        print("2x2 mixed:", l.monitors, l.warnings)
        assertValid(l)
    }

    func testNotchPanelBesideExternal() {
        // external left of a notched MacBook, tops aligned: the remote tops stay aligned
        let mbp = d(1, 0, 0, 1512, 982, scale: 2, main: true, inset: 32)
        let ext = d(2, -1920, -98, 1920, 1080, scale: 2)
        let l = MultiMonitorLayout.compute(displays: [mbp, ext])
        assertValid(l)
        XCTAssertEqual(l.monitor(for: 1)!.rect, PixelRect(x: 0, y: 0, width: 3024, height: 1900))
        XCTAssertEqual(l.monitor(for: 2)!.rect, PixelRect(x: -3840, y: 0, width: 3840, height: 2160))
        XCTAssertEqual(l.monitor(for: 1)!.source, MMRect(x: 0, y: 0, width: 1512, height: 950))
    }

    func testTooManyDisplays() {
        var ds: [LocalDisplay] = []
        for i in 0..<18 { ds.append(d(UInt32(i + 1), Double(i) * 1024, 0, 1024, 768, scale: 1, main: i == 0)) }
        let l = MultiMonitorLayout.compute(displays: ds)
        assertValid(l)
        XCTAssertEqual(l.monitors.count, 16)
        XCTAssertEqual(l.warnings, [.droppedDisplays([17, 18])])
        let caps = MultiMonitorLayout.compute(displays: ds, options: LayoutOptions(primaryID: 10, maxMonitors: 3))
        assertValid(caps)
        XCTAssertEqual(Set(caps.monitors.map(\.displayID)), [9, 10, 11])
    }

    func testAreaBudgetDropsRetina() {
        // Windows' typical caps for illustration: 16 x 8192 x 8192 is never hit; use a small budget
        let l = MultiMonitorLayout.compute(displays: real, options: LayoutOptions(maxTotalArea: 3 * 3840 * 2160))
        assertValid(l)
        XCTAssertEqual(l.warnings, [.retinaDisabledForArea])
        XCTAssertEqual(l.monitor(for: 1)!.rect.width, 2056)
        let tiny = MultiMonitorLayout.compute(displays: real, options: LayoutOptions(maxTotalArea: 1_000_000))
        XCTAssertEqual(tiny.warnings, [.retinaDisabledForArea, .exceedsArea(2056 * 1291 + 2 * 1920 * 1080)])
    }

    func testOversizeClamped() {
        let l = MultiMonitorLayout.compute(displays: [d(1, 0, 0, 5120, 2880, scale: 2, main: true)])
        assertValid(l)
        XCTAssertEqual(l.primary!.rect.width, 8192)
        XCTAssertEqual(l.primary!.rect.height, 4608)
        XCTAssertEqual(l.warnings, [.clampedSize(1)])
    }

    func testScaleOverride() {
        let l = MultiMonitorLayout.compute(displays: real, options: LayoutOptions(remoteScalePercent: 150))
        XCTAssertTrue(l.monitors.allSatisfy { $0.desktopScale == 150 && $0.deviceScale == 100 })
        XCTAssertEqual(l.monitor(for: 1)!.rect.width, 4112)
    }

    func testOddWidthAndSharedFrames() {
        // two slots on one display (e.g. two windows): both placed, side by side, no overlap
        let l = MultiMonitorLayout.compute(displays: [d(1, 0, 0, 1366.5, 768, scale: 1, main: true),
                                                      d(2, 0, 0, 1366.5, 768, scale: 1)])
        assertValid(l)
        XCTAssertEqual(l.monitors.count, 2)
        XCTAssertEqual(l.primary!.rect.width, 1366)
        // the same id twice is one display
        XCTAssertEqual(MultiMonitorLayout.compute(displays: [d(1, 0, 0, 800, 600, scale: 1), d(1, 0, 0, 800, 600, scale: 1)]).monitors.count, 1)
    }

    /// Random macOS-like arrangements (each display attached to an edge of an existing one, no
    /// overlaps, random scale): the invariants hold; uniform-scale ones equal multiplication.
    func testRandomArrangements() {
        var rng = SplitMix(seed: 0x6E617275)
        let sizes: [(Double, Double)] = [(1920, 1080), (2560, 1440), (1512, 982), (1728, 1117), (2056, 1329), (1080, 1920), (3008, 1692), (1280, 1024), (3440, 1440)]
        var gaps = 0
        for trial in 0..<4000 {
            let n = 2 + Int(rng.next() % 5)
            let uniform = trial % 3 == 0
            var ds: [LocalDisplay] = []
            for i in 0..<n {
                let s = sizes[Int(rng.next() % UInt64(sizes.count))]
                let scale: Double = uniform ? 2 : (rng.next() % 2 == 0 ? 1 : 2)
                if i == 0 { ds.append(d(1, 0, 0, s.0, s.1, scale: scale, main: true)); continue }
                for _ in 0..<50 {
                    let a = ds[Int(rng.next() % UInt64(ds.count))].frame
                    let side = rng.next() % 4
                    var x = 0.0, y = 0.0
                    switch side {
                    case 0: x = a.maxX; y = a.minY - s.1 + 1 + Double(rng.next() % UInt64(a.height + s.1 - 2))
                    case 1: x = a.minX - s.0; y = a.minY - s.1 + 1 + Double(rng.next() % UInt64(a.height + s.1 - 2))
                    case 2: y = a.maxY; x = a.minX - s.0 + 1 + Double(rng.next() % UInt64(a.width + s.0 - 2))
                    default: y = a.minY - s.1; x = a.minX - s.0 + 1 + Double(rng.next() % UInt64(a.width + s.0 - 2))
                    }
                    if rng.next() % 3 == 0 { // snap to an aligned edge sometimes
                        if side < 2 { y = a.minY } else { x = a.minX }
                    }
                    let f = MMRect(x: x, y: y, width: s.0, height: s.1)
                    if ds.allSatisfy({ !overlaps($0.frame, f) }) { ds.append(d(UInt32(i + 1), x, y, s.0, s.1, scale: scale)); break }
                }
            }
            let primary = ds[Int(rng.next() % UInt64(ds.count))].id
            let l = MultiMonitorLayout.compute(displays: ds, options: LayoutOptions(primaryID: primary))
            let hasGap = l.warnings.contains { if case .gap = $0 { return true } else { return false } }
            if hasGap { gaps += 1 }
            assertValid(l, contiguous: !hasGap)
            XCTAssertEqual(l.monitors.count, ds.count)
            if uniform, ds.count == l.monitors.count, isConnected(ds) {
                let p = ds.first { $0.id == primary }!.frame
                for m in l.monitors {
                    let f = ds.first { $0.id == m.displayID }!.frame
                    XCTAssertEqual(m.rect, PixelRect(x: Int(f.x - p.x) * 2, y: Int(p.maxY - f.maxY) * 2, width: Int(f.width) * 2, height: Int(f.height) * 2),
                                   "trial \(trial) \(ds.map(\.frame))")
                }
            }
            // input mapping round trip at each monitor's centre
            for m in l.monitors {
                let fb = l.framebufferPoint(displayID: m.displayID, globalX: m.source.midX, globalY: m.source.midY)!
                XCTAssertEqual(l.localPoint(framebufferX: fb.x, y: fb.y)?.displayID, m.displayID)
            }
        }
        print("random arrangements: 4000, with unavoidable gaps: \(gaps)")
    }
}

// MARK: - helpers

func overlaps(_ a: MMRect, _ b: MMRect) -> Bool { a.minX < b.maxX && b.minX < a.maxX && a.minY < b.maxY && b.minY < a.maxY }

func isConnected(_ ds: [LocalDisplay]) -> Bool {
    var seen: Set<Int> = [0], q = [0]
    while let i = q.popLast() {
        for j in ds.indices where !seen.contains(j) {
            let a = ds[i].frame, b = ds[j].frame
            let yo = min(a.maxY, b.maxY) - max(a.minY, b.minY), xo = min(a.maxX, b.maxX) - max(a.minX, b.minX)
            if (yo > 1 && (a.maxX == b.minX || b.maxX == a.minX)) || (xo > 1 && (a.maxY == b.minY || b.maxY == a.minY)) { seen.insert(j); q.append(j) }
        }
    }
    return seen.count == ds.count
}

struct SplitMix { var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
