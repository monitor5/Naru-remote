// Bridge between the multi-monitor geometry (RemoteLayout) and the NaruEngine monitor API
// (naru_session_set_monitors / naru_session_set_monitor_layout / naru_monitor_report).
// See docs/handoff/multimon.md §4 and §8 (2b).
//
// The value types and conversions are pure Swift (no NaruEngine) so they build in the geometry
// test package (build/multimon-tests/geom); the C calls are in the `canImport(NaruEngine)` part.

import Foundation

/// One monitor as the engine sees it (mirror of `naru_monitor`): remote desktop pixels,
/// primary at (0,0).
public struct EngineMonitor: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var left: Int32, top: Int32
    public var width: UInt32, height: UInt32
    public var isPrimary: Bool
    public var physicalWidthMM: UInt32, physicalHeightMM: UInt32
    public var orientation: UInt32
    public var desktopScale: UInt32, deviceScale: UInt32

    public init(left: Int32, top: Int32, width: UInt32, height: UInt32, isPrimary: Bool,
                physicalWidthMM: UInt32 = 0, physicalHeightMM: UInt32 = 0, orientation: UInt32 = 0,
                desktopScale: UInt32 = 100, deviceScale: UInt32 = 100) {
        self.left = left; self.top = top; self.width = width; self.height = height
        self.isPrimary = isPrimary
        self.physicalWidthMM = physicalWidthMM; self.physicalHeightMM = physicalHeightMM
        self.orientation = orientation
        self.desktopScale = desktopScale; self.deviceScale = deviceScale
    }

    public var rect: PixelRect { PixelRect(x: Int(left), y: Int(top), width: Int(width), height: Int(height)) }
    public var description: String { "\(isPrimary ? "*" : "")\(width)x\(height)@\(left),\(top):\(desktopScale)" }
}

/// What the engine says the server applied (mirror of the useful part of `naru_monitor_report`).
public struct ServerMonitorLayout: Equatable, Sendable {
    public enum Verdict: Equatable, Sendable { case pending, honoured, single, mismatch }
    public enum Source: Equatable, Sendable { case none, resetGraphics, layoutPDU, request, desktop }

    public var generation: UInt64
    public var desktopWidth: Int, desktopHeight: Int
    /// Remote coordinates of framebuffer pixel (0,0).
    public var originX: Int, originY: Int
    /// Primary first, remote coordinates.
    public var monitors: [EngineMonitor]
    public var source: Source
    public var verdict: Verdict
    /// A layout went out and the server has not changed the desktop since. Windows answers in
    /// 0.1–0.5 s; no answer after ~2 s = ignored (real Windows 11 ignores live layouts of 3+
    /// monitors that are not in one row/column — reconnect with the layout instead, §6).
    public var awaitingServer: Bool
    public var sent: [EngineMonitor]
    public var requestedCount: Int

    public init(generation: UInt64 = 0, desktopWidth: Int = 0, desktopHeight: Int = 0, originX: Int = 0,
                originY: Int = 0, monitors: [EngineMonitor] = [], source: Source = .none,
                verdict: Verdict = .pending, awaitingServer: Bool = false, sent: [EngineMonitor] = [],
                requestedCount: Int = 0) {
        self.generation = generation; self.desktopWidth = desktopWidth; self.desktopHeight = desktopHeight
        self.originX = originX; self.originY = originY; self.monitors = monitors; self.source = source
        self.verdict = verdict; self.awaitingServer = awaitingServer; self.sent = sent
        self.requestedCount = requestedCount
    }

    /// Where a monitor sits in the framebuffer (what its view samples; dirty rects are clipped
    /// to this).
    public func framebufferRect(of m: EngineMonitor) -> PixelRect {
        PixelRect(x: Int(m.left) - originX, y: Int(m.top) - originY, width: Int(m.width), height: Int(m.height))
    }

    /// The reported monitor that shows a planned monitor (same remote rectangle), or nil when the
    /// server did not apply it.
    public func reported(for planned: RemoteMonitor) -> EngineMonitor? {
        monitors.first { $0.rect == planned.rect }
    }

    /// True when the server shows exactly the planned layout (every planned monitor present).
    public func matches(_ layout: RemoteLayout) -> Bool {
        verdict == .honoured && monitors.count == layout.monitors.count
            && layout.monitors.allSatisfy { reported(for: $0) != nil }
    }
}

public enum MonitorEngineBridge {
    /// RemoteLayout (from MultiMonitorLayout.compute / MonitorPlan) -> engine monitors, primary
    /// first. The geometry already enforces even widths, 200…8192, contiguity and limits.
    public static func engineMonitors(from layout: RemoteLayout) -> [EngineMonitor] {
        let ordered = layout.monitors.filter(\.isPrimary) + layout.monitors.filter { !$0.isPrimary }
        return ordered.map { m in
            EngineMonitor(left: Int32(m.rect.x), top: Int32(m.rect.y),
                          width: UInt32(m.rect.width), height: UInt32(m.rect.height),
                          isPrimary: m.isPrimary,
                          physicalWidthMM: UInt32(max(0, m.physicalWidthMM)),
                          physicalHeightMM: UInt32(max(0, m.physicalHeightMM)),
                          orientation: UInt32(max(0, m.orientation)),
                          desktopScale: UInt32(min(500, max(100, m.desktopScale))),
                          deviceScale: UInt32(m.deviceScale >= 180 ? 180 : (m.deviceScale >= 140 ? 140 : 100)))
        }
    }

    /// Whether real Windows is expected to take this layout live over Display Control
    /// (observed on Windows 11 build 26300, multimon.md §6): one or two monitors, or all monitors
    /// in one row (same top... any heights) or one column. Otherwise send it at connect time
    /// (reconnect). Heuristic from observation, not documentation.
    public static func windowsTakesLive(_ monitors: [EngineMonitor]) -> Bool {
        if monitors.count <= 2 { return true }
        let sortedX = monitors.sorted { $0.left < $1.left }
        let row = zip(sortedX, sortedX.dropFirst()).allSatisfy { a, b in
            Int(a.left) + Int(a.width) == Int(b.left)
        } && monitors.allSatisfy { $0.top == 0 || $0.isPrimary }
        let sortedY = monitors.sorted { $0.top < $1.top }
        let column = zip(sortedY, sortedY.dropFirst()).allSatisfy { a, b in
            Int(a.top) + Int(a.height) == Int(b.top)
        } && monitors.allSatisfy { $0.left == 0 || $0.isPrimary }
        return row || column
    }
}

#if canImport(NaruEngine)
import NaruEngine

extension EngineMonitor {
    public init(_ m: naru_monitor) {
        self.init(left: m.left, top: m.top, width: m.width, height: m.height,
                  isPrimary: (m.flags & NARU_MONITOR_PRIMARY) != 0,
                  physicalWidthMM: m.physical_width_mm, physicalHeightMM: m.physical_height_mm,
                  orientation: m.orientation, desktopScale: m.desktop_scale, deviceScale: m.device_scale)
    }

    public var cValue: naru_monitor {
        var m = naru_monitor()
        m.left = left; m.top = top; m.width = width; m.height = height
        m.flags = isPrimary ? NARU_MONITOR_PRIMARY : 0
        m.physical_width_mm = physicalWidthMM; m.physical_height_mm = physicalHeightMM
        m.orientation = orientation; m.desktop_scale = desktopScale; m.device_scale = deviceScale
        return m
    }
}

extension ServerMonitorLayout {
    public init(_ r: naru_monitor_report) {
        func list<T>(_ tuple: T, _ n: UInt32) -> [EngineMonitor] {
            withUnsafeBytes(of: tuple) { raw in
                raw.bindMemory(to: naru_monitor.self).prefix(Int(n)).map(EngineMonitor.init)
            }
        }
        let verdict: Verdict
        switch r.verdict {
        case NARU_VERDICT_HONOURED: verdict = .honoured
        case NARU_VERDICT_SINGLE: verdict = .single
        case NARU_VERDICT_MISMATCH: verdict = .mismatch
        default: verdict = .pending
        }
        let source: Source
        switch r.source {
        case NARU_MONITORS_FROM_RESET_GRAPHICS: source = .resetGraphics
        case NARU_MONITORS_FROM_LAYOUT_PDU: source = .layoutPDU
        case NARU_MONITORS_FROM_REQUEST: source = .request
        case NARU_MONITORS_FROM_DESKTOP: source = .desktop
        default: source = .none
        }
        self.init(generation: r.generation, desktopWidth: Int(r.desktop_width), desktopHeight: Int(r.desktop_height),
                  originX: Int(r.origin_x), originY: Int(r.origin_y), monitors: list(r.monitors, r.count),
                  source: source, verdict: verdict, awaitingServer: r.awaiting_server,
                  sent: list(r.sent, r.sent_count), requestedCount: Int(r.requested_count))
    }
}

extension MonitorEngineBridge {
    public enum Failure: Error, Equatable { case status(naru_layout_status) }

    /// Before connecting (after naru_session_set_display / apply_args).
    public static func setInitialLayout(_ session: OpaquePointer, _ layout: RemoteLayout) -> naru_layout_status {
        let c = engineMonitors(from: layout).map(\.cValue)
        return c.withUnsafeBufferPointer { naru_session_set_monitors(session, $0.baseAddress, UInt32($0.count)) }
    }

    /// Live (any thread). NARU_LAYOUT_UNSUPPORTED until the Display Control caps arrived.
    public static func sendLayout(_ session: OpaquePointer, _ layout: RemoteLayout) -> naru_layout_status {
        let c = engineMonitors(from: layout).map(\.cValue)
        return c.withUnsafeBufferPointer { naru_session_set_monitor_layout(session, $0.baseAddress, UInt32($0.count)) }
    }

    public static func displayCaps(_ session: OpaquePointer) -> naru_display_caps? {
        var caps = naru_display_caps()
        return naru_session_get_display_caps(session, &caps) ? caps : nil
    }

    public static func report(_ session: OpaquePointer) -> ServerMonitorLayout? {
        var r = naru_monitor_report()
        return naru_session_get_monitor_report(session, &r) ? ServerMonitorLayout(r) : nil
    }
}
#endif
