// MetalRenderer: pure rectangle math of the upload path (catch-up, bounding box, painted coverage).
// No renderer state: tested by NaruRenderTests/RegionTests and Tools/harness/regionbench.
import CoreVideo
import Foundation
import Metal
import NaruCore
import QuartzCore

extension MetalRenderer {
    /// The back buffer's catch-up rectangles that this frame's own rectangles do not already
    /// cover: a stale rectangle inside one of `mine` is copied from the framebuffer anyway (it is
    /// current there), so copying it twice is waste. Full-screen motion repaints the same area
    /// every frame, so without this every changed pixel was copied into both buffers. Exact: only
    /// rectangles wholly covered by `mine` are dropped: inside one rectangle of `mine`, or — when
    /// the rectangles of `mine` do not overlap each other (GFX updates come from a normalised
    /// region, so they don't) — covered by their union.
    ///
    /// `NARU_REGION_V2=0` selects `catchUpReference` (the original O(n·m + m²) scan) at runtime;
    /// the default `catchUpRegion` gives exactly the same result (RegionTests' differential test).
    static func catchUp(_ stale: [DirtyRect], coveredBy mine: [DirtyRect]) -> [DirtyRect] {
        if RegionDebug.active { return RegionDebug.catchUp(stale, coveredBy: mine) }
        return regionV2 ? catchUpRegion(stale, coveredBy: mine) : catchUpReference(stale, coveredBy: mine)
    }

    /// Runtime switch between `catchUpRegion` (default) and `catchUpReference` (`NARU_REGION_V2=0`);
    /// also selects union-area (default) or summed-area painted coverage of a pending desktop.
    nonisolated(unsafe) static var regionV2 = ProcessInfo.processInfo.environment["NARU_REGION_V2"] != "0"

    /// `catchUp` without the reference's quadratic parts; the same decision: a stale rectangle is
    /// dropped iff one rectangle of `mine` contains it, or `mine` is pairwise disjoint (and at most
    /// 1024 rectangles, the reference's cap) and their union covers it.
    ///   - small inputs (≤ 4 stale rectangles — a bounding box, a whole-buffer refresh — or
    ///     n·m ≤ 12 288): the reference's linear scans, with its O(m²) disjointness check replaced
    ///     by RectSet's exact Σ areas == union area (O(m log m)) above 64 rectangles;
    ///   - otherwise a banded region of `mine` (RectSet: O(m) for (y, x)-ordered GFX tiles,
    ///     O(m log m) else) answers "covered by the union" in O(log) per stale rectangle, and a
    ///     64-px grid index (RectIndex, built only when `mine` overlaps itself) answers "inside one".
    /// Measured: Tools/harness/regionbench. Proven equal: RegionTests (differential).
    static func catchUpRegion(_ stale: [DirtyRect], coveredBy mine: [DirtyRect]) -> [DirtyRect] {
        guard !stale.isEmpty, !mine.isEmpty else { return stale }
        @inline(__always) func inside(_ s: DirtyRect, _ m: DirtyRect) -> Bool {
            Int(m.x) <= Int(s.x) && Int(m.y) <= Int(s.y)
                && Int(m.x) + Int(m.w) >= Int(s.x) + Int(s.w) && Int(m.y) + Int(m.h) >= Int(s.y) + Int(s.h)
        }
        // Over 1024 rectangles the reference never trusts the union: single containers only.
        if stale.count <= 4 || stale.count * mine.count <= 12_288 {
            @inline(__always) func overlap(_ a: DirtyRect, _ b: DirtyRect) -> Int {
                let w = min(Int(a.x) + Int(a.w), Int(b.x) + Int(b.w)) - max(Int(a.x), Int(b.x))
                let h = min(Int(a.y) + Int(a.h), Int(b.y) + Int(b.h)) - max(Int(a.y), Int(b.y))
                return w > 0 && h > 0 ? w * h : 0
            }
            var disjoint: Bool?
            func isDisjoint() -> Bool {
                if let d = disjoint { return d }
                var d = mine.count <= 1024
                if d, mine.count <= 64 {
                    outer: for i in 0..<mine.count {
                        for j in (i + 1)..<mine.count where overlap(mine[i], mine[j]) > 0 { d = false; break outer }
                    }
                } else if d {
                    d = RectSet(dirty: mine).inputWasDisjoint
                }
                disjoint = d
                return d
            }
            return stale.filter { s in
                if mine.contains(where: { m in
                    m.x <= s.x && m.y <= s.y && m.x + m.w >= s.x + s.w && m.y + m.h >= s.y + s.h
                }) { return false }
                let area = Int(s.w) * Int(s.h)
                var sum = 0
                for m in mine { sum += overlap(s, m) }
                return !(sum == area && isDisjoint())
            }
        }
        let set = mine.count <= 1024 ? RectSet(dirty: mine) : nil
        let unionTrusted = set?.inputWasDisjoint ?? false
        var index: RectIndex?          // single containers, built on first need
        var out: [DirtyRect] = []
        out.reserveCapacity(stale.count)
        for s in stale {
            if s.w <= 0 || s.h <= 0 {
                // Degenerate (never produced by the renderer): the reference's rule verbatim —
                // its overlap sum is 0, so it is dropped iff contained, or area 0 and trusted.
                let gone = mine.contains { inside(s, $0) } || (Int(s.w) * Int(s.h) == 0 && unionTrusted)
                if !gone { out.append(s) }
                continue
            }
            if let set {
                guard set.covers(s) else { out.append(s); continue }       // no container either
                if unionTrusted { continue }
            }
            if index == nil { index = RectIndex(mine.map(IntRect.init)) }
            if !index!.containedInOne(IntRect(s)) { out.append(s) }
        }
        return out
    }

    /// The original `catchUp` (kept for `NARU_REGION_V2=0` and as the tests' reference):
    /// O(n·m) containment and overlap scans plus a lazy O(m²) disjointness check (m ≤ 1024).
    static func catchUpReference(_ stale: [DirtyRect], coveredBy mine: [DirtyRect]) -> [DirtyRect] {
        guard !stale.isEmpty, !mine.isEmpty else { return stale }
        @inline(__always) func overlap(_ a: DirtyRect, _ b: DirtyRect) -> Int {
            let w = min(Int(a.x) + Int(a.w), Int(b.x) + Int(b.w)) - max(Int(a.x), Int(b.x))
            let h = min(Int(a.y) + Int(a.h), Int(b.y) + Int(b.h)) - max(Int(a.y), Int(b.y))
            return w > 0 && h > 0 ? w * h : 0
        }
        var disjoint: Bool?          // computed on first need (O(n²), n ≤ a few hundred)
        func isDisjoint() -> Bool {
            if let d = disjoint { return d }
            var d = mine.count <= 1024
            outer: for i in 0..<mine.count where d {
                for j in (i + 1)..<mine.count where overlap(mine[i], mine[j]) > 0 { d = false; break outer }
            }
            disjoint = d
            return d
        }
        return stale.filter { s in
            if mine.contains(where: { m in
                m.x <= s.x && m.y <= s.y && m.x + m.w >= s.x + s.w && m.y + m.h >= s.y + s.h
            }) { return false }
            let area = Int(s.w) * Int(s.h)
            var sum = 0
            for m in mine { sum += overlap(s, m) }
            return !(sum == area && isDisjoint())
        }
    }

    /// The bounding box of `rects` (non-empty).
    static func boundingBox(_ rects: [DirtyRect]) -> DirtyRect {
        var x0 = Int.max, y0 = Int.max, x1 = Int.min, y1 = Int.min
        for r in rects {
            x0 = min(x0, Int(r.x)); y0 = min(y0, Int(r.y))
            x1 = max(x1, Int(r.x) + Int(r.w)); y1 = max(y1, Int(r.y) + Int(r.h))
        }
        return DirtyRect(x: Int32(x0), y: Int32(y0), w: Int32(x1 - x0), h: Int32(y1 - y0))
    }

    /// Adds this frame's rectangles to the painted coverage of each paint target of a pending
    /// desktop: the area of the union painted so far, so the same strip repainted nine times is
    /// still one strip (`NARU_REGION_V2=0`: the old sum of areas, which read it as nine).
    static func notePainted(_ changed: [DirtyRect], targets: [PixelRect], painted: inout [RectSet],
                            covered: inout [Int]) {
        for (i, t) in targets.enumerated() {
            let area = IntRect(x: t.x, y: t.y, width: t.width, height: t.height)
            if regionV2 {
                let add = changed.map { IntRect($0).intersection(area) }.filter { !$0.isEmpty }
                if !add.isEmpty {
                    painted[i].formUnion(add)
                    covered[i] = painted[i].area
                }
            } else {
                for c in changed { covered[i] += IntRect(c).intersection(area).area }
            }
        }
    }

    /// Every paint target is at least 90 % painted.
    static func mostlyPainted(targets: [PixelRect], covered: [Int]) -> Bool {
        zip(targets, covered).allSatisfy { $1 * 10 >= $0.width * $0.height * 9 }
    }
}
