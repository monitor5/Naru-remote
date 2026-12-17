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
//
// "All displays" (`MonitorMode.all`): the profile's entries are not used; every connected
// display gets one full-screen entry (or a window entry while the session overrides the form),
// with a stable id derived from the display's UUID so a re-plan keeps its window. Primary = the
// display named by `primaryDisplayUUID` (the one the session window was on), else the built-in
// panel, else the Mac main display. A display that appears is added, one that goes is removed.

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
                            maxTotalArea: Int? = nil, codecLimits: Bool = false,
                            primaryDisplayUUID: String? = nil,
                            allDisplaysForm: MonitorEntry.Form = .fullScreen) -> MonitorPlan {
        if settings.monitorMode == .all {
            var s = settings
            s.monitorMode = .multi
            s.monitors = allDisplayEntries(displays: displays, primaryDisplayUUID: primaryDisplayUUID,
                                           form: allDisplaysForm)
            return make(settings: s, displays: displays, windowSizes: windowSizes, retinaDemoted: retinaDemoted,
                        maxMonitors: maxMonitors, maxTotalArea: maxTotalArea, codecLimits: codecLimits)
        }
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
                                    maxTotalArea: maxTotalArea, codecLimits: codecLimits)
        return MonitorPlan(slots: slots, primarySlotID: primarySlot, notes: notes, options: options)
    }

    /// "All displays": one entry per connected display in arrangement order (left to right,
    /// then top to bottom), ids stable per display.
    public static func allDisplayEntries(displays: [LocalDisplay], primaryDisplayUUID: String?,
                                         form: MonitorEntry.Form = .fullScreen) -> [MonitorEntry] {
        let primary = displays.first { $0.uuid == primaryDisplayUUID }
            ?? displays.first { $0.isBuiltIn }
            ?? displays.first { $0.isMain }
            ?? displays.first
        let ordered = displays.sorted { ($0.frame.x, -$0.frame.maxY) < ($1.frame.x, -$1.frame.maxY) }
        return ordered.map { d in
            MonitorEntry(id: stableID(forDisplay: d.uuid), displayUUID: d.uuid, displayName: d.name, form: form,
                         columns: 1, isPrimary: d.uuid == primary?.uuid)
        }
    }

    /// A UUID that is the same for a display every time (its CoreGraphics UUID when it has one).
    static func stableID(forDisplay uuid: String) -> UUID {
        if let u = UUID(uuidString: uuid) { return u }
        // FNV-1a over the string, spread into 16 bytes (virtual / test displays "display-N")
        var h: UInt64 = 0xcbf29ce484222325
        for b in uuid.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        var h2 = h ^ 0x9e3779b97f4a7c15
        h2 = (h2 ^ (h2 >> 33)) &* 0xff51afd7ed558ccd
        let bytes = withUnsafeBytes(of: h.bigEndian) { Array($0) } + withUnsafeBytes(of: h2.bigEndian) { Array($0) }
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}
