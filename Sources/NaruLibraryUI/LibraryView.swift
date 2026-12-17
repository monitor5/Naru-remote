import AppKit
import NaruModel
import SwiftUI

/// Root of the library window: sidebar (scopes, groups, tags) + connection list.
struct LibraryRootView: View {
    @ObservedObject var model: LibraryViewModel
    @State private var columns = NavigationSplitViewVisibility.all

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            SidebarView(model: model)
                .navigationSplitViewColumnWidth(min: 160, ideal: 200, max: 320)
        } detail: {
            ConnectionListPane(model: model)
                .navigationSplitViewColumnWidth(min: 420, ideal: 720)
        }
        .navigationTitle("Naru")
        .toolbar { LibraryToolbar(model: model) }
        .sheet(item: $model.editor) { request in
            ProfileEditorView(model: model, request: request)
        }
        .background(
            Color.clear.sheet(item: $model.prompt) { prompt in
                TextPromptView(prompt: prompt) { model.prompt = nil }
            }
        )
    }
}

// MARK: - Toolbar

struct LibraryToolbar: ToolbarContent {
    @ObservedObject var model: LibraryViewModel

    var body: some ToolbarContent {
        // `.id(model.windowIsKey)`: SwiftUI toolbar items bridged into an AppKit-hosted
        // window do not redraw when the window becomes key, so items whose state never
        // changes would keep their inactive (greyed) look. Re-identifying them on key
        // changes forces the redraw.
        ToolbarItem(placement: .primaryAction) {
            Button {
                model.editSelection()
            } label: {
                Label(L10n.actionEdit, systemImage: "info.circle")
            }
            .help(L10n.helpEdit)
            .disabled(model.selection.count != 1)
            .id(model.windowIsKey)
        }
        ToolbarItem(placement: .primaryAction) {
            SortMenu(model: model)
                .id(model.windowIsKey)
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                model.newConnection()
            } label: {
                Label(L10n.actionNewConnection, systemImage: "plus")
            }
            .help(L10n.helpNewConnection)
            .id(model.windowIsKey)
        }
    }
}

struct SortMenu: View {
    @ObservedObject var model: LibraryViewModel

    var body: some View {
        Menu {
            Picker(L10n.sortBy, selection: Binding(
                get: { model.sortField },
                set: { field in
                    model.sortOrder = [field.comparator(ascending: field.naturalAscending)]
                }
            )) {
                ForEach(SortField.allCases) { field in
                    Text(field.title).tag(field)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Button(model.sortAscending ? L10n.sortDescending : L10n.sortAscending) {
                model.sortOrder = [model.sortField.comparator(ascending: !model.sortAscending)]
            }
        } label: {
            Label(L10n.sortBy, systemImage: "arrow.up.arrow.down")
        }
        .help(L10n.sortBy)
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @ObservedObject var model: LibraryViewModel

    private var selection: Binding<SidebarItem?> {
        Binding(get: { model.sidebar }, set: { if let item = $0 { model.sidebar = item } })
    }

    var body: some View {
        let store = model.store
        let groups = store.groups
        let ungrouped = store.profiles.reduce(0) { $0 + ($1.group.isEmpty ? 1 : 0) }
        let tags = store.tags

        List(selection: selection) {
            Section {
                row(.all, L10n.sidebarAll, "desktopcomputer", store.profiles.count)
                row(.favorites, L10n.sidebarFavorites, "star", store.favorites.count)
                row(.recents, L10n.sidebarRecents, "clock", store.recents().count)
            }

            Section(L10n.sidebarGroups) {
                ForEach(groups, id: \.self) { group in
                    row(.group(group), group, "folder", store.count(inGroup: group))
                        .contextMenu {
                            Button(L10n.actionRenameEllipsis) { model.renameGroup(group) }
                            Button(L10n.actionDeleteGroupEllipsis) { model.deleteGroup(group) }
                        }
                }
                if !groups.isEmpty, ungrouped > 0 {
                    row(.ungrouped, L10n.sidebarUngrouped, "tray", ungrouped)
                }
                if groups.isEmpty {
                    Text(L10n.sidebarNoGroups)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .selectionDisabled()
                }
            }

            if !tags.isEmpty {
                Section(L10n.sidebarTags) {
                    ForEach(tags, id: \.name) { tag in
                        row(.tag(tag.name), tag.name, "tag", tag.count)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Button {
                    model.newGroup()
                } label: {
                    Label(L10n.actionNewGroup, systemImage: "folder.badge.plus")
                }
                .buttonStyle(.borderless)
                .help(L10n.actionNewGroup)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func row(_ item: SidebarItem, _ title: String, _ symbol: String, _ count: Int) -> some View {
        Label(title, systemImage: symbol)
            .lineLimit(1)
            .badge(count)
            .tag(item)
            .dropDestination(for: String.self) { payloads, _ in
                model.handleDrop(payloads, onto: item)
            }
    }
}

// MARK: - List pane

struct ConnectionListPane: View {
    @ObservedObject var model: LibraryViewModel

    var body: some View {
        let rows = model.visibleProfiles
        VStack(spacing: 0) {
            QuickConnectBar(model: model)
            Divider()
            if let typed = model.typedProfile, model.selection.isEmpty {
                AdHocBanner(profile: typed)
                Divider()
            }
            if rows.isEmpty {
                EmptyLibraryView(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ConnectionTable(model: model, rows: rows)
            }
            StatusBar(model: model, visibleCount: rows.count)
        }
    }
}

struct QuickConnectBar: View {
    @ObservedObject var model: LibraryViewModel

    var body: some View {
        HStack(spacing: 8) {
            QuickConnectField(model: model)
                .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

/// Shown while the quick field holds an address and Return would connect to it unsaved.
struct AdHocBanner: View {
    let profile: ConnectionProfile

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "return")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(L10n.adHocConnect(profile.quickLabel))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Text(L10n.adHocSaveHint)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.08))
    }
}

struct ConnectionTable: View {
    @ObservedObject var model: LibraryViewModel
    let rows: [ConnectionProfile]

    var body: some View {
        Table(of: ConnectionProfile.self, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn(L10n.columnName, value: \.sortName) { profile in
                NameCell(profile: profile, phase: model.phase(for: profile.id)) {
                    model.focusSessions(of: profile.id)
                }
            }
            .width(min: 140, ideal: 220)

            TableColumn(L10n.columnAddress, value: \.address) { profile in
                Text(profile.address)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .width(min: 90, ideal: 170)

            TableColumn(L10n.columnUser, value: \.sortUser) { profile in
                Text(profile.accountLabel)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 120)

            TableColumn(L10n.columnGroup, value: \.group) { profile in
                GroupTagsCell(profile: profile)
            }
            .width(min: 70, ideal: 170)

            TableColumn(L10n.columnLastConnected, value: \.sortRecent) { profile in
                Text(RelativeTime.string(for: profile.lastConnected))
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .width(min: 70, ideal: 110)
        } rows: {
            ForEach(rows) { profile in
                TableRow(profile)
                    .draggable(ProfileDrag.payload(profile.id))
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .contextMenu(forSelectionType: UUID.self) { ids in
            ProfileContextMenu(model: model, ids: ids)
        } primaryAction: { ids in
            model.connect(ids)
        }
        .onDeleteCommand { model.deleteSelection() }
    }
}

struct NameCell: View {
    let profile: ConnectionProfile
    let phase: SessionPhase?
    let focus: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if let phase {
                Button(action: focus) {
                    Circle()
                        .fill(phase.color)
                        .frame(width: 8, height: 8)
                        .padding(2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n.sessionIndicatorHelp(phase))
                .accessibilityLabel(L10n.sessionIndicatorHelp(phase))
            } else {
                Image(systemName: "display")
                    .foregroundStyle(.secondary)
                    .imageScale(.small)
                    .frame(width: 12)
                    .accessibilityHidden(true)
            }
            Text(profile.displayName)
                .lineLimit(1)
                .truncationMode(.tail)
            if profile.isFavorite {
                Image(systemName: "star.fill")
                    .imageScale(.small)
                    .foregroundStyle(.yellow)
                    .accessibilityLabel(L10n.sidebarFavorites)
            }
        }
    }
}

extension SessionPhase {
    var color: Color {
        switch self {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .disconnected: return .secondary
        }
    }
}

struct GroupTagsCell: View {
    let profile: ConnectionProfile

    var body: some View {
        // The widest variant that fits the column: never a truncated tag capsule.
        ViewThatFits(in: .horizontal) {
            content(tags: profile.tags.count)
            if profile.tags.count > 1 { content(tags: 1) }
            if !profile.tags.isEmpty { content(tags: 0) }
        }
    }

    private func content(tags shown: Int) -> some View {
        HStack(spacing: 4) {
            if !profile.group.isEmpty {
                Text(profile.group)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .layoutPriority(1)
            }
            ForEach(profile.tags.prefix(shown), id: \.self) { tag in
                TagCapsule(text: tag)
            }
            let hidden = profile.tags.count - shown
            if hidden > 0 {
                TagCapsule(text: shown == 0 && profile.group.isEmpty ? profile.tags[0] + (hidden > 1 ? " +\(hidden - 1)" : "") : "+\(hidden)")
                    .help(profile.tags.joined(separator: ", "))
            }
        }
    }
}

struct TagCapsule: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.secondary.opacity(0.15)))
    }
}

enum RelativeTime {
    @MainActor private static let formatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        formatter.dateTimeStyle = .named
        formatter.locale = L10n.locale
        return formatter
    }()

    @MainActor static func string(for date: Date?, now: Date = Date()) -> String {
        guard let date else { return "—" }
        if now.timeIntervalSince(date) < 60 { return L10n.justNow }
        return formatter.localizedString(for: date, relativeTo: now)
    }
}

// MARK: - Context menu

struct ProfileContextMenu: View {
    @ObservedObject var model: LibraryViewModel
    let ids: Set<UUID>

    var body: some View {
        if ids.isEmpty {
            Button(L10n.actionNewConnectionEllipsis) { model.newConnection() }
        } else {
            Button(L10n.actionConnect) { model.connect(ids) }
            Button(L10n.actionConnectNewWindow) { model.connect(ids, inNewWindow: true) }
            Divider()
            Button(L10n.actionEditEllipsis) { if let id = ids.first { model.edit(id) } }
                .disabled(ids.count != 1)
            Button(L10n.actionDuplicate) { model.duplicate(ids) }
            Button(model.allFavorites(ids) ? L10n.actionUnfavorite : L10n.actionFavorite) {
                model.toggleFavorite(ids)
            }
            Menu(L10n.actionMoveToGroup) {
                Button(L10n.groupNone) { model.move(ids, toGroup: "") }
                Divider()
                ForEach(model.store.groups, id: \.self) { group in
                    Button(group) { model.move(ids, toGroup: group) }
                }
                Divider()
                Button(L10n.actionNewGroupEllipsis) { model.moveToNewGroup(ids) }
            }
            Divider()
            Button(L10n.actionCopyAddress) { model.copyAddress(ids) }
            Button(L10n.actionExportEllipsis) { model.export(ids) }
            Divider()
            Button(L10n.actionDeleteEllipsis, role: .destructive) { model.requestDelete(ids) }
        }
    }
}

// MARK: - Empty states and status

struct EmptyLibraryView: View {
    @ObservedObject var model: LibraryViewModel

    var body: some View {
        if model.store.profiles.isEmpty {
            ContentUnavailableView {
                Label(L10n.emptyLibraryTitle, systemImage: "desktopcomputer")
            } description: {
                Text(L10n.emptyLibraryMessage)
            } actions: {
                HStack {
                    Button(L10n.actionNewConnectionEllipsis) { model.newConnection() }
                        .fixedSize()
                    Button(L10n.actionImportEllipsis) { model.importWithPanel() }
                        .fixedSize()
                }
            }
        } else if model.isSearching {
            ContentUnavailableView {
                Label(L10n.emptySearchTitle, systemImage: "magnifyingglass")
            } description: {
                if let typed = model.typedProfile {
                    Text(L10n.emptySearchConnectHint(typed.quickLabel))
                } else {
                    Text(L10n.emptySearchMessage)
                }
            }
        } else {
            switch model.sidebar {
            case .favorites:
                ContentUnavailableView(L10n.emptyFavoritesTitle, systemImage: "star",
                                       description: Text(L10n.emptyFavoritesMessage))
            case .recents:
                ContentUnavailableView(L10n.emptyRecentsTitle, systemImage: "clock",
                                       description: Text(L10n.emptyRecentsMessage))
            default:
                ContentUnavailableView(L10n.emptyGroupTitle, systemImage: "folder",
                                       description: Text(L10n.emptyGroupMessage))
            }
        }
    }
}

struct StatusBar: View {
    @ObservedObject var model: LibraryViewModel
    let visibleCount: Int

    var body: some View {
        let connected = Set(model.hub.activeSessions.map(\.profileID)).count
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                if let issue = model.store.loadIssue {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(L10n.loadIssue(issue))
                        .lineLimit(2)
                    Button(L10n.actionDismiss) { model.store.dismissLoadIssue() }
                        .buttonStyle(.link)
                } else if let error = model.store.lastSaveError {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityHidden(true)
                    Text(L10n.saveFailed(error))
                        .lineLimit(2)
                } else if let status = model.status {
                    Text(status)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .onTapGesture { model.clearStatus() }
                }
                Spacer(minLength: 8)
                Text(L10n.countSummary(visible: visibleCount, total: model.store.profiles.count, connected: connected))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
        }
    }
}

// MARK: - Text prompt (new / rename group)

struct TextPromptView: View {
    let prompt: TextPrompt
    let dismiss: () -> Void
    @State private var text: String

    init(prompt: TextPrompt, dismiss: @escaping () -> Void) {
        self.prompt = prompt
        self.dismiss = dismiss
        _text = State(initialValue: prompt.initialText)
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(prompt.title).font(.headline)
            if !prompt.message.isEmpty {
                Text(prompt.message).foregroundStyle(.secondary)
            }
            TextField(prompt.placeholder, text: $text)
                .textFieldStyle(.roundedBorder)
                .onSubmit(commit)
            HStack {
                Spacer()
                Button(L10n.actionCancel, role: .cancel, action: dismiss)
                    .keyboardShortcut(.cancelAction)
                Button(prompt.actionTitle, action: commit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 340)
    }

    private func commit() {
        guard !trimmed.isEmpty else { return }
        let action = prompt.onCommit
        let value = trimmed
        dismiss()
        action(value)
    }
}
