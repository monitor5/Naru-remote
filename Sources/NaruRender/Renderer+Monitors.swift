// MetalRenderer: multi-monitor layouts and what a view samples (multimon.md §5/§8; architecture.md §4.2).
import CoreVideo
import Foundation
import Metal
import NaruCore
import QuartzCore

extension MetalRenderer {
    // MARK: - multi-monitor (main thread)

    /// The session shows several remote monitors (one view each). Frame interpolation is off
    /// meanwhile: the interpolator takes one frame stream of the desktop's size, and a desktop
    /// of several monitors (up to 7680×4742 here) is far beyond what it can process per frame;
    /// per-monitor interpolators are future work (multimon.md §5).
    public func setMultiMonitor(_ on: Bool) {
        pthread_mutex_lock(mutex)
        let changed = multiMonitor != on
        multiMonitor = on
        if !on { plans.removeAll() }
        pthread_mutex_unlock(mutex)
        if changed { updateInterpolator() }
    }

    /// A multi-monitor layout is about to be requested: `rects` are the monitors by view key in
    /// remote desktop coordinates (primary at (0,0)). A desktop of this layout's bounding-box
    /// size that arrives later gets these monitor rectangles (and regions).
    public func planMonitors(_ rects: [Int: PixelRect], primaryKey: Int?) {
        let plan = Plan(rects: rects, primaryKey: primaryKey)
        pthread_mutex_lock(mutex)
        plans.removeAll { $0 == plan }
        plans.append(plan)
        if plans.count > 6 { plans.removeFirst(plans.count - 6) }
        pthread_mutex_unlock(mutex)
    }

    /// The server's monitor list for its current desktop (remote coordinates; framebuffer pixel
    /// (0,0) is remote (originX, originY)). Corrects the monitor map of the matching desktop
    /// when the server re-arranged monitors without changing the desktop size (e.g. a primary
    /// swap with the same bounding box). Returns false if it could not be applied.
    @discardableResult
    public func applyServerMonitors(width: Int, height: Int, originX: Int, originY: Int, monitors: [PixelRect]) -> Bool {
        pthread_mutex_lock(mutex)
        var changed = false
        var ok = true
        let map = mapLocked(for: monitors, originX: originX, originY: originY)
        for d in [pending, desktop].compactMap({ $0 }) where d.width == width && d.height == height {
            guard !map.isEmpty, map != d.map else { continue }
            if map.values.allSatisfy({ d.region(containing: $0) != nil }) {
                d.map = map
                changed = true
            } else {
                ok = false
                NSLog("Naru: monitor map %@ does not fit the desktop's regions; kept the planned one", String(describing: map))
            }
        }
        let shownKeys = desktop.map { Set($0.map.keys) } ?? []
        pthread_mutex_unlock(mutex)
        if changed {
            signal.forceRedrawAll()
            notifyShown(shownKeys)
        }
        return ok
    }

    /// key -> framebuffer rectangle for monitors in remote coordinates (newest plan first).
    func mapLocked(for monitors: [PixelRect], originX: Int, originY: Int) -> [Int: PixelRect] {
        var map: [Int: PixelRect] = [:]
        for r in monitors {
            for plan in plans.reversed() {
                if let key = plan.rects.first(where: { $0.value == r })?.key, map[key] == nil {
                    map[key] = PixelRect(x: r.x - originX, y: r.y - originY, width: r.width, height: r.height)
                    break
                }
            }
        }
        return map
    }

    /// Framebuffer rectangle a view with `monitorKey` samples on the desktop now on screen
    /// (input mapping). nil key, or a key the desktop does not map with `wholeIfMissing`: the
    /// whole desktop (or, split per monitor, the primary's region). nil: nothing to show.
    public func sourceRect(monitorKey: Int?, wholeIfMissing: Bool) -> PixelRect? {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        guard let d = desktop else { return nil }
        return Self.resolve(d, key: monitorKey, wholeIfMissing: wholeIfMissing)?.rect
    }

    /// Monitor keys of the desktop on screen (empty: a plain desktop / nothing yet).
    public func shownMonitorKeys() -> Set<Int> {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        guard let d = desktop, d.hasContent else { return [] }
        return Set(d.map.keys)
    }

    /// Diagnostics (HUD / tests): how the desktop on screen is stored.
    public func desktopLayoutDescription() -> String {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        guard let d = desktop else { return "—" }
        let kind = d.isPlain ? "1 texture" : "\(d.regions.count) textures"
        return "\(d.width)×\(d.height), \(kind)"
    }

    /// What a view samples: the region (texture pair) and the rectangle inside the desktop.
    static func resolve(_ d: Desktop, key: Int?, wholeIfMissing: Bool) -> (region: Region, rect: PixelRect)? {
        if let key, let r = d.map[key], let region = d.region(containing: r) { return (region, r) }
        if key != nil, !wholeIfMissing { return nil }
        if d.isPlain { return (d.regions[0], d.regions[0].rect) }
        // split per monitor: no single texture holds the whole desktop; show the primary
        return d.regions.first.map { ($0, $0.rect) }
    }

    func notifyShown(_ keys: Set<Int>) {
        guard let handler = onDesktopShown else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { handler(keys) } }
    }

    /// Size of the desktop currently on screen (may trail the remote size for a few
    /// frames after a resize).
    public func displayedSize() -> (width: Int, height: Int) {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        return (desktop?.width ?? 0, desktop?.height ?? 0)
    }
}
