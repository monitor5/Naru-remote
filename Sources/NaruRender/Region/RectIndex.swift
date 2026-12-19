// A uniform-grid bucket index over a list of integer rectangles, answering "is `r` inside one
// single rectangle of the list" (not the union: that is RectSet). Plain Swift, no renderer types.
//
// Cells are 64 px (RDP GFX tiles are 64×64 aligned), doubled until the grid over the list's
// bounding box has at most 65 536 cells. Each rectangle is filed under every cell it overlaps
// (CSR arrays: counts, prefix sums, fill), except rectangles spanning more than 16 cells, which
// go to a short `large` list scanned on every query. A rectangle that contains `r` contains r's
// top-left pixel, so only that pixel's cell (plus `large`) is examined.
//
// Complexity (m rectangles): build O(m + cells) time and memory; containedInOne(r) O(bucket +
// large), O(1) for tile-sized inputs.
public struct RectIndex: Sendable {
    private var x0 = 0, y0 = 0, cols = 0, rows = 0, shift = 6
    private var start: [Int32] = []          // cols*rows + 1 prefix offsets into `items`
    private var items: [Int32] = []          // rectangle indices per cell
    private var large: [Int32] = []
    private let rects: [IntRect]

    /// `rects`: empty ones are never containers (an empty rectangle contains nothing non-empty).
    public init(_ rects: [IntRect]) {
        self.rects = rects
        var bx0 = Int.max, by0 = Int.max, bx1 = Int.min, by1 = Int.min
        for r in rects where !r.isEmpty {
            bx0 = min(bx0, r.x); by0 = min(by0, r.y); bx1 = max(bx1, r.maxX); by1 = max(by1, r.maxY)
        }
        guard bx0 < bx1 else { return }
        x0 = bx0; y0 = by0
        while true {
            cols = ((bx1 - bx0 - 1) >> shift) + 1
            rows = ((by1 - by0 - 1) >> shift) + 1
            if cols * rows <= 65_536 { break }
            shift += 1
        }
        var count = [Int32](repeating: 0, count: cols * rows + 1)
        var cells = 0
        for (i, r) in rects.enumerated() where !r.isEmpty {
            let cx0 = (r.x - x0) >> shift, cx1 = (r.maxX - 1 - x0) >> shift
            let cy0 = (r.y - y0) >> shift, cy1 = (r.maxY - 1 - y0) >> shift
            if (cx1 - cx0 + 1) * (cy1 - cy0 + 1) > 16 { large.append(Int32(i)); continue }
            for cy in cy0...cy1 { for cx in cx0...cx1 { count[cy * cols + cx + 1] += 1 } }
            cells += (cx1 - cx0 + 1) * (cy1 - cy0 + 1)
        }
        for k in 1..<count.count { count[k] += count[k - 1] }
        var fill = count
        items = [Int32](repeating: 0, count: cells)
        for (i, r) in rects.enumerated() where !r.isEmpty {
            let cx0 = (r.x - x0) >> shift, cx1 = (r.maxX - 1 - x0) >> shift
            let cy0 = (r.y - y0) >> shift, cy1 = (r.maxY - 1 - y0) >> shift
            if (cx1 - cx0 + 1) * (cy1 - cy0 + 1) > 16 { continue }
            for cy in cy0...cy1 { for cx in cx0...cx1 {
                let c = cy * cols + cx
                items[Int(fill[c])] = Int32(i)
                fill[c] += 1
            } }
        }
        start = count
    }

    /// Some single rectangle of the list contains `r` (`r` non-empty).
    public func containedInOne(_ r: IntRect) -> Bool {
        for i in large where rects[Int(i)].contains(r) { return true }
        guard cols > 0, r.x >= x0, r.y >= y0 else { return false }
        let cx = (r.x - x0) >> shift, cy = (r.y - y0) >> shift
        guard cx < cols, cy < rows else { return false }
        let c = cy * cols + cx
        for k in Int(start[c])..<Int(start[c + 1]) where rects[Int(items[k])].contains(r) { return true }
        return false
    }
}
