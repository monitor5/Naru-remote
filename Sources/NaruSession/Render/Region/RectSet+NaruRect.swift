// Thin bridge between the renderer's `DirtyRect` (the engine's `naru_rect` layout) and the renderer-independent `IntRect` /
// `RectSet` (kept apart so RectSet.swift can move to its own module unchanged).

extension IntRect {
    @inlinable init(_ r: DirtyRect) {
        self.init(x: Int(r.x), y: Int(r.y), width: Int(r.w), height: Int(r.h))
    }
    var dirtyRect: DirtyRect {
        DirtyRect(x: Int32(truncatingIfNeeded: x), y: Int32(truncatingIfNeeded: y),
                  w: Int32(truncatingIfNeeded: width), h: Int32(truncatingIfNeeded: height))
    }
}

extension RectSet {
    init(dirty rects: [DirtyRect]) {
        self.init(rects.lazy.map(IntRect.init))
    }
    func covers(_ r: DirtyRect) -> Bool { covers(IntRect(r)) }
}
