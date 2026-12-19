import NaruCore
import NaruEngine
import XCTest
@testable import NaruRender
@testable import NaruSession

/// RectSet (Render/Region) against a brute-force pixel bitmap, `MetalRenderer.catchUpRegion`
/// against the original `catchUpReference` (differential, fixed seeds), and the pending-desktop
/// "≥ 90 % painted" readiness that now counts the union, not the sum, of painted areas.
final class RegionTests: XCTestCase {
    /// SplitMix64: deterministic across runs and platforms.
    struct RNG {
        var s: UInt64
        mutating func next() -> UInt64 {
            s &+= 0x9E37_79B9_7F4A_7C15
            var z = s
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func int(_ n: Int) -> Int { Int(next() % UInt64(n)) }
        mutating func chance(_ p: Double) -> Bool { Double(next() % 1_000_000) / 1_000_000 < p }
        mutating func shuffle<T>(_ a: inout [T]) {
            guard a.count > 1 else { return }
            for i in stride(from: a.count - 1, to: 0, by: -1) { a.swapAt(i, int(i + 1)) }
        }
    }

    // MARK: - RectSet vs a pixel bitmap

    private func bitmap(_ rects: [IntRect], _ w: Int, _ h: Int) -> [Bool] {
        var m = [Bool](repeating: false, count: w * h)
        for r in rects where !r.isEmpty {
            for y in max(0, r.y)..<min(h, r.maxY) { for x in max(0, r.x)..<min(w, r.maxX) { m[y * w + x] = true } }
        }
        return m
    }

    private func randomRects(_ g: inout RNG, count: Int, size: Int) -> [IntRect] {
        (0..<count).map { _ in
            if g.chance(0.05) { return IntRect(x: g.int(size), y: g.int(size), width: g.int(3) - 1, height: g.int(20)) }
            return IntRect(x: g.int(size), y: g.int(size), width: 1 + g.int(size / 3), height: 1 + g.int(size / 3))
        }
    }

    private func assertBanded(_ s: RectSet, file: StaticString = #filePath, line: UInt = #line) {
        var prevY1 = Int.min
        for (k, b) in s.bands.enumerated() {
            XCTAssertLessThan(b.y0, b.y1, file: file, line: line)
            XCTAssertGreaterThanOrEqual(b.y0, prevY1, file: file, line: line)
            XCTAssertLessThan(b.lo, b.hi, file: file, line: line)
            for i in b.lo..<b.hi {
                XCTAssertLessThan(s.xs[2 * i], s.xs[2 * i + 1], file: file, line: line)
                if i > b.lo { XCTAssertGreaterThan(s.xs[2 * i], s.xs[2 * i - 1], "touching spans", file: file, line: line) }
            }
            if k > 0, s.bands[k - 1].y1 == b.y0 {
                let a = s.bands[k - 1]
                XCTAssertFalse(Array(s.xs[2 * a.lo..<2 * a.hi]) == Array(s.xs[2 * b.lo..<2 * b.hi]),
                               "uncoalesced bands", file: file, line: line)
            }
            prevY1 = b.y1
        }
    }

    func testRectSetMatchesBitmap() {
        var g = RNG(s: 0xA11CE)
        let size = 48
        for _ in 0..<1500 {
            let rects = randomRects(&g, count: 1 + g.int(14), size: size)
            let set = RectSet(rects)
            let ref = bitmap(rects, size * 2, size * 2)
            assertBanded(set)
            XCTAssertEqual(set.area, ref.filter { $0 }.count)
            XCTAssertEqual(bitmap(set.rects, size * 2, size * 2), ref)
            let sum = rects.reduce(0) { $0 + $1.area }
            XCTAssertEqual(set.inputWasDisjoint, sum == set.area)
            // pairwise check of the disjointness claim
            var pairwise = true
            for i in 0..<rects.count { for j in (i + 1)..<rects.count where !rects[i].intersection(rects[j]).isEmpty { pairwise = false } }
            XCTAssertEqual(set.inputWasDisjoint, pairwise)
            // bounds
            let live = rects.filter { !$0.isEmpty }
            if let x0 = live.map(\.x).min(), let y0 = live.map(\.y).min(),
               let x1 = live.map(\.maxX).max(), let y1 = live.map(\.maxY).max() {
                XCTAssertEqual(set.bounds, IntRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
            }
            // covers
            for _ in 0..<8 {
                let q = IntRect(x: g.int(size + 10), y: g.int(size + 10), width: 1 + g.int(12), height: 1 + g.int(12))
                var all = true
                for y in q.y..<q.maxY { for x in q.x..<q.maxX where !ref[y * size * 2 + x] { all = false } }
                XCTAssertEqual(set.covers(q), all, "\(rects) covers \(q)")
            }
            // subtract
            let other = randomRects(&g, count: 1 + g.int(6), size: size)
            let diff = set.subtracting(RectSet(other))
            assertBanded(diff)
            let ro = bitmap(other, size * 2, size * 2)
            XCTAssertEqual(bitmap(diff.rects, size * 2, size * 2), zip(ref, ro).map { $0 && !$1 })
            XCTAssertEqual(diff.notCovered(rects.filter { !$0.isEmpty }).count,
                           rects.filter { !$0.isEmpty && !diff.covers($0) }.count)
            // union
            var u = set
            u.formUnion(other)
            assertBanded(u)
            XCTAssertEqual(bitmap(u.rects, size * 2, size * 2), zip(ref, ro).map { $0 || $1 })
        }
    }

    func testRectIndexMatchesLinearScan() {
        var g = RNG(s: 0x1DE)
        for i in 0..<4000 {
            // mixed sizes (some > 16 cells → the `large` list), far-apart coordinates (coarser grid)
            let spread = i % 3 == 0 ? 200_000 : 600
            let rects = (0..<(1 + g.int(40))).map { _ in
                IntRect(x: g.int(spread) - 50, y: g.int(spread) - 50, width: g.int(g.chance(0.2) ? 400 : 90) - 2,
                        height: g.int(g.chance(0.2) ? 400 : 90) - 2)
            }
            let index = RectIndex(rects)
            for _ in 0..<20 {
                let base = g.chance(0.5) ? rects[g.int(rects.count)] : IntRect(x: g.int(spread), y: g.int(spread), width: 0, height: 0)
                let q = IntRect(x: base.x + g.int(20) - 5, y: base.y + g.int(20) - 5, width: 1 + g.int(60), height: 1 + g.int(60))
                XCTAssertEqual(index.containedInOne(q), rects.contains { !$0.isEmpty && $0.contains(q) }, "\(rects) \(q)")
            }
        }
    }

    // MARK: - catchUpRegion == catchUpReference

    private func n(_ r: IntRect) -> DirtyRect { r.dirtyRect }

    /// A grid of `tile`-px tiles (GFX surface-to-surface / cache tiles are 64×64 aligned).
    private func tiles(_ g: inout RNG, cols: Int, rows: Int, tile: Int, keep: Double) -> [DirtyRect] {
        var out: [DirtyRect] = []
        for r in 0..<rows { for c in 0..<cols where g.chance(keep) {
            let w = g.chance(0.1) ? 1 + g.int(tile) : tile           // ragged right / bottom edges
            out.append(DirtyRect(x: Int32(c * tile), y: Int32(r * tile), w: Int32(w), h: Int32(tile)))
        } }
        return out
    }

    private func order(_ v: inout [DirtyRect], _ g: inout RNG) -> String {
        switch g.int(3) {
        case 0: return "sorted"
        case 1: v.reverse(); return "reverse"
        default: g.shuffle(&v); return "shuffled"
        }
    }

    func testCatchUpMatchesReference() {
        var g = RNG(s: 0x5EED_0001)
        var cases = 0, dropped = 0, kept = 0, regionPath = 0, overlapping = 0
        var byKind: [String: Int] = [:]
        func check(_ stale: [DirtyRect], _ mine: [DirtyRect], _ kind: String) {
            let a = MetalRenderer.catchUpReference(stale, coveredBy: mine)
            let b = MetalRenderer.catchUpRegion(stale, coveredBy: mine)
            cases += 1
            byKind[kind, default: 0] += 1
            if stale.count > 4, stale.count * mine.count > 12_288 {            // catchUpRegion's banded path
                regionPath += 1
                if mine.count > 1024 || !RectSet(dirty: mine).inputWasDisjoint { overlapping += 1 }
            }
            dropped += stale.count - a.count
            kept += a.count
            guard a.count == b.count, zip(a, b).allSatisfy({ $0.x == $1.x && $0.y == $1.y && $0.w == $1.w && $0.h == $1.h }) else {
                XCTFail("\(kind): stale \(stale) mine \(mine): reference \(a) region \(b)")
                return
            }
        }
        for i in 0..<126_000 {
            let kind = i % 7
            switch kind {
            case 6:
                // Large inputs on both sides (the banded path): uncapped stale tiles vs this frame's
                // tiles, half of them with overlapping extras.
                let cols = 10 + g.int(10), rows = 8 + g.int(5)
                var mine = tiles(&g, cols: cols, rows: rows, tile: 64, keep: g.chance(0.5) ? 1 : 0.9)
                var stale = tiles(&g, cols: cols, rows: rows, tile: 64, keep: 0.7)
                if g.chance(0.5), !mine.isEmpty {
                    for _ in 0..<(1 + g.int(6)) {
                        let t = mine[g.int(mine.count)]
                        mine.append(g.chance(0.5) ? t : DirtyRect(x: t.x + 16, y: t.y + 8, w: 64 * Int32(1 + g.int(3)), h: 64))
                    }
                }
                let o = order(&mine, &g); _ = order(&stale, &g)
                check(stale, mine, "large-\(o)")
            case 0, 1:
                // Tiles: this frame vs the previous frames' tiles (subset / missing tiles), orders mixed.
                let cols = 1 + g.int(kind == 0 ? 8 : 40), rows = 1 + g.int(kind == 0 ? 6 : 26)
                var mine = tiles(&g, cols: cols, rows: rows, tile: 64, keep: g.chance(0.5) ? 1 : 0.85)
                var stale = tiles(&g, cols: cols, rows: rows, tile: 64, keep: 0.3 + 0.7 * Double(g.int(100)) / 100)
                if stale.count > 64 { stale = [MetalRenderer.boundingBox(stale)] }       // maxStaleRects
                if g.chance(0.3), !mine.isEmpty {
                    // overlapping extras (a repeated tile, a merged block): `mine` not disjoint
                    for _ in 0..<(1 + g.int(4)) {
                        let t = mine[g.int(mine.count)]
                        mine.append(g.chance(0.5) ? t : DirtyRect(x: t.x + 32, y: t.y, w: 64 * Int32(1 + g.int(3)), h: 64 * Int32(1 + g.int(2))))
                    }
                }
                let o = order(&mine, &g); _ = order(&stale, &g)
                check(stale, mine, "tiles-\(o)")
                check(mine, stale, "tiles-second-\(o)")       // the second call (mine vs behind)
            case 2:
                // Arbitrary overlapping rectangles (mine not disjoint), small coordinates.
                let mine = (0..<(1 + g.int(12))).map { _ in DirtyRect(x: Int32(g.int(40)), y: Int32(g.int(40)), w: Int32(1 + g.int(30)), h: Int32(1 + g.int(30))) }
                let stale = (0..<(1 + g.int(8))).map { _ in DirtyRect(x: Int32(g.int(50)), y: Int32(g.int(50)), w: Int32(1 + g.int(20)), h: Int32(1 + g.int(20))) }
                check(stale, mine, "overlap")
            case 3:
                // Disjoint pieces of a split rectangle (union covers, no single container).
                var mine: [DirtyRect] = []
                let cuts = 1 + g.int(5)
                var x = 0
                for _ in 0..<cuts { let w = 1 + g.int(20); mine.append(DirtyRect(x: Int32(x), y: 0, w: Int32(w), h: Int32(10 + g.int(10)))); x += w }
                if g.chance(0.3) { mine.append(mine[g.int(mine.count)]) }          // a duplicate: not disjoint
                if g.chance(0.2) { mine.remove(at: g.int(mine.count)) }              // a hole
                _ = order(&mine, &g)
                let stale = (0..<(1 + g.int(6))).map { _ in DirtyRect(x: Int32(g.int(x + 4)), y: Int32(g.int(12)), w: Int32(1 + g.int(x)), h: Int32(1 + g.int(10))) }
                check(stale, mine, "split")
            case 4:
                // Degenerate rectangles on either side.
                var mine = (0..<(1 + g.int(6))).map { _ in DirtyRect(x: Int32(g.int(30)), y: Int32(g.int(30)), w: Int32(g.int(25) - 3), h: Int32(g.int(25) - 3)) }
                if g.chance(0.5) { mine.append(DirtyRect(x: 0, y: 0, w: 32, h: 32)) }
                let stale = (0..<(1 + g.int(6))).map { _ in DirtyRect(x: Int32(g.int(30)), y: Int32(g.int(30)), w: Int32(g.int(12) - 3), h: Int32(g.int(12) - 3)) }
                check(stale, mine, "degenerate")
            default:
                // Whole-buffer refresh / bounding box against tiles, and > 1024 rectangles (cap).
                let big = g.chance(0.15)
                let cols = big ? 33 + g.int(8) : 1 + g.int(16), rows = big ? 33 : 1 + g.int(10)
                var mine = tiles(&g, cols: cols, rows: rows, tile: big ? 8 : 64, keep: g.chance(0.6) ? 1 : 0.95)
                _ = order(&mine, &g)
                let full = DirtyRect(x: 0, y: 0, w: Int32(cols * (big ? 8 : 64)), h: Int32(rows * (big ? 8 : 64)))
                let stale = g.chance(0.5) ? [full] : [MetalRenderer.boundingBox(mine.isEmpty ? [full] : mine)]
                check(stale, mine, big ? "cap" : "full")
                check(mine, stale, big ? "cap-second" : "full-second")
                if big {
                    // many stale rectangles against > 1024 (RectIndex path): tiles, merged tiles, strays
                    var many = Array(mine.prefix(40))
                    for _ in 0..<(5 + g.int(20)) {
                        let t = mine[g.int(mine.count)]
                        many.append(DirtyRect(x: t.x + Int32(g.int(6)), y: t.y, w: Int32(1 + g.int(16)), h: Int32(1 + g.int(9))))
                    }
                    g.shuffle(&many)
                    check(many, mine, "cap-many")
                }
            }
        }
        XCTAssertGreaterThanOrEqual(cases, 100_000)
        XCTAssertGreaterThan(regionPath, 10_000)
        XCTAssertGreaterThan(overlapping, 1_000)
        print("RegionTests differential: \(cases) cases (\(regionPath) on the banded path, \(overlapping) of them untrusted union), \(dropped) stale dropped, \(kept) kept; " +
              byKind.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
    }

    // MARK: - pending desktop readiness

    func testRepaintedStripIsNotNinetyPercent() {
        let saved = MetalRenderer.regionV2
        defer { MetalRenderer.regionV2 = saved }
        let desk = [PixelRect(x: 0, y: 0, width: 100, height: 100)]
        let strip = DirtyRect(x: 0, y: 0, w: 10, h: 100)

        MetalRenderer.regionV2 = true
        var painted = [RectSet()], covered = [0]
        for _ in 0..<9 { MetalRenderer.notePainted([strip], targets: desk, painted: &painted, covered: &covered) }
        XCTAssertEqual(covered[0], 1000)                   // 10 %
        XCTAssertFalse(MetalRenderer.mostlyPainted(targets: desk, covered: covered))
        // nine distinct strips: 90 %
        for k in 1..<9 {
            MetalRenderer.notePainted([DirtyRect(x: Int32(10 * k), y: 0, w: 10, h: 100)], targets: desk,
                                      painted: &painted, covered: &covered)
        }
        XCTAssertEqual(covered[0], 9000)
        XCTAssertTrue(MetalRenderer.mostlyPainted(targets: desk, covered: covered))
        // clipped to the target; outside paints nothing
        MetalRenderer.notePainted([DirtyRect(x: 95, y: 0, w: 50, h: 100), DirtyRect(x: 200, y: 0, w: 5, h: 5)],
                                  targets: desk, painted: &painted, covered: &covered)
        XCTAssertEqual(covered[0], 9500)

        // The old rule (NARU_REGION_V2=0) summed areas: nine repaints read as 90 %.
        MetalRenderer.regionV2 = false
        var p0 = [RectSet()], c0 = [0]
        for _ in 0..<9 { MetalRenderer.notePainted([strip], targets: desk, painted: &p0, covered: &c0) }
        XCTAssertEqual(c0[0], 9000)
        XCTAssertTrue(MetalRenderer.mostlyPainted(targets: desk, covered: c0))
    }

    func testPerMonitorTargetsCountOwnPixels() {
        let saved = MetalRenderer.regionV2
        defer { MetalRenderer.regionV2 = saved }
        MetalRenderer.regionV2 = true
        let targets = [PixelRect(x: 0, y: 0, width: 100, height: 100), PixelRect(x: 100, y: 0, width: 100, height: 100)]
        var painted = [RectSet(), RectSet()], covered = [0, 0]
        // one rectangle across both monitors, sent twice
        for _ in 0..<2 {
            MetalRenderer.notePainted([DirtyRect(x: 50, y: 0, w: 100, h: 100)], targets: targets, painted: &painted, covered: &covered)
        }
        XCTAssertEqual(covered, [5000, 5000])
    }
}
