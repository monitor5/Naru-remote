// C conversions of the multi-monitor engine values (EngineMonitor / ServerMonitorLayout live in
// NaruCore, MultiMonitor/MonitorEngineBridge.swift). See docs/handoff/multimon.md §4 and §8 (2b).

import NaruCore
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
