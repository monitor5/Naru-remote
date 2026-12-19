// A region of integer pixels as y-x banded disjoint rectangles (the classic X11 / pixman
// region). Plain Swift, no AppKit / Metal / renderer types: it moves to its own module
// (NaruRender) later. Conversions from / to `naru_rect` live in RectSet+NaruRect.swift.
//
// Representation: `bands` sorted by y, pairwise disjoint in y and never touching with equal
// spans (two vertically adjacent bands with identical spans are coalesced into one); each band
// holds sorted, disjoint, non-touching x spans [x0, x1). Every pixel of the region lies in
// exactly one (band, span) pair, so the area is a plain sum and `covers` is two binary searches
// per band crossed.
//
// Complexity (n input rectangles, B bands, S spans in a band, k rectangles active in a band):
//   init(rects)          O(n log n) to sort when the input is not already (y, x) ordered, O(n)
//                        to check; then O(Σ_bands k) for the sweep (tiles in rows: O(n)).
//   area, bounds         O(1) (cached at build).
//   covers(r)            O(log B + bands crossed · log S).
//   inputWasDisjoint     O(1): Σ input areas == union area ⇔ no two inputs share a pixel.
//   subtracting(other)   O(B + B' + total spans) (band merge).
//   formUnion(rects)     rebuild from the region's rectangles plus `rects`: O((R + n) log(R + n)).
//   rects                O(R) (R = Σ spans over bands).

/// An integer rectangle [x, x + width) × [y, y + height). Empty when width or height ≤ 0.
public struct IntRect: Hashable, Sendable, CustomStringConvertible {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    @inlinable public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    @inlinable public var maxX: Int { x + width }
    @inlinable public var maxY: Int { y + height }
    @inlinable public var isEmpty: Bool { width <= 0 || height <= 0 }
    @inlinable public var area: Int { isEmpty ? 0 : width * height }
    /// `other` lies wholly inside this rectangle (an empty `other` only when its origin does).
    @inlinable public func contains(_ o: IntRect) -> Bool {
        x <= o.x && y <= o.y && maxX >= o.maxX && maxY >= o.maxY
    }
    @inlinable public func intersection(_ o: IntRect) -> IntRect {
        let x0 = Swift.max(x, o.x), y0 = Swift.max(y, o.y)
        let x1 = Swift.min(maxX, o.maxX), y1 = Swift.min(maxY, o.maxY)
        return IntRect(x: x0, y: y0, width: Swift.max(0, x1 - x0), height: Swift.max(0, y1 - y0))
    }
    public var description: String { "(\(x),\(y) \(width)x\(height))" }
}

public struct RectSet: Sendable, Equatable {
    public struct Band: Sendable, Equatable {
        public var y0: Int
        public var y1: Int
        /// Range of this band's spans in `xs` (pairs: xs[2i] = x0, xs[2i + 1] = x1).
        public var lo: Int
        public var hi: Int
    }
    public private(set) var bands: [Band] = []
    /// Span endpoints, two per span, bands in order.
    public private(set) var xs: [Int] = []
    /// Pixels in the region.
    public private(set) var area: Int = 0
    /// Bounding box (empty rectangle at the origin when the region is empty).
    public private(set) var bounds = IntRect(x: 0, y: 0, width: 0, height: 0)
    /// Σ of the (non-empty) input rectangles' areas at build time.
    public private(set) var inputArea: Int = 0

    public init() {}

    /// The union of `rects`; empty ones are ignored.
    public init<C: Collection>(_ rects: C) where C.Element == IntRect {
        var v: [IntRect] = []
        v.reserveCapacity(rects.count)
        for r in rects where !r.isEmpty { v.append(r) }
        build(&v)
    }

    public var isEmpty: Bool { bands.isEmpty }

    /// No two input rectangles shared a pixel (exact: the sum of their areas equals the area of
    /// their union iff no pixel is counted twice).
    public var inputWasDisjoint: Bool { inputArea == area }

    /// Every pixel of `r` is in the region. An empty `r` is covered.
    public func covers(_ r: IntRect) -> Bool {
        if r.isEmpty { return true }
        if area == 0 { return false }
        let ry1 = r.maxY, rx0 = r.x, rx1 = r.maxX
        if r.y < bounds.y || ry1 > bounds.maxY || rx0 < bounds.x || rx1 > bounds.maxX { return false }
        return bands.withUnsafeBufferPointer { b in
            xs.withUnsafeBufferPointer { s in
                // first band with y1 > r.y
                var lo = 0, hi = b.count
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if b[mid].y1 <= r.y { lo = mid + 1 } else { hi = mid }
                }
                var y = r.y
                var i = lo
                while y < ry1 {
                    guard i < b.count, b[i].y0 <= y else { return false }      // a gap in y
                    // first span with x1 > rx0
                    var a = b[i].lo, z = b[i].hi
                    while a < z {
                        let mid = (a + z) >> 1
                        if s[2 * mid + 1] <= rx0 { a = mid + 1 } else { z = mid }
                    }
                    guard a < b[i].hi, s[2 * a] <= rx0, s[2 * a + 1] >= rx1 else { return false }
                    y = b[i].y1
                    i += 1
                }
                return true
            }
        }
    }

    /// The rectangles of `rects` that are not wholly covered by this region, in order.
    public func notCovered(_ rects: [IntRect]) -> [IntRect] { rects.filter { !covers($0) } }

    /// The region as disjoint rectangles, y-x banded (one per span).
    public var rects: [IntRect] {
        var out: [IntRect] = []
        out.reserveCapacity(xs.count / 2)
        for b in bands {
            for i in b.lo..<b.hi {
                out.append(IntRect(x: xs[2 * i], y: b.y0, width: xs[2 * i + 1] - xs[2 * i], height: b.y1 - b.y0))
            }
        }
        return out
    }

    /// Adds `rects` to the region.
    public mutating func formUnion<C: Collection>(_ more: C) where C.Element == IntRect {
        var v = rects
        v.reserveCapacity(v.count + more.count)
        for r in more where !r.isEmpty { v.append(r) }
        build(&v)
        inputArea = area
    }

    /// The pixels of this region that are not in `other`.
    public func subtracting(_ other: RectSet) -> RectSet {
        if isEmpty || other.isEmpty { return self }
        var out = RectSet()
        var i = 0, j = 0
        var y = bands[0].y0
        var spans: [Int] = []
        while i < bands.count {
            let a = bands[i]
            if y < a.y0 { y = a.y0 }
            while j < other.bands.count && other.bands[j].y1 <= y { j += 1 }
            var y1 = a.y1
            spans.removeAll(keepingCapacity: true)
            if j < other.bands.count, other.bands[j].y0 <= y {
                let o = other.bands[j]
                y1 = Swift.min(y1, o.y1)
                Self.difference(xs, a.lo, a.hi, other.xs, o.lo, o.hi, into: &spans)
            } else {
                if j < other.bands.count { y1 = Swift.min(y1, other.bands[j].y0) }
                for k in a.lo..<a.hi { spans.append(xs[2 * k]); spans.append(xs[2 * k + 1]) }
            }
            out.appendBand(y, y1, spans)
            y = y1
            if y >= a.y1 { i += 1 }
        }
        out.inputArea = out.area
        return out
    }

    // MARK: - building

    /// Sweep over `v` (non-empty rectangles; reordered in place).
    private mutating func build(_ v: inout [IntRect]) {
        bands.removeAll(keepingCapacity: true)
        xs.removeAll(keepingCapacity: true)
        area = 0
        inputArea = 0
        bounds = IntRect(x: 0, y: 0, width: 0, height: 0)
        let n = v.count
        guard n > 0 else { return }
        var sorted = true
        var sum = 0
        for k in 0..<n {
            sum += v[k].width * v[k].height
            if k > 0, (v[k].y, v[k].x) < (v[k - 1].y, v[k - 1].x) { sorted = false }
        }
        inputArea = sum
        if !sorted { v.sort { ($0.y, $0.x) < ($1.y, $1.x) } }
        xs.reserveCapacity(2 * n)

        // Active rectangles, ordered by x0: (x0, x1, y1).
        var active: [(x0: Int, x1: Int, y1: Int)] = []
        var merged: [(x0: Int, x1: Int, y1: Int)] = []
        var spans: [Int] = []
        active.reserveCapacity(64); merged.reserveCapacity(64); spans.reserveCapacity(128)
        var next = 0
        var y = v[0].y
        v.withUnsafeBufferPointer { r in
            while next < n || !active.isEmpty {
                if active.isEmpty, r[next].y > y { y = r[next].y }
                // Add the rectangles starting here (they arrive ordered by x0) to the active list.
                if next < n, r[next].y <= y {
                    var end = next
                    while end < n, r[end].y <= y { end += 1 }
                    merged.removeAll(keepingCapacity: true)
                    var a = 0, b = next
                    while a < active.count || b < end {
                        if b >= end || (a < active.count && active[a].x0 <= r[b].x) {
                            merged.append(active[a]); a += 1
                        } else {
                            merged.append((r[b].x, r[b].maxX, r[b].maxY)); b += 1
                        }
                    }
                    swap(&active, &merged)
                    next = end
                }
                // The band ends where an active rectangle ends or a new one starts.
                var y1 = next < n ? r[next].y : Int.max
                for e in active where e.y1 < y1 { y1 = e.y1 }
                // Union of the active x intervals (ordered by x0).
                spans.removeAll(keepingCapacity: true)
                var cx0 = active[0].x0, cx1 = active[0].x1
                for k in 1..<active.count {
                    let e = active[k]
                    if e.x0 <= cx1 { if e.x1 > cx1 { cx1 = e.x1 } } else {
                        spans.append(cx0); spans.append(cx1)
                        cx0 = e.x0; cx1 = e.x1
                    }
                }
                spans.append(cx0); spans.append(cx1)
                appendBand(y, y1, spans)
                y = y1
                active.removeAll { $0.y1 <= y }
            }
        }
    }

    /// Appends the band [y0, y1) with `spans` (sorted, disjoint, non-touching pairs), coalescing
    /// it with the previous band when they touch and have the same spans.
    private mutating func appendBand(_ y0: Int, _ y1: Int, _ spans: [Int]) {
        guard y1 > y0, !spans.isEmpty else { return }
        var w = 0
        for k in stride(from: 0, to: spans.count, by: 2) { w += spans[k + 1] - spans[k] }
        area += w * (y1 - y0)
        let sx0 = spans[0], sx1 = spans[spans.count - 1]
        if bands.isEmpty {
            bounds = IntRect(x: sx0, y: y0, width: sx1 - sx0, height: y1 - y0)
        } else {
            let bx0 = Swift.min(bounds.x, sx0), bx1 = Swift.max(bounds.maxX, sx1)
            bounds = IntRect(x: bx0, y: bounds.y, width: bx1 - bx0, height: y1 - bounds.y)
        }
        if let last = bands.last, last.y1 == y0, last.hi - last.lo == spans.count / 2 {
            var same = true
            let base = 2 * last.lo
            for k in 0..<spans.count where xs[base + k] != spans[k] { same = false; break }
            if same {
                bands[bands.count - 1].y1 = y1
                return
            }
        }
        let lo = xs.count / 2
        xs.append(contentsOf: spans)
        bands.append(Band(y0: y0, y1: y1, lo: lo, hi: xs.count / 2))
    }

    /// Spans of a minus spans of b (both sorted, disjoint), appended to `out`.
    private static func difference(_ a: [Int], _ alo: Int, _ ahi: Int, _ b: [Int], _ blo: Int, _ bhi: Int,
                                   into out: inout [Int]) {
        var j = blo
        for i in alo..<ahi {
            var x0 = a[2 * i]
            let x1 = a[2 * i + 1]
            while j < bhi, b[2 * j + 1] <= x0 { j += 1 }
            var k = j
            while k < bhi, b[2 * k] < x1, x0 < x1 {
                if b[2 * k] > x0 { out.append(x0); out.append(b[2 * k]) }
                x0 = Swift.max(x0, b[2 * k + 1])
                k += 1
            }
            if x0 < x1 { out.append(x0); out.append(x1) }
        }
    }
}
