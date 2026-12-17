// Multi-monitor geometry for Naru: maps the Mac display arrangement (points, Cocoa global
// coordinates, origin at the bottom-left of the main display, y up, per-display backing
// scale) to an RDP monitor layout (pixels, origin at the primary monitor's top-left, y down,
// negative coordinates allowed) and back for input.
//
// Pure value code: no AppKit, no FreeRDP. The app builds `LocalDisplay` values from
// NSScreen / CoreGraphics (see `LocalDisplay` doc) and feeds the result to the engine
// (TS_UD_CS_MONITOR / MONITOR_EX at connect, DISPLAYCONTROL_MONITOR_LAYOUT_PDU live).
//
// Rules this code enforces (MS-RDPBCGR 2.2.1.3.6 / 2.2.1.3.6.1, MS-RDPEDISP 2.2.2.2.1):
//  - at most 16 monitors (or the server's MaxNumMonitors), exactly one primary, at (0, 0)
//  - every monitor 200...8192 px wide and high, width even
//  - union (bounding box) at most 32766 x 32766 px
//  - no overlaps; monitors touch (gaps are avoided; reported if unavoidable)
//  - DesktopScaleFactor 100...500, DeviceScaleFactor 100 / 140 / 180
//  - physical size 10...10000 mm or 0 (= "ignore")
// RDP wire coordinates for graphics and input are relative to the top-left of the union
// (GFX MapSurfaceToOutput origins and pointer xPos/yPos are unsigned), so the framebuffer
// pixel of a remote point is `point - bounds.origin`.

import Foundation

// MARK: - basic geometry

public struct MMRect: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var x: Double, y: Double, width: Double, height: Double
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
    public func contains(_ px: Double, _ py: Double) -> Bool {
        px >= minX && px < maxX && py >= minY && py < maxY
    }
    public var description: String { "(\(fmt(x)),\(fmt(y)) \(fmt(width))x\(fmt(height)))" }
    private func fmt(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%.2f", v)
    }
}

public struct PixelRect: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var x: Int, y: Int, width: Int, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public var maxX: Int { x + width }
    public var maxY: Int { y + height }
    public func intersects(_ o: PixelRect) -> Bool {
        x < o.maxX && o.x < maxX && y < o.maxY && o.y < maxY
    }
    /// Shares a boundary segment of positive length (touching, not overlapping).
    public func touches(_ o: PixelRect) -> Bool {
        if intersects(o) { return false }
        let vertical = (maxX == o.x || o.maxX == x) && min(maxY, o.maxY) - max(y, o.y) > 0
        let horizontal = (maxY == o.y || o.maxY == y) && min(maxX, o.maxX) - max(x, o.x) > 0
        return vertical || horizontal
    }
    public func contains(_ px: Int, _ py: Int) -> Bool { px >= x && px < maxX && py >= y && py < maxY }
    public var description: String { "(\(x),\(y) \(width)x\(height))" }
}

// MARK: - input

/// One Mac display. Build it from NSScreen + CoreGraphics:
///  - `id`: `screen.deviceDescription["NSScreenNumber"]` (CGDirectDisplayID)
///  - `uuid`: `CGDisplayCreateUUIDFromDisplayID` (stable across reboots / reconnects; the
///    CGDirectDisplayID is not)
///  - `frame`: `screen.frame` (points, Cocoa global coordinates)
///  - `topInset`: `screen.safeAreaInsets.top` (the camera-housing band of a notched built-in
///    panel; 0 elsewhere)
///  - `backingScale`: `screen.backingScaleFactor`
///  - `physicalWidthMM/HeightMM`: `CGDisplayScreenSize` (0 if unknown)
///  - `rotation`: `CGDisplayRotation` (degrees)
///  - `isMain`: `CGDisplayIsMain` (the display with the menu bar in System Settings)
///
/// A `LocalDisplay` is really a *slot*: normally one per display, but `MonitorPlan` also makes
/// one per column of a split display and one per windowed monitor. Then `id` is the slot id,
/// `displayID` the Mac display, `frame` the area used for adjacency (the display, or the
/// column), and `contentSize` the window's content size (the window stands in for its
/// display in the arrangement; where exactly it sits does not move the remote monitor).
public struct LocalDisplay: Equatable, Hashable, Sendable {
    public var id: UInt32
    public var displayID: UInt32
    /// Windowed slot: content size in points (nil = the whole frame, full screen).
    public var contentWidth: Double?
    public var contentHeight: Double?
    public var uuid: String
    public var frame: MMRect
    public var topInset: Double
    public var backingScale: Double
    public var physicalWidthMM: Double
    public var physicalHeightMM: Double
    public var rotation: Int
    public var isMain: Bool
    public var name: String
    /// The Mac's own panel (CGDisplayIsBuiltin): the primary of "all displays" when the
    /// session window's display is not known.
    public var isBuiltIn: Bool

    public init(id: UInt32, uuid: String = "", frame: MMRect, topInset: Double = 0, backingScale: Double = 2,
                physicalWidthMM: Double = 0, physicalHeightMM: Double = 0, rotation: Int = 0,
                isMain: Bool = false, name: String = "", displayID: UInt32? = nil,
                contentWidth: Double? = nil, contentHeight: Double? = nil, isBuiltIn: Bool = false) {
        self.isBuiltIn = isBuiltIn
        self.id = id
        self.displayID = displayID ?? id
        self.contentWidth = contentWidth
        self.contentHeight = contentHeight
        self.uuid = uuid.isEmpty ? "display-\(id)" : uuid
        self.frame = frame
        self.topInset = topInset
        self.backingScale = backingScale
        self.physicalWidthMM = physicalWidthMM
        self.physicalHeightMM = physicalHeightMM
        self.rotation = rotation
        self.isMain = isMain
        self.name = name
    }
}

public struct LayoutOptions: Equatable, Sendable {
    /// Render at backing-pixel resolution (DisplaySettings.useRetinaResolution, and not
    /// currently demoted by adaptive Retina). Decided per session, applied per monitor: a 1x
    /// display stays 1x either way.
    public var retina: Bool = true
    /// DisplaySettings.remoteScalePercent; 0 = automatic (per monitor: 200 % on 2x, 100 % on 1x).
    public var remoteScalePercent: Int = 0
    /// Display that becomes the remote primary (taskbar, (0,0)). nil: the Mac main display if
    /// it takes part, else the first given.
    public var primaryID: UInt32? = nil
    /// Use the band beside the camera housing of a notched built-in display. Off: the remote
    /// monitor on that panel is the area below it (what macOS full screen uses).
    public var useNotchArea: Bool = false
    /// Display Control caps (MaxNumMonitors); 16 before caps arrive / at connect time.
    public var maxMonitors: Int = 16
    /// Display Control caps: MaxNumMonitors * MaxMonitorAreaFactorA * MaxMonitorAreaFactorB.
    public var maxTotalArea: Int? = nil
    /// Keep every monitor within an H.264 frame (width ≤ 4096, ≤ 36 864 macroblocks), same
    /// aspect: real Windows ended a session whose (single) monitor was resized to 4112×2582
    /// (ERRINFO_GRAPHICS_SUBSYSTEM_FAILED). Windows encodes one surface per monitor, so the
    /// limit is per monitor, not for the whole desktop (multimon.md §14). A capped monitor is
    /// shown scaled on its display (~0.94 on a 2x built-in panel).
    public var codecLimits: Bool = false

    public init(retina: Bool = true, remoteScalePercent: Int = 0, primaryID: UInt32? = nil,
                useNotchArea: Bool = false, maxMonitors: Int = 16, maxTotalArea: Int? = nil,
                codecLimits: Bool = false) {
        self.retina = retina
        self.remoteScalePercent = remoteScalePercent
        self.primaryID = primaryID
        self.useNotchArea = useNotchArea
        self.maxMonitors = maxMonitors
        self.maxTotalArea = maxTotalArea
        self.codecLimits = codecLimits
    }
}

// MARK: - output

public struct RemoteMonitor: Equatable, Hashable, Sendable, CustomStringConvertible {
    /// The slot id (`LocalDisplay.id`): the display id unless MonitorPlan made several slots.
    public var displayID: UInt32
    /// Remote desktop coordinates (primary's top-left = (0,0), y down; may be negative).
    public var rect: PixelRect
    public var isPrimary: Bool
    public var desktopScale: Int
    public var deviceScale: Int
    public var physicalWidthMM: Int
    public var physicalHeightMM: Int
    /// Always 0 (landscape): macOS rotates on scan-out, the frame is already portrait.
    public var orientation: Int
    /// The local area this monitor fills (points, Cocoa global coordinates).
    public var source: MMRect
    public var pixelsPerPointX: Double { Double(rect.width) / source.width }
    public var pixelsPerPointY: Double { Double(rect.height) / source.height }
    public var description: String {
        "#\(displayID)\(isPrimary ? "*" : "") \(rect) scale \(desktopScale)/\(deviceScale) \(physicalWidthMM)x\(physicalHeightMM)mm src \(source)"
    }
}

public enum LayoutWarning: Equatable, Hashable, Sendable {
    /// More displays than the server allows; these were left out.
    case droppedDisplays([UInt32])
    /// A display was larger than 8192 px at its scale and was rendered at a lower density.
    case clampedSize(UInt32)
    /// Over the server's area budget at backing resolution: laid out at point resolution.
    case retinaDisabledForArea
    /// Still over the area budget (server will refuse or shrink the layout).
    case exceedsArea(Int)
    /// Mixed scales made this monitor impossible to place touching another one.
    case gap(UInt32)
    /// The union is larger than 32766 px (cannot happen with <= 16 monitors of <= 8192 px
    /// laid out edge to edge in one row, but checked anyway).
    case exceedsVirtualDesktop
}

public struct RemoteLayout: Equatable, Sendable {
    /// Primary first, then the others in placement order.
    public var monitors: [RemoteMonitor]
    /// Union of all monitors in remote desktop coordinates. The framebuffer has this size and
    /// framebuffer pixel (0,0) is `bounds.x, bounds.y`.
    public var bounds: PixelRect
    public var warnings: [LayoutWarning]

    public var desktopWidth: Int { bounds.width }
    public var desktopHeight: Int { bounds.height }
    public var totalArea: Int { monitors.reduce(0) { $0 + $1.rect.width * $1.rect.height } }
    public var primary: RemoteMonitor? { monitors.first { $0.isPrimary } }

    public func monitor(for displayID: UInt32) -> RemoteMonitor? {
        monitors.first { $0.displayID == displayID }
    }

    /// The monitor's area inside the framebuffer (what a view on that display samples).
    public func framebufferRect(of m: RemoteMonitor) -> PixelRect {
        PixelRect(x: m.rect.x - bounds.x, y: m.rect.y - bounds.y, width: m.rect.width, height: m.rect.height)
    }

    /// Local point (points, Cocoa global coordinates) on `displayID` -> framebuffer pixel,
    /// clamped to that monitor. This is what goes into naru_send_mouse_*.
    public func framebufferPoint(displayID: UInt32, globalX: Double, globalY: Double) -> (x: Int, y: Int)? {
        guard let m = monitor(for: displayID) else { return nil }
        let fb = framebufferRect(of: m)
        let lx = (globalX - m.source.minX) * m.pixelsPerPointX
        let ly = (m.source.maxY - globalY) * m.pixelsPerPointY // flip: Cocoa y up -> RDP y down
        let x = min(fb.maxX - 1, max(fb.x, fb.x + Int(lx.rounded(.down))))
        let y = min(fb.maxY - 1, max(fb.y, fb.y + Int(ly.rounded(.down))))
        return (x, y)
    }

    /// View-local point (points from the view's top-left, y down, view == monitor source) ->
    /// framebuffer pixel. Same as above for a view that exactly covers `source`.
    public func framebufferPoint(displayID: UInt32, viewX: Double, viewY: Double) -> (x: Int, y: Int)? {
        guard let m = monitor(for: displayID) else { return nil }
        return framebufferPoint(displayID: displayID, globalX: m.source.minX + viewX, globalY: m.source.maxY - viewY)
    }

    /// Framebuffer pixel -> the display showing it and the local point (Cocoa global). Used to
    /// decide which window draws the remote cursor and where a server-side pointer move lands.
    public func localPoint(framebufferX x: Int, y: Int) -> (displayID: UInt32, x: Double, y: Double)? {
        for m in monitors {
            let fb = framebufferRect(of: m)
            guard fb.contains(x, y) else { continue }
            let gx = m.source.minX + Double(x - fb.x) / m.pixelsPerPointX
            let gy = m.source.maxY - Double(y - fb.y) / m.pixelsPerPointY
            return (m.displayID, gx, gy)
        }
        return nil
    }

    /// Every monitor touches at least one other (Windows needs a connected desktop for the
    /// pointer to move between monitors) and nothing overlaps.
    public var isContiguous: Bool {
        guard monitors.count > 1 else { return true }
        var reached: Set<Int> = [0]
        var queue = [0]
        while let i = queue.popLast() {
            for j in monitors.indices where !reached.contains(j) && monitors[i].rect.touches(monitors[j].rect) {
                reached.insert(j)
                queue.append(j)
            }
        }
        return reached.count == monitors.count
    }

    public var hasOverlap: Bool {
        for i in monitors.indices {
            for j in monitors.indices where j > i && monitors[i].rect.intersects(monitors[j].rect) { return true }
        }
        return false
    }
}

// MARK: - scale helpers (shared with single-window mode)

public enum RemoteScale {
    /// Same rule as SessionWindowController.desiredDisplay(): device scale 180 from 200 %.
    public static func deviceScale(forDesktopScale s: Int) -> Int { s >= 200 ? 180 : 100 }

    public static func desktopScale(backing: Double, retina: Bool, remoteScalePercent: Int) -> Int {
        if remoteScalePercent > 0 { return min(500, max(100, remoteScalePercent)) }
        guard retina, backing > 1 else { return 100 }
        return min(500, max(100, Int((backing * 100).rounded())))
    }
}

// MARK: - layout

public enum MultiMonitorLayout {
    public static let maxSide = 8192
    public static let minSide = 200
    public static let maxVirtualDesktop = 32766
    public static let protocolMaxMonitors = 16
    public static let maxCodecWidth = 4096
    /// H.264 level 5.1/5.2 MaxFS, in 16×16 macroblocks (≈ 4096×2304).
    public static let maxCodecMacroblocks = 36_864

    /// Largest size with (about) the same aspect whose H.264 frame fits: width ≤ 4096 and
    /// ⌈w/16⌉·⌈h/16⌉ ≤ 36 864 macroblocks; width even. Same rule as the single-window path.
    public static func fitCodecLimits(width w: Int, height h: Int) -> (Int, Int) {
        func fits(_ w: Int, _ h: Int) -> Bool {
            w <= maxCodecWidth && ((w + 15) / 16) * ((h + 15) / 16) <= maxCodecMacroblocks
        }
        guard w > 0, h > 0, !fits(w, h) else { return (w, h) }
        var f = min(Double(maxCodecWidth) / Double(w),
                    (Double(maxCodecMacroblocks * 256) / Double(w * h)).squareRoot())
        var (cw, ch) = (Int(Double(w) * f) & ~1, Int(Double(h) * f))
        while !fits(cw, ch) {
            f *= 0.995
            (cw, ch) = (Int(Double(w) * f) & ~1, Int(Double(h) * f))
        }
        return (cw, ch)
    }

    /// Mac arrangement -> RDP monitor layout. Deterministic; see the file header for the rules.
    public static func compute(displays input: [LocalDisplay], options: LayoutOptions = .init()) -> RemoteLayout {
        var warnings: [LayoutWarning] = []
        guard !input.isEmpty else { return RemoteLayout(monitors: [], bounds: PixelRect(x: 0, y: 0, width: 0, height: 0), warnings: []) }

        // De-duplicate ids (NSScreen lists one screen per mirror set; DisplayArrangement
        // also drops repeated displays). Slots may share a frame (two windows on a display).
        var displays: [LocalDisplay] = []
        for d in input where !displays.contains(where: { $0.id == d.id }) { displays.append(d) }

        let primaryIndex = displays.firstIndex { $0.id == options.primaryID }
            ?? displays.firstIndex { $0.isMain } ?? 0

        // Too many displays: keep the primary and those nearest to it.
        let limit = max(1, min(protocolMaxMonitors, options.maxMonitors))
        if displays.count > limit {
            let p = displays[primaryIndex]
            let others = displays.enumerated().filter { $0.offset != primaryIndex }.map(\.element)
                .sorted { dist($0.frame, p.frame) < dist($1.frame, p.frame) || (dist($0.frame, p.frame) == dist($1.frame, p.frame) && $0.id < $1.id) }
            let kept = [p] + others.prefix(limit - 1)
            warnings.append(.droppedDisplays(others.dropFirst(limit - 1).map(\.id).sorted()))
            displays = kept
            return finish(place(displays, primary: 0, options: options, warnings: &warnings), options: options, displays: displays, warnings: warnings)
        }
        return finish(place(displays, primary: primaryIndex, options: options, warnings: &warnings), options: options, displays: displays, warnings: warnings)
    }

    private static func finish(_ layout: RemoteLayout, options: LayoutOptions, displays: [LocalDisplay], warnings: [LayoutWarning]) -> RemoteLayout {
        var layout = layout
        if let budget = options.maxTotalArea, layout.totalArea > budget {
            if options.retina {
                var o = options
                o.retina = false
                var w = warnings + [.retinaDisabledForArea]
                let primary = layout.monitors.first.flatMap { p in displays.firstIndex { $0.id == p.displayID } } ?? 0
                layout = place(displays, primary: primary, options: o, warnings: &w)
                if layout.totalArea > budget { w.append(.exceedsArea(layout.totalArea)) }
                layout.warnings = w + layout.warnings.filter { !w.contains($0) }
                return dedupe(layout)
            }
            layout.warnings = warnings + layout.warnings + [.exceedsArea(layout.totalArea)]
            return dedupe(layout)
        }
        layout.warnings = warnings + layout.warnings
        return dedupe(layout)
    }

    private static func dedupe(_ l: RemoteLayout) -> RemoteLayout {
        var l = l
        var seen: [LayoutWarning] = []
        for w in l.warnings where !seen.contains(w) { seen.append(w) }
        l.warnings = seen
        return l
    }

    private static func dist(_ a: MMRect, _ b: MMRect) -> Double {
        let dx = max(0, max(a.minX - b.maxX, b.minX - a.maxX))
        let dy = max(0, max(a.minY - b.maxY, b.minY - a.maxY))
        return (dx * dx + dy * dy).squareRoot() + 1e-6 * hypot(a.midX - b.midX, a.midY - b.midY)
    }

    // y-down rectangles in points (flip of the Cocoa frame); same global origin.
    private static func down(_ r: MMRect) -> MMRect { MMRect(x: r.x, y: -r.maxY, width: r.width, height: r.height) }

    private struct Item {
        var display: LocalDisplay
        var frameDown: MMRect      // full frame, y down (used for adjacency / alignment)
        var sourceDown: MMRect     // area actually shown (notch band removed), y down
        var source: MMRect         // same, Cocoa
        var size: (w: Int, h: Int)
        var desktopScale: Int
        var placed: PixelRect?
    }

    private enum Side { case right, left, below, above }

    private static func place(_ displays: [LocalDisplay], primary: Int, options: LayoutOptions,
                              warnings: inout [LayoutWarning]) -> RemoteLayout {
        var items: [Item] = displays.map { d in
            var src = d.frame
            if let cw = d.contentWidth, let ch = d.contentHeight {
                // windowed: the content size, anchored at the frame's top-left
                let w = min(max(cw, 100), d.frame.width), h = min(max(ch, 100), d.frame.height)
                src = MMRect(x: d.frame.minX, y: d.frame.maxY - h, width: w, height: h)
            } else if !options.useNotchArea, d.topInset > 0, d.topInset < d.frame.height / 2 {
                src.height -= d.topInset
            }
            let factor = options.retina ? max(1, d.backingScale) : 1
            var f = factor
            if src.width * f > Double(maxSide) || src.height * f > Double(maxSide) {
                f = min(Double(maxSide) / src.width, Double(maxSide) / src.height)
                warnings.append(.clampedSize(d.id))
            }
            var w = Int((src.width * f).rounded()) & ~1
            var h = Int((src.height * f).rounded())
            if options.codecLimits { (w, h) = fitCodecLimits(width: w, height: h) }
            w = min(maxSide, max(minSide, w)) & ~1
            h = min(maxSide, max(minSide, h))
            let ds = RemoteScale.desktopScale(backing: d.backingScale, retina: options.retina, remoteScalePercent: options.remoteScalePercent)
            return Item(display: d, frameDown: down(d.frame), sourceDown: down(src), source: src, size: (w, h), desktopScale: ds, placed: nil)
        }

        items[primary].placed = PixelRect(x: 0, y: 0, width: items[primary].size.w, height: items[primary].size.h)
        var order = [primary]
        let tol = 0.5 // macOS frames are exact; a 1 pt gap is a gap

        while order.count < items.count {
            // Best (placed anchor, unplaced display) pair: longest shared edge, then lowest id.
            var best: (anchor: Int, n: Int, side: Side, contact: Double)?
            for a in order {
                for n in items.indices where items[n].placed == nil {
                    guard let (side, contact) = contactSide(items[n].frameDown, items[a].frameDown, tol: tol) else { continue }
                    if best == nil || contact > best!.contact + 1e-9
                        || (abs(contact - best!.contact) <= 1e-9 && items[n].display.id < items[best!.n].display.id) {
                        best = (a, n, side, contact)
                    }
                }
            }
            if best == nil {
                // Nothing touches what is placed (macOS normally prevents this; corner contact
                // or a mirrored/odd arrangement): attach the nearest display on its dominant side.
                var near: (anchor: Int, n: Int, d: Double)?
                for a in order {
                    for n in items.indices where items[n].placed == nil {
                        let d = dist(items[n].frameDown, items[a].frameDown)
                        if near == nil || d < near!.d - 1e-9 { near = (a, n, d) }
                    }
                }
                let (a, n, _) = near!
                let A = items[a].frameDown, N = items[n].frameDown
                let dx = N.midX - A.midX, dy = N.midY - A.midY
                let side: Side = abs(dx) * A.height >= abs(dy) * A.width ? (dx >= 0 ? .right : .left) : (dy >= 0 ? .below : .above)
                best = (a, n, side, 0)
            }
            let (a, n, side, _) = best!
            items[n].placed = position(items[n], against: items[a], side: side, tol: 0.5) // exact alignment only
            items[n].placed = resolveOverlap(n, anchor: a, side: side, items: items, order: order)
            order.append(n)
        }

        var monitors: [RemoteMonitor] = []
        for i in order {
            let it = items[i]
            let r = it.placed!
            let (pw, ph) = physicalSize(it.display, source: it.source)
            monitors.append(RemoteMonitor(
                displayID: it.display.id, rect: r, isPrimary: i == primary,
                desktopScale: it.desktopScale, deviceScale: RemoteScale.deviceScale(forDesktopScale: it.desktopScale),
                physicalWidthMM: pw, physicalHeightMM: ph, orientation: 0, source: it.source))
        }
        let minX = monitors.map(\.rect.x).min()!, minY = monitors.map(\.rect.y).min()!
        let maxX = monitors.map(\.rect.maxX).max()!, maxY = monitors.map(\.rect.maxY).max()!
        var layout = RemoteLayout(monitors: monitors, bounds: PixelRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY), warnings: [])
        if layout.bounds.width > maxVirtualDesktop || layout.bounds.height > maxVirtualDesktop {
            layout.warnings.append(.exceedsVirtualDesktop)
        }
        if monitors.count > 1 {
            for (k, m) in monitors.enumerated() where !monitors.enumerated().contains(where: { $0.offset != k && $0.element.rect.touches(m.rect) }) {
                layout.warnings.append(.gap(m.displayID))
            }
        }
        return layout
    }

    /// Side of `n` relative to `a` if they share an edge segment longer than `tol`.
    private static func contactSide(_ n: MMRect, _ a: MMRect, tol: Double) -> (Side, Double)? {
        let yOverlap = min(n.maxY, a.maxY) - max(n.minY, a.minY)
        let xOverlap = min(n.maxX, a.maxX) - max(n.minX, a.minX)
        if yOverlap > tol {
            if abs(n.minX - a.maxX) <= tol { return (.right, yOverlap) }
            if abs(n.maxX - a.minX) <= tol { return (.left, yOverlap) }
        }
        if xOverlap > tol {
            if abs(n.minY - a.maxY) <= tol { return (.below, xOverlap) }
            if abs(n.maxY - a.minY) <= tol { return (.above, xOverlap) }
        }
        return nil
    }

    private static func position(_ n: Item, against a: Item, side: Side, tol: Double) -> PixelRect {
        let A = a.placed!
        let (w, h) = n.size
        switch side {
        case .right, .left:
            let x = side == .right ? A.maxX : A.x - w
            var y: Int
            let nf = n.frameDown, af = a.frameDown
            if abs(nf.minY - af.minY) <= tol { y = A.y }
            else if abs(nf.maxY - af.maxY) <= tol { y = A.maxY - h }
            else if abs(nf.midY - af.midY) <= tol { y = A.y + (A.height - h) / 2 }
            else {
                let ppp = Double(A.height) / a.sourceDown.height
                y = A.y + Int(((n.sourceDown.minY - a.sourceDown.minY) * ppp).rounded())
            }
            y = min(A.maxY - 1, max(A.y - h + 1, y))
            return PixelRect(x: x, y: y, width: w, height: h)
        case .below, .above:
            let y = side == .below ? A.maxY : A.y - h
            var x: Int
            let nf = n.frameDown, af = a.frameDown
            if abs(nf.minX - af.minX) <= tol { x = A.x }
            else if abs(nf.maxX - af.maxX) <= tol { x = A.maxX - w }
            else if abs(nf.midX - af.midX) <= tol { x = A.x + (A.width - w) / 2 }
            else {
                let ppp = Double(A.width) / a.sourceDown.width
                x = A.x + Int(((n.sourceDown.minX - a.sourceDown.minX) * ppp).rounded())
            }
            x = min(A.maxX - 1, max(A.x - w + 1, x))
            return PixelRect(x: x, y: y, width: w, height: h)
        }
    }

    /// Mixed scales can make a freshly placed monitor overlap one placed earlier. First slide
    /// it along the anchor's edge (keeps contact), else push it outward (may leave a gap).
    private static func resolveOverlap(_ n: Int, anchor a: Int, side: Side, items: [Item], order: [Int]) -> PixelRect {
        var r = items[n].placed!
        let others = order.map { items[$0].placed! }
        func free(_ c: PixelRect) -> Bool { !others.contains { $0.intersects(c) } }
        if free(r) { return r }
        let A = items[a].placed!
        var candidates: [PixelRect] = []
        for o in others {
            switch side {
            case .right, .left:
                for y in [o.y - r.height, o.maxY] where y <= A.maxY - 1 && y >= A.y - r.height + 1 {
                    candidates.append(PixelRect(x: r.x, y: y, width: r.width, height: r.height))
                }
            case .below, .above:
                for x in [o.x - r.width, o.maxX] where x <= A.maxX - 1 && x >= A.x - r.width + 1 {
                    candidates.append(PixelRect(x: x, y: r.y, width: r.width, height: r.height))
                }
            }
        }
        let ideal = r
        if let c = candidates.filter(free).min(by: { abs($0.x - ideal.x) + abs($0.y - ideal.y) < abs($1.x - ideal.x) + abs($1.y - ideal.y) }) {
            return c
        }
        for _ in 0..<64 {
            guard let hit = others.first(where: { $0.intersects(r) }) else { break }
            switch side {
            case .right: r.x = hit.maxX
            case .left: r.x = hit.x - r.width
            case .below: r.y = hit.maxY
            case .above: r.y = hit.y - r.height
            }
        }
        return r
    }

    private static func physicalSize(_ d: LocalDisplay, source: MMRect) -> (Int, Int) {
        var w = d.physicalWidthMM, h = d.physicalHeightMM
        // CGDisplayScreenSize reports the panel unrotated; match the (rotated) frame.
        if w > 0, h > 0, (w > h) != (d.frame.width > d.frame.height), d.frame.width != d.frame.height { swap(&w, &h) }
        // physical size of the part shown (notch band removed, column, window)
        if d.frame.height > 0 { h *= source.height / d.frame.height }
        if d.frame.width > 0 { w *= source.width / d.frame.width }
        let wi = Int(w.rounded()), hi = Int(h.rounded())
        guard (10...10_000).contains(wi), (10...10_000).contains(hi) else { return (0, 0) }
        return (wi, hi)
    }
}
