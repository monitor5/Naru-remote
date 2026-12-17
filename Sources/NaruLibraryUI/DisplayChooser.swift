import AppKit
import CoreGraphics
import NaruModel
import SwiftUI

/// One Mac display as the profile editor shows it. Displays are remembered by UUID
/// (CGDisplayCreateUUIDFromDisplayID), so a display saved in a profile may be absent now.
struct EditorDisplay: Identifiable, Hashable {
    var id: String { uuid }
    var uuid: String
    var name: String
    /// Points, Cocoa global coordinates.
    var frame: CGRect
    var isMain: Bool
    var hasNotch: Bool
}

enum DisplayInventory {
    /// The displays connected now, in NSScreen order (main display first).
    @MainActor
    static func current() -> [EditorDisplay] {
        var seen = Set<String>()
        return NSScreen.screens.compactMap { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            else { return nil }
            let uuid = uuidString(id)
            guard seen.insert(uuid).inserted else { return nil }
            return EditorDisplay(uuid: uuid, name: screen.localizedName, frame: screen.frame,
                                 isMain: CGDisplayIsMain(id) != 0, hasNotch: screen.safeAreaInsets.top > 0)
        }
    }

    /// Same identity the session uses (DisplayArrangement.uuid in NaruSession).
    static func uuidString(_ id: CGDirectDisplayID) -> String {
        guard let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
              let s = CFUUIDCreateString(nil, u) as String? else { return "display-\(id)" }
        return s
    }
}

/// What the editor offers per display (the model can hold more; the editor edits the first
/// entry of each display and leaves any others untouched).
enum DisplayUse: Hashable {
    case off, fullScreen, window
}

// MARK: - arrangement miniature

/// A miniature of the current arrangement: each display in place, showing how the session
/// uses it (off, full screen — split into columns —, or a window), the remote main display
/// marked by a taskbar strip. Tapping a display cycles off → full screen → window.
struct DisplayArrangementPreview: View {
    let displays: [EditorDisplay]
    let use: (EditorDisplay) -> (DisplayUse, columns: Int, primary: Bool)
    var onTap: ((EditorDisplay) -> Void)?

    var body: some View {
        GeometryReader { geo in
            let union = displays.reduce(CGRect.null) { $0.union($1.frame) }
            let scale = union.isNull ? 1 : min((geo.size.width - 8) / union.width, (geo.size.height - 8) / union.height)
            let offsetX = (geo.size.width - union.width * scale) / 2
            let offsetY = (geo.size.height - union.height * scale) / 2
            ZStack(alignment: .topLeading) {
                ForEach(Array(displays.enumerated()), id: \.element.uuid) { index, d in
                    let r = CGRect(x: offsetX + (d.frame.minX - union.minX) * scale,
                                   y: offsetY + (union.maxY - d.frame.maxY) * scale, // flip: Cocoa y up
                                   width: d.frame.width * scale, height: d.frame.height * scale)
                    tile(d, number: index + 1, size: r.size)
                        .frame(width: max(1, r.width - 4), height: max(1, r.height - 4))
                        .offset(x: r.minX + 2, y: r.minY + 2)
                }
            }
        }
        .frame(height: 132)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.displaysArrangement)
    }

    @ViewBuilder
    private func tile(_ d: EditorDisplay, number: Int, size: CGSize) -> some View {
        let (mode, columns, primary) = use(d)
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        ZStack {
            shape.fill(Color.secondary.opacity(0.14))
            switch mode {
            case .off:
                EmptyView()
            case .fullScreen:
                HStack(spacing: 2) {
                    ForEach(0..<max(1, columns), id: \.self) { _ in
                        Rectangle().fill(Color.accentColor.opacity(0.85))
                    }
                }
                .clipShape(shape)
            case .window:
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.accentColor.opacity(0.85))
                    .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.55)).frame(height: 4) }
                    .frame(width: size.width * 0.62, height: size.height * 0.62)
            }
            shape.strokeBorder(mode == .off ? Color.secondary.opacity(0.5) : Color.accentColor, lineWidth: 1)
            if primary {
                VStack { Spacer(); Rectangle().fill(Color.white.opacity(0.9)).frame(height: 3).padding(.horizontal, 6).padding(.bottom, 5) }
            }
            // number + name on a dark capsule: readable over any fill, never wider than the tile
            HStack(spacing: 4) {
                Text("\(number)").font(.system(size: 11, weight: .bold)).monospacedDigit()
                if size.width > 90 {
                    Text(d.name).font(.system(size: 9, weight: .medium)).lineLimit(1).truncationMode(.middle)
                }
            }
            .foregroundStyle(Color.white)
            .frame(maxWidth: max(14, size.width - 26))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Color.black.opacity(0.55), in: Capsule())
        }
        .contentShape(shape)
        .onTapGesture { onTap?(d) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(number). \(d.name)")
        .accessibilityValue(mode == .off ? L10n.displayUseOff : (mode == .window ? L10n.displayUseWindow : L10n.displayUseFull))
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Display tab section

/// The Display tab's "Displays" section: one window as today, or a per-display layout.
struct DisplaysSection: View {
    @Binding var display: DisplaySettings
    /// Injected for screenshots/tests; nil = the live hardware state.
    var connectedOverride: [EditorDisplay]?
    @ObservedObject private var monitor = DisplayInventoryMonitor.shared

    /// The displays connected now: kept current automatically (DisplayInventoryMonitor).
    private var connected: [EditorDisplay] { connectedOverride ?? monitor.displays }

    private var multiAllowed: Bool { display.sizing == .followWindow }

    var body: some View {
        Section {
            Picker(L10n.fieldDisplays, selection: modeBinding) {
                Text(L10n.displaysSingle).tag(DisplaySettings.MonitorMode.single)
                Text(L10n.displaysMulti).tag(DisplaySettings.MonitorMode.multi)
                Text(L10n.displaysAll).tag(DisplaySettings.MonitorMode.all)
            }
            .pickerStyle(.radioGroup)
            .disabled(!multiAllowed)
            if !multiAllowed {
                Caption(display.monitorMode == .single ? L10n.displaysNeedsFollow : L10n.displaysNeedsFollowInactive)
            } else if display.monitorMode == .single {
                Caption(L10n.displaysSingleCaption)
            } else if display.monitorMode == .all {
                // read-only: every connected display is one full-screen remote monitor
                DisplayArrangementPreview(displays: connected, use: { _ in (.fullScreen, 1, false) }, onTap: nil)
                HStack(alignment: .firstTextBaseline) {
                    Caption(L10n.displaysSummary(connected.count))
                    refreshButton
                }
                Caption(L10n.displaysAllCaption)
            } else {
                DisplayArrangementPreview(displays: connected, use: useOf, onTap: { cycle($0) })
                HStack(alignment: .firstTextBaseline) {
                    Caption(summary)
                    refreshButton
                }
                ForEach(connected) { d in displayRow(d) }
                ForEach(absentEntries) { e in absentRow(e) }
                Picker(L10n.displaysPrimary, selection: primaryBinding) {
                    ForEach(display.monitors.filter { e in display.monitors.first { $0.displayUUID == e.displayUUID }?.id == e.id }) { e in
                        Text(connected.contains { $0.uuid == e.displayUUID }
                             ? name(of: e) : "\(name(of: e)) — \(L10n.displayNotConnected)")
                            .tag(Optional(e.id))
                    }
                }
                .disabled(display.monitors.isEmpty)
                Caption(L10n.displaysPrimaryCaption)
            }
        } header: {
            Text(L10n.sectionDisplays)
        }
        .onAppear { monitor.retain() }
        .onDisappear { monitor.release() }
        if connected.contains(where: \.hasNotch) || display.useNotchArea {
            Section {
                Toggle(isOn: $display.useNotchArea) {
                    Text(L10n.displaysNotch)
                    Text(L10n.displaysNotchCaption)
                }
            }
        }
    }

    private var refreshButton: some View {
        Button {
            monitor.refreshNow()
        } label: {
            Label(L10n.displaysRefresh, systemImage: "arrow.clockwise")
        }
        .controlSize(.small)
        .help(L10n.displaysRefreshHelp)
    }

    // MARK: model helpers

    private var modeBinding: Binding<DisplaySettings.MonitorMode> {
        Binding(get: { display.monitorMode }, set: { mode in
            display.monitorMode = mode
            if mode == .multi, display.monitors.isEmpty {
                // a sensible start: every connected display full screen, the main one primary
                display.monitors = connected.map {
                    MonitorEntry(displayUUID: $0.uuid, displayName: $0.name, form: .fullScreen, isPrimary: $0.isMain)
                }
                if !display.monitors.contains(where: \.isPrimary), !display.monitors.isEmpty { display.monitors[0].isPrimary = true }
            }
        })
    }

    private func entryIndex(_ uuid: String) -> Int? { display.monitors.firstIndex { $0.displayUUID == uuid } }

    private func useOf(_ d: EditorDisplay) -> (DisplayUse, columns: Int, primary: Bool) {
        guard let i = entryIndex(d.uuid) else { return (.off, 1, false) }
        let e = display.monitors[i]
        return (e.form == .window ? .window : .fullScreen, e.columns, e.isPrimary)
    }

    private func setUse(_ d: EditorDisplay, _ use: DisplayUse) {
        let i = entryIndex(d.uuid)
        switch use {
        case .off:
            guard let i else { return }
            let wasPrimary = display.monitors[i].isPrimary
            display.monitors.removeAll { $0.displayUUID == d.uuid }
            if wasPrimary, !display.monitors.isEmpty { display.monitors[0].isPrimary = true }
        case .fullScreen, .window:
            let form: MonitorEntry.Form = use == .window ? .window : .fullScreen
            if let i {
                display.monitors[i].form = form
                display.monitors[i].displayName = d.name
            } else {
                display.monitors.append(MonitorEntry(displayUUID: d.uuid, displayName: d.name, form: form,
                                                     isPrimary: display.monitors.isEmpty))
            }
        }
    }

    private func cycle(_ d: EditorDisplay) {
        switch useOf(d).0 {
        case .off: setUse(d, .fullScreen)
        case .fullScreen: setUse(d, .window)
        case .window: setUse(d, .off)
        }
    }

    private var primaryBinding: Binding<UUID?> {
        Binding(get: { display.monitors.first(where: \.isPrimary)?.id ?? display.monitors.first?.id },
                set: { id in for i in display.monitors.indices { display.monitors[i].isPrimary = display.monitors[i].id == id } })
    }

    private var absentEntries: [MonitorEntry] {
        display.monitors.filter { e in !connected.contains { $0.uuid == e.displayUUID } }
    }

    private func name(of e: MonitorEntry) -> String {
        if let d = connected.first(where: { $0.uuid == e.displayUUID }) { return d.name }
        return e.displayName.isEmpty ? L10n.displayUnknown : e.displayName
    }

    private var remoteMonitorCount: Int {
        var seen = Set<String>()
        return display.monitors.reduce(0) { n, e in
            guard seen.insert(e.displayUUID).inserted || e.form == .window else { return n }
            return n + (e.form == .fullScreen ? min(3, max(1, e.columns)) : 1)
        }
    }

    private var summary: String {
        let absent = absentEntries.count
        let base = L10n.displaysSummary(remoteMonitorCount)
        return absent > 0 ? base + " " + L10n.displaysSummaryAbsent(absent) : base
    }

    // MARK: rows

    @ViewBuilder
    private func displayRow(_ d: EditorDisplay) -> some View {
        let use = useOf(d).0
        Picker(selection: Binding(get: { use }, set: { setUse(d, $0) })) {
            Text(L10n.displayUseOff).tag(DisplayUse.off)
            Text(L10n.displayUseFull).tag(DisplayUse.fullScreen)
            Text(L10n.displayUseWindow).tag(DisplayUse.window)
        } label: {
            Text(d.name)
            if d.isMain { Text(L10n.displayMainMenuBar) }
        }
        if let i = entryIndex(d.uuid) {
            if display.monitors[i].form == .fullScreen {
                Picker(L10n.displayColumns, selection: $display.monitors[i].columns) {
                    Text(L10n.displayColumnsOne).tag(1)
                    Text(L10n.displayColumnsN(2)).tag(2)
                    Text(L10n.displayColumnsN(3)).tag(3)
                }
                .padding(.leading, 16)
            } else {
                HStack {
                    Text(L10n.displayWindowSize)
                    Spacer()
                    sizeField($display.monitors[i].windowWidth, placeholder: Int(d.frame.width * 2 / 3), label: L10n.fieldWidth)
                    Text("×").foregroundStyle(.secondary)
                    sizeField($display.monitors[i].windowHeight, placeholder: Int(d.frame.height * 2 / 3), label: L10n.fieldHeight)
                    Text(L10n.displayPoints).foregroundStyle(.secondary)
                }
                .padding(.leading, 16)
            }
        }
    }

    private func sizeField(_ value: Binding<Double?>, placeholder: Int, label: String) -> some View {
        TextField(label, value: Binding(
            get: { value.wrappedValue.map { Int($0) } },
            set: { value.wrappedValue = $0.map { Double(min(8192, max(320, $0))) } }),
                  format: .number.grouping(.never), prompt: Text(String(placeholder)))
            .labelsHidden()
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            .frame(width: 64)
    }

    @ViewBuilder
    private func absentRow(_ e: MonitorEntry) -> some View {
        // Remembered but absent: dimmed, with an explicit "not connected" badge, never drawn in
        // the arrangement picture, so it cannot be mistaken for a connected display.
        HStack {
            Image(systemName: "display.trianglebadge.exclamationmark")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name(of: e)).foregroundStyle(.secondary)
                    Text(L10n.displayNotConnected)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.6), lineWidth: 1))
                }
                Text(e.form == .window ? L10n.displayAbsentWindow : L10n.displayAbsentFull)
                    .font(.caption).foregroundStyle(.tertiary)
            }
            Spacer()
            Button(L10n.displayForget) {
                let wasPrimary = e.isPrimary
                display.monitors.removeAll { $0.id == e.id }
                if wasPrimary, !display.monitors.isEmpty { display.monitors[0].isPrimary = true }
            }
            .controlSize(.small)
        }
    }
}

extension DisplayInventory {
    /// Screenshot/test hook: a fixed display list instead of the hardware (nil in the app).
    nonisolated(unsafe) static var override: [EditorDisplay]?
}

/// The connected displays, kept current while anyone shows them: re-read (settled, geometry
/// compared, EDR/brightness noise ignored) on didChangeScreenParameters and CoreGraphics
/// reconfiguration begin/end, plus a manual refresh. Reads only; never changes a display.
@MainActor
final class DisplayInventoryMonitor: ObservableObject {
    static let shared = DisplayInventoryMonitor()

    @Published private(set) var displays: [EditorDisplay]
    @Published private(set) var lastRead = Date()
    private let detector: SettledChangeDetector<[EditorDisplay]>
    private let triggers: DisplayChangeTriggers
    private var users = 0

    init(read: @escaping @MainActor () -> [EditorDisplay] = { DisplayInventory.current() },
         center: NotificationCenter = .default, useCoreGraphics: Bool = true, interval: TimeInterval = 0.3) {
        detector = SettledChangeDetector(interval: interval, read: read)
        triggers = DisplayChangeTriggers(center: center, useCoreGraphics: useCoreGraphics)
        displays = detector.value
        detector.onChange = { [weak self] now in
            self?.displays = now
            self?.lastRead = Date()
        }
        triggers.onTrigger = { [weak self] in self?.detector.trigger() }
        triggers.onBeginConfiguration = { [weak self] in self?.detector.beginConfiguration() }
        triggers.onEndConfiguration = { [weak self] in self?.detector.endConfiguration() }
    }

    /// Start watching (balanced by release()); also re-reads, since displays may have changed
    /// while nobody watched.
    func retain() {
        users += 1
        if users == 1 { triggers.start() }
        refreshNow()
    }

    func release() {
        users = max(0, users - 1)
        if users == 0 { triggers.stop(); detector.cancel() }
    }

    /// Re-read the hardware state now ("Refresh displays").
    func refreshNow() {
        detector.refreshNow()
        lastRead = Date()
    }

    var triggerCount: Int { detector.triggerCount }
    var readCount: Int { detector.readCount }
}
