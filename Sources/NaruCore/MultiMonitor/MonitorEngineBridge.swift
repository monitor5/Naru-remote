// Bridge between the multi-monitor geometry (RemoteLayout) and the NaruEngine monitor API
// (naru_session_set_monitors / naru_session_set_monitor_layout / naru_monitor_report).
// See docs/handoff/multimon.md §4 and §8 (2b).
//
// The value types and conversions are pure Swift (NaruCore, no NaruEngine); the C conversions
// are in NaruSession (MultiMonitor/MonitorEngineBridge+Engine.swift).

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
