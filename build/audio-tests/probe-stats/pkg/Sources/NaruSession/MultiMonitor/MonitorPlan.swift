// Turns a profile's multi-monitor layout (DisplaySettings.monitors) plus the displays that are
// connected now into geometry slots for MultiMonitorLayout, applying the fallback rules for
// absent or conflicting entries. Pure: no AppKit.
//
// Fallback rules (shown in the editor too):
//  - full-screen entry whose display is absent      → skipped
//  - window entry whose display is absent           → opens on the Mac main display instead
//  - a second full-screen entry for one display, or a window entry on a display that is also
//    full screen                                    → skipped (it would be hidden)
//  - no entry marked primary / its display absent   → the entry on the Mac main display, else
//                                                     the first usable entry; several marked →
//                                                     the first
//  - nothing usable                                 → `slots` is empty: one window as today

import Foundation
import NaruModel

public struct MonitorPlan: Equatable, Sendable {
    public struct Slot: Equatable, Sendable {
        /// Geometry input; `display.id` is the slot id used in RemoteLayout.
        public var display: LocalDisplay
        public var entryID: UUID
        public var form: MonitorEntry.Form
        /// Column index for split full-screen displays (0 otherwise).
        public var column: Int
    }

    public enum Note: Equatable, Sendable {
        case displayAbsentSkipped(entry: UUID, name: String)
        case displayAbsentMovedToMain(entry: UUID, name: String)
        case conflictingEntrySkipped(entry: UUID)
        case primaryReassigned
        case nothingUsable
    }

    public var slots: [Slot]
    public var primarySlotID: UInt32?
    public var notes: [Note]

    public var options: LayoutOptions

    public func layout() -> RemoteLayout {
        MultiMonitorLayout.compute(displays: slots.map(\.display), options: options)
    }

    public func slot(for id: UInt32) -> Slot? { slots.first { $0.display.id == id } }

    /// - Parameters:
    ///   - settings: the profile's DisplaySettings (monitors, notch, Retina, scale).
    ///   - displays: the connected displays (DisplayArrangement.current()).
    ///   - windowSizes: current content sizes of windowed monitors (points), by entry id;
    ///     falls back to the entry's saved size, then two thirds of the display.
    ///   - retinaDemoted, maxMonitors, maxTotalArea: session state (adaptive Retina, caps).
    public static func make(settings: DisplaySettings, displays: [LocalDisplay],
                            windowSizes: [UUID: (width: Double, height: Double)] = [:],
                            retinaDemoted: Bool = false, maxMonitors: Int = 16,
                            maxTotalArea: Int? = nil) -> MonitorPlan {
        var notes: [Note] = []
        var slots: [Slot] = []
        var nextID: UInt32 = 1
        let main = displays.first { $0.isMain } ?? displays.first
        var fullScreenDisplays = Set<String>()
        var windowDisplays = Set<String>()
        var primaryEntry: UUID?

        // full-screen entries first, so a window entry can see whether its display is taken
        let ordered = settings.monitors.filter { $0.form == .fullScreen } + settings.monitors.filter { $0.form == .window }
        var usable: [(MonitorEntry, LocalDisplay)] = []
        for e in ordered {
            var host = displays.first { $0.uuid == e.displayUUID }
            if host == nil {
                if e.form == .window, let m = main {
                    host = m
                    notes.append(.displayAbsentMovedToMain(entry: e.id, name: e.displayName))
                } else {
                    notes.append(.displayAbsentSkipped(entry: e.id, name: e.displayName))
                    continue
                }
            }
            guard let d = host else { continue }
            switch e.form {
            case .fullScreen:
                if fullScreenDisplays.contains(d.uuid) || windowDisplays.contains(d.uuid) {
                    notes.append(.conflictingEntrySkipped(entry: e.id)); continue
                }
                fullScreenDisplays.insert(d.uuid)
            case .window:
                if fullScreenDisplays.contains(d.uuid) { notes.append(.conflictingEntrySkipped(entry: e.id)); continue }
                windowDisplays.insert(d.uuid)
            }
            usable.append((e, d))
        }
        // keep the profile's order for the remaining logic (stable slot ids)
        usable.sort { a, b in
            (settings.monitors.firstIndex { $0.id == a.0.id } ?? 0) < (settings.monitors.firstIndex { $0.id == b.0.id } ?? 0)
        }

        if let p = usable.first(where: { $0.0.isPrimary && displays.contains($0.1) && $0.1.uuid == $0.0.displayUUID }) {
            primaryEntry = p.0.id
        } else if !usable.isEmpty {
            primaryEntry = (usable.first { $0.1.id == main?.id } ?? usable.first)?.0.id
            if settings.monitors.contains(where: \.isPrimary) { notes.append(.primaryReassigned) }
        }

        var primarySlot: UInt32?
        for (e, d) in usable {
            switch e.form {
            case .fullScreen:
                let n = min(3, max(1, e.columns))
                let w = d.frame.width / Double(n)
                for c in 0..<n {
                    var s = d
                    s.id = nextID
                    s.displayID = d.id
                    s.frame = MMRect(x: d.frame.x + w * Double(c), y: d.frame.y, width: w, height: d.frame.height)
                    s.physicalWidthMM = d.physicalWidthMM / Double(n)
                    s.isMain = false
                    if e.id == primaryEntry && c == 0 { primarySlot = nextID }
                    slots.append(Slot(display: s, entryID: e.id, form: .fullScreen, column: c))
                    nextID += 1
                }
            case .window:
                var s = d
                s.id = nextID
                s.displayID = d.id
                s.topInset = 0
                s.isMain = false
                let size = windowSizes[e.id]
                s.contentWidth = size?.width ?? e.windowWidth ?? (d.frame.width * 2 / 3).rounded()
                s.contentHeight = size?.height ?? e.windowHeight ?? (d.frame.height * 2 / 3).rounded()
                if e.id == primaryEntry { primarySlot = nextID }
                slots.append(Slot(display: s, entryID: e.id, form: .window, column: 0))
                nextID += 1
            }
        }
        if slots.isEmpty { notes.append(.nothingUsable) }
        let options = LayoutOptions(retina: settings.useRetinaResolution && !retinaDemoted,
                                    remoteScalePercent: settings.remoteScalePercent, primaryID: primarySlot,
                                    useNotchArea: settings.useNotchArea, maxMonitors: maxMonitors,
                                    maxTotalArea: maxTotalArea)
        return MonitorPlan(slots: slots, primarySlotID: primarySlot, notes: notes, options: options)
    }
}
