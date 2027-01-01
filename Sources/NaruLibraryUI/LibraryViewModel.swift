import AppKit
import Combine
import Foundation
import NaruCore
import UniformTypeIdentifiers

enum SidebarItem: Hashable {
    case all
    case favorites
    case recents
    case ungrouped
    case group(String)
    case tag(String)
}

enum SortField: String, CaseIterable, Identifiable {
    case name, address, user, group, recent

    var id: String { rawValue }

    var keyPath: PartialKeyPath<ConnectionProfile> {
        switch self {
        case .name: return \ConnectionProfile.sortName
        case .address: return \ConnectionProfile.address
        case .user: return \ConnectionProfile.sortUser
        case .group: return \ConnectionProfile.group
        case .recent: return \ConnectionProfile.sortRecent
        }
    }

    func comparator(ascending: Bool) -> KeyPathComparator<ConnectionProfile> {
        let order: SortOrder = ascending ? .forward : .reverse
        switch self {
        case .name: return KeyPathComparator(\ConnectionProfile.sortName, comparator: .localizedStandard, order: order)
        case .address: return KeyPathComparator(\ConnectionProfile.address, comparator: .localizedStandard, order: order)
        case .user: return KeyPathComparator(\ConnectionProfile.sortUser, comparator: .localizedStandard, order: order)
        case .group: return KeyPathComparator(\ConnectionProfile.group, comparator: .localizedStandard, order: order)
        case .recent: return KeyPathComparator(\ConnectionProfile.sortRecent, order: order)
        }
    }

    var title: String {
        switch self {
        case .name: return L10n.columnName
        case .address: return L10n.columnAddress
        case .user: return L10n.columnUser
        case .group: return L10n.columnGroup
        case .recent: return L10n.columnLastConnected
        }
    }

    /// The direction people expect when they first pick the field.
    var naturalAscending: Bool { self != .recent }
}

extension ConnectionProfile {
    var sortName: String { displayName }
    var sortUser: String { accountLabel }
    var sortRecent: Date { lastConnected ?? .distantPast }

    /// `DOMAIN\user`, `user`, or empty.
    var accountLabel: String {
        if username.isEmpty { return "" }
        if domain.isEmpty || username.contains("@") { return username }
        return domain + "\\" + username
    }

    /// `user@host:port` as shown for an unsaved quick connection.
    var quickLabel: String {
        let account = accountLabel
        return account.isEmpty ? address : account + "@" + address
    }
}

enum PasswordChange {
    case keep
    case set(String)
    case remove
}

struct EditorRequest: Identifiable {
    let id = UUID()
    var profile: ConnectionProfile
    var isNew: Bool
    /// The editor section shown first.
    var tab: EditorTab = .general
}

struct TextPrompt: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var placeholder: String
    var initialText: String
    var actionTitle: String
    var onCommit: (String) -> Void
}

enum ProfileDrag {
    static let prefix = "naru-profile:"

    static func payload(_ id: UUID) -> String { prefix + id.uuidString }

    static func ids(from payloads: [String]) -> Set<UUID> {
        Set(payloads.compactMap { text in
            text.hasPrefix(prefix) ? UUID(uuidString: String(text.dropFirst(prefix.count))) : nil
        })
    }
}

/// State and actions of the library window.
@MainActor
final class LibraryViewModel: ObservableObject {
    static let defaultsKeySortField = "librarySortField"
    static let defaultsKeySortAscending = "librarySortAscending"

    let store: ConnectionStore
    let credentials: CredentialStoring
    let hub: SessionHub
    let defaults: UserDefaults

    @Published var sidebar: SidebarItem = .all {
        didSet { sidebarChanged(from: oldValue) }
    }
    @Published var selection: Set<UUID> = []
    @Published var query: String = "" {
        didSet {
            guard query != oldValue else { return }
            showQueryInField?(query)
            queryChanged()
        }
    }
    @Published var sortOrder: [KeyPathComparator<ConnectionProfile>] {
        didSet { persistSort() }
    }
    @Published var editor: EditorRequest?
    @Published var prompt: TextPrompt?
    @Published private(set) var status: String?
    /// Mirrors the library window's key state (see `LibraryToolbar`).
    @Published var windowIsKey = false

    /// Set by the window controller.
    weak var window: NSWindow?
    /// Asks before a connection described by a link or an opened file is made (tests replace it).
    lazy var confirmExternal: (ConnectionProfile) -> Bool = { [weak self] in self?.askExternal($0) ?? false }
    /// Set by the quick-connect field once it exists.
    var focusQuickField: (() -> Void)?
    /// Set by the quick-connect field: mirrors a changed `query` into the field at once.
    var showQueryInField: ((String) -> Void)?

    private var sortBeforeRecents: [KeyPathComparator<ConnectionProfile>]?
    private var statusToken = 0
    private var lastOpen: (id: UUID, time: Date)?
    private var cancellables: Set<AnyCancellable> = []

    init(store: ConnectionStore,
         credentials: CredentialStoring,
         hub: SessionHub? = nil,
         defaults: UserDefaults = .standard) {
        self.store = store
        self.credentials = credentials
        self.hub = hub ?? SessionHub.shared
        self.defaults = defaults

        let field = defaults.string(forKey: Self.defaultsKeySortField).flatMap(SortField.init(rawValue:)) ?? .name
        let ascending = defaults.object(forKey: Self.defaultsKeySortAscending) as? Bool ?? field.naturalAscending
        self.sortOrder = [field.comparator(ascending: ascending)]

        store.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        self.hub.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        store.$profiles
            .sink { [weak self] profiles in
                guard let self else { return }
                let ids = Set(profiles.map(\.id))
                if !self.selection.isSubset(of: ids) { self.selection.formIntersection(ids) }
            }
            .store(in: &cancellables)
    }

    // MARK: - What the list shows

    var sortField: SortField {
        guard let first = sortOrder.first else { return .name }
        return SortField.allCases.first { $0.keyPath == first.keyPath } ?? .name
    }

    var sortAscending: Bool {
        sortOrder.first.map { $0.order == .forward } ?? true
    }

    func setSort(_ field: SortField) {
        let ascending = field == sortField ? !sortAscending : field.naturalAscending
        sortOrder = [field.comparator(ascending: ascending)]
    }

    private func persistSort() {
        guard sidebar != .recents else { return }
        defaults.set(sortField.rawValue, forKey: Self.defaultsKeySortField)
        defaults.set(sortAscending, forKey: Self.defaultsKeySortAscending)
    }

    private func sidebarChanged(from old: SidebarItem) {
        guard sidebar != old else { return }
        if sidebar == .recents {
            sortBeforeRecents = sortOrder
            sortOrder = [SortField.recent.comparator(ascending: false)]
        } else if old == .recents, let saved = sortBeforeRecents {
            sortBeforeRecents = nil
            sortOrder = saved
        }
    }

    func profiles(in item: SidebarItem) -> [ConnectionProfile] {
        switch item {
        case .all: return store.profiles
        case .favorites: return store.favorites
        case .recents: return store.recents()
        case .ungrouped: return store.profiles.filter { $0.group.isEmpty }
        case .group(let name): return store.profiles.filter { $0.group == name }
        case .tag(let tag): return store.profiles.filter { $0.tags.contains(tag) }
        }
    }

    /// The rows of the main list: sidebar scope, then search, then sort.
    var visibleProfiles: [ConnectionProfile] {
        ConnectionStore.filter(profiles(in: sidebar), query: query).sorted(using: sortOrder)
    }

    var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The address typed into the quick-connect field, when it is one.
    var typedProfile: ConnectionProfile? {
        guard isSearching else { return nil }
        return QuickConnectParser.profile(from: query, base: NaruPreferences.newProfile(in: defaults))
    }

    private func queryChanged() {
        guard isSearching else { return }
        // Searching always looks at the whole library.
        if sidebar != .all { sidebar = .all }
        let matches = visibleProfiles
        if let typed = typedProfile {
            let exact = matches.first { candidate in
                candidate.host.caseInsensitiveCompare(typed.host) == .orderedSame
                    && candidate.port == typed.port
                    && (typed.username.isEmpty || candidate.username.caseInsensitiveCompare(typed.username) == .orderedSame)
            }
            if let exact {
                selection = [exact.id]
                return
            }
            if QuickConnectParser.looksLikeExplicitAddress(query) || matches.isEmpty {
                // Return connects to what was typed.
                selection = []
                return
            }
        }
        selection = matches.first.map { [$0.id] } ?? []
    }

    /// ↑ / ↓ pressed in the quick-connect field.
    func moveSelection(by delta: Int) {
        let rows = visibleProfiles
        guard !rows.isEmpty else { return }
        if let current = selection.first, selection.count == 1,
           let index = rows.firstIndex(where: { $0.id == current }) {
            let next = index + delta
            if next < 0 {
                if typedProfile != nil { selection = [] }
            } else if next < rows.count {
                selection = [rows[next].id]
            }
        } else if delta > 0 {
            selection = [rows[0].id]
        }
    }

    /// Return (or ⌘Return when `save`) in the quick-connect field.
    func submitQuickField(save: Bool) {
        if save {
            guard let typed = typedProfile else {
                NSSound.beep()
                return
            }
            let target: ConnectionProfile
            if let existing = store.existingProfile(host: typed.host, port: typed.port,
                                                    username: typed.username, domain: typed.domain) {
                target = existing
            } else {
                if queryIsLink, !confirmExternal(typed) { return }
                store.add(typed)
                target = typed
            }
            query = ""
            selection = [target.id]
            open(target)
            return
        }

        if selection.count == 1, let id = selection.first, let profile = store.profile(id: id) {
            query = ""
            selection = [id]
            open(profile)
        } else if let typed = typedProfile {
            // A pasted rdp:// link can carry settings the field does not show.
            if queryIsLink, !confirmExternal(typed) { return }
            query = ""
            open(typed)
        } else {
            NSSound.beep()
        }
    }

    private var queryIsLink: Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
            .range(of: "rdp://", options: [.caseInsensitive, .anchored]) != nil
    }

    // MARK: - Sessions

    func sessions(for profileID: UUID) -> [ActiveSession] {
        hub.sessions(for: profileID)
    }

    /// The most "alive" phase among the profile's sessions; nil when there is none.
    func phase(for profileID: UUID) -> SessionPhase? {
        let phases = sessions(for: profileID).map(\.phase)
        for candidate in [SessionPhase.connected, .reconnecting, .connecting, .disconnected] where phases.contains(candidate) {
            return candidate
        }
        return nil
    }

    func focusSessions(of profileID: UUID) {
        guard let focus = hub.focusSession else { return }
        for session in sessions(for: profileID) { focus(session.id) }
    }

    func closeSessions(of ids: Set<UUID>) {
        guard let close = hub.closeSession else { return }
        for id in ids {
            for session in sessions(for: id) { close(session.id) }
        }
    }

    /// Opens a session for the profile. Passwords come from the Keychain when the
    /// profile is a saved one.
    func open(_ profile: ConnectionProfile, inNewWindow: Bool = false) {
        guard !profile.host.trimmingCharacters(in: .whitespaces).isEmpty else {
            if store.contains(profile.id) { editor = EditorRequest(profile: profile, isNew: false) }
            return
        }
        guard let openSession = hub.openSession else {
            presentAlert(title: L10n.alertNoSessionLayerTitle, message: L10n.alertNoSessionLayerMessage)
            return
        }
        // Return + double-click (or a key repeat) must not open the same desktop twice.
        let now = Date()
        if !inNewWindow, let last = lastOpen, last.id == profile.id, now.timeIntervalSince(last.time) < 0.4 { return }
        lastOpen = (profile.id, now)

        var password: String?
        var gatewayPassword: String?
        if store.contains(profile.id) {
            password = credentials.password(for: profile.id, kind: .desktop)
            if profile.gateway.enabled, !profile.gateway.useSessionCredentials {
                gatewayPassword = credentials.password(for: profile.id, kind: .gateway)
            }
        }
        openSession(SessionRequest(profile: profile, password: password, gatewayPassword: gatewayPassword,
                                   newWindow: inNewWindow))
    }

    func connect(_ ids: Set<UUID>, inNewWindow: Bool = false) {
        // In list order, so several windows open predictably.
        for profile in store.profiles where ids.contains(profile.id) {
            open(profile, inNewWindow: inNewWindow)
        }
    }

    func connectSelection() {
        connect(selection)
    }

    /// `SessionHub.sessionDidConnect`
    func sessionDidConnect(_ profileID: UUID) {
        store.markConnected(profileID)
    }

    /// `SessionHub.saveCredentials`. Unknown ids (unsaved quick connections) are ignored.
    func saveCredentials(_ item: CredentialsToSave) {
        let id = item.profileID
        guard let profile = store.profile(id: id) else { return }
        if !item.password.isEmpty {
            do {
                try credentials.setPassword(item.password, for: id, kind: item.isGateway ? .gateway : .desktop,
                                            label: keychainLabel(for: profile, gateway: item.isGateway))
            } catch {
                reportKeychain(error)
            }
        }
        let account = QuickConnectParser.splitAccount(item.username)
        let username = account.username
        let domain = account.domain.isEmpty ? item.domain : account.domain
        guard !username.isEmpty else { return }
        store.modify(id) { profile in
            if item.isGateway {
                if profile.gateway.username != username || profile.gateway.domain != domain {
                    profile.gateway.username = username
                    profile.gateway.domain = domain
                    // The gateway now has an account of its own.
                    profile.gateway.useSessionCredentials = false
                }
            } else if profile.username != username || profile.domain != domain {
                profile.username = username
                profile.domain = domain
            }
        }
    }

    func keychainLabel(for profile: ConnectionProfile, gateway: Bool) -> String {
        gateway ? "Naru: \(profile.displayName) (gateway)" : "Naru: \(profile.displayName)"
    }

    // MARK: - Editing

    func newConnection() {
        var profile = NaruPreferences.newProfile(in: defaults)
        if case .group(let name) = sidebar { profile.group = name }
        if case .tag(let tag) = sidebar { profile.tags = [tag] }
        if sidebar == .favorites { profile.isFavorite = true }
        // An address already typed into the quick field is the obvious starting point.
        if let typed = typedProfile, selection.isEmpty {
            profile.host = typed.host
            profile.port = typed.port
            profile.username = typed.username
            profile.domain = typed.domain
        }
        editor = EditorRequest(profile: profile, isNew: true)
    }

    func edit(_ id: UUID) {
        guard let profile = store.profile(id: id) else { return }
        editor = EditorRequest(profile: profile, isNew: false)
    }

    func editSelection() {
        guard selection.count == 1, let id = selection.first else {
            if !selection.isEmpty { NSSound.beep() }
            return
        }
        edit(id)
    }

    func commitEditor(_ profile: ConnectionProfile, password: PasswordChange, gatewayPassword: PasswordChange) {
        store.upsert(profile)
        apply(password, to: profile, kind: .desktop)
        apply(gatewayPassword, to: profile, kind: .gateway)
        editor = nil
        selection = [profile.id]
    }

    private func apply(_ change: PasswordChange, to profile: ConnectionProfile, kind: CredentialKind) {
        do {
            switch change {
            case .keep:
                break
            case .set(let secret):
                try credentials.setPassword(secret, for: profile.id, kind: kind,
                                            label: keychainLabel(for: profile, gateway: kind == .gateway))
            case .remove:
                try credentials.deletePassword(for: profile.id, kind: kind)
            }
        } catch {
            reportKeychain(error)
        }
    }

    private func reportKeychain(_ error: Error) {
        if let credentialError = error as? CredentialError, credentialError.isUserCancel { return }
        presentAlert(title: L10n.alertKeychainTitle, message: error.localizedDescription)
    }

    // MARK: - Profile actions

    func deleteSelection() {
        requestDelete(selection)
    }

    func requestDelete(_ ids: Set<UUID>) {
        let targets = store.profiles.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = targets.count == 1
            ? L10n.deleteOneTitle(targets[0].displayName)
            : L10n.deleteManyTitle(targets.count)
        alert.informativeText = L10n.deleteMessage
        let delete = alert.addButton(withTitle: L10n.actionDelete)
        delete.hasDestructiveAction = true
        alert.addButton(withTitle: L10n.actionCancel)
        let ids = Set(targets.map(\.id))
        run(alert) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.store.delete(ids)
        }
    }

    func duplicate(_ ids: Set<UUID>) {
        let created = store.duplicate(ids, nameSuffix: L10n.copySuffix)
        if !created.isEmpty { selection = Set(created) }
    }

    func toggleFavorite(_ ids: Set<UUID>) {
        store.setFavorite(ids, !allFavorites(ids))
    }

    func allFavorites(_ ids: Set<UUID>) -> Bool {
        let targets = store.profiles.filter { ids.contains($0.id) }
        return !targets.isEmpty && targets.allSatisfy(\.isFavorite)
    }

    func move(_ ids: Set<UUID>, toGroup group: String) {
        store.move(ids, toGroup: group)
    }

    /// Handles a drop on a sidebar row. Dragging one row of a multi-selection moves all of it.
    func handleDrop(_ payloads: [String], onto item: SidebarItem) -> Bool {
        var ids = ProfileDrag.ids(from: payloads)
        guard !ids.isEmpty else { return false }
        if !ids.isDisjoint(with: selection) { ids.formUnion(selection) }
        switch item {
        case .group(let name): store.move(ids, toGroup: name)
        case .ungrouped: store.move(ids, toGroup: "")
        case .favorites: store.setFavorite(ids, true)
        default: return false
        }
        return true
    }

    func moveToNewGroup(_ ids: Set<UUID>) {
        prompt = TextPrompt(title: L10n.newGroupTitle, message: L10n.newGroupMessage,
                            placeholder: L10n.groupNamePlaceholder, initialText: "",
                            actionTitle: L10n.actionCreate) { [weak self] name in
            guard let self, let group = self.store.addGroup(name) else { return }
            self.store.move(ids, toGroup: group)
        }
    }

    func copyAddress(_ ids: Set<UUID>) {
        let addresses = store.profiles.filter { ids.contains($0.id) }.map(\.address)
        guard !addresses.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(addresses.joined(separator: "\n"), forType: .string)
    }

    // MARK: - Groups

    func newGroup() {
        prompt = TextPrompt(title: L10n.newGroupTitle, message: L10n.newGroupMessage,
                            placeholder: L10n.groupNamePlaceholder, initialText: "",
                            actionTitle: L10n.actionCreate) { [weak self] name in
            guard let self, let group = self.store.addGroup(name) else { return }
            self.sidebar = .group(group)
        }
    }

    func renameGroup(_ name: String) {
        prompt = TextPrompt(title: L10n.renameGroupTitle, message: "",
                            placeholder: L10n.groupNamePlaceholder, initialText: name,
                            actionTitle: L10n.actionRename) { [weak self] newName in
            guard let self else { return }
            let clean = ConnectionStore.cleanGroup(newName)
            guard !clean.isEmpty, clean != name else { return }
            let wasSelected = self.sidebar == .group(name)
            self.store.renameGroup(name, to: clean)
            if wasSelected { self.sidebar = .group(clean) }
        }
    }

    func deleteGroup(_ name: String) {
        let count = store.count(inGroup: name)
        let remove = { [weak self] in
            guard let self else { return }
            if self.sidebar == .group(name) { self.sidebar = .all }
            self.store.deleteGroup(name)
        }
        guard count > 0 else {
            remove()
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.deleteGroupTitle(name)
        alert.informativeText = L10n.deleteGroupMessage(count)
        alert.addButton(withTitle: L10n.actionDeleteGroup)
        alert.addButton(withTitle: L10n.actionCancel)
        run(alert) { response in
            if response == .alertFirstButtonReturn { remove() }
        }
    }

    // MARK: - Import / export

    static var rdpContentTypes: [UTType] {
        [UTType(filenameExtension: "rdp") ?? .data]
    }

    func importWithPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.rdpContentTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = L10n.importPanelMessage
        panel.prompt = L10n.actionImport
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK else { return }
            self?.importFiles(panel.urls, connect: false)
        }
        if let window, window.isVisible {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(panel.runModal())
        }
    }

    /// Imports `.rdp` files. With `connect`, a profile that already exists for the same
    /// computer and account is reused instead of duplicated, and a session is opened.
    @discardableResult
    func importFiles(_ urls: [URL], connect: Bool) -> [UUID] {
        var imported: [UUID] = []
        var messages: [String] = []
        for url in urls {
            guard url.pathExtension.lowercased() == "rdp" else {
                messages.append(L10n.importNotRDP(url.lastPathComponent))
                continue
            }
            let result: RDPFile.ImportResult
            do {
                result = try RDPFile.importProfile(contentsOf: url, base: NaruPreferences.newProfile(in: defaults))
            } catch {
                messages.append(L10n.importFailed(url.lastPathComponent, error.localizedDescription))
                continue
            }
            guard result.hasAddress else {
                messages.append(L10n.importNoAddress(url.lastPathComponent))
                continue
            }
            var profile = result.profile
            if connect, let existing = store.existingProfile(host: profile.host, port: profile.port,
                                                             username: profile.username, domain: profile.domain) {
                profile = existing
                messages.append(L10n.importReused(existing.displayName))
            } else {
                // Opened from outside (Finder, browser download): nothing is saved or connected
                // until the user agrees. A saved connection above keeps its own settings.
                if connect, !confirmExternal(profile) { continue }
                store.add(profile)
                var summary = L10n.importSummary(profile.displayName, result.recognizedCount, result.unknownCount)
                if !result.remarks.isEmpty { summary += " " + result.remarks.joined(separator: " ") }
                messages.append(summary)
            }
            imported.append(profile.id)
            if connect { open(profile) }
        }
        if !imported.isEmpty {
            if isSearching { query = "" }
            if sidebar != .all { sidebar = .all }
            selection = Set(imported)
        }
        if !messages.isEmpty { showStatus(messages.joined(separator: "  ")) }
        return imported
    }

    func export(_ ids: Set<UUID>) {
        let targets = store.profiles.filter { ids.contains($0.id) }
        guard let first = targets.first else { return }

        if targets.count == 1 {
            let panel = NSSavePanel()
            panel.allowedContentTypes = Self.rdpContentTypes
            panel.nameFieldStringValue = Self.fileName(for: first)
            panel.canCreateDirectories = true
            let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                self?.write([first], to: { _ in url })
            }
            if let window, window.isVisible {
                panel.beginSheetModal(for: window, completionHandler: handle)
            } else {
                handle(panel.runModal())
            }
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.message = L10n.exportFolderMessage(targets.count)
        panel.prompt = L10n.actionExport
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let folder = panel.url else { return }
            var used = Set<String>()
            self?.write(targets) { profile in
                var name = Self.fileName(for: profile)
                var counter = 2
                while !used.insert(name.lowercased()).inserted {
                    name = Self.fileName(for: profile, suffix: " \(counter)")
                    counter += 1
                }
                return folder.appendingPathComponent(name)
            }
        }
        if let window, window.isVisible {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(panel.runModal())
        }
    }

    private func write(_ profiles: [ConnectionProfile], to destination: (ConnectionProfile) -> URL) {
        var written = 0
        for profile in profiles {
            do {
                try RDPFile.exportData(profile).write(to: destination(profile), options: .atomic)
                written += 1
            } catch {
                presentAlert(title: L10n.exportFailedTitle(profile.displayName), message: error.localizedDescription)
                return
            }
        }
        showStatus(L10n.exportDone(written))
    }

    static func fileName(for profile: ConnectionProfile, suffix: String = "") -> String {
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = String(String.UnicodeScalarView(profile.displayName.unicodeScalars.map { illegal.contains($0) ? "-" : $0 }))
            .trimmingCharacters(in: .whitespaces)
        return (cleaned.isEmpty ? "connection" : cleaned) + suffix + ".rdp"
    }

    // MARK: - Feedback

    /// A one-line message in the status bar that fades after a while.
    func showStatus(_ message: String, duration: TimeInterval = 12) {
        status = message
        statusToken += 1
        let token = statusToken
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.statusToken == token else { return }
                self.status = nil
            }
        }
    }

    func clearStatus() {
        status = nil
    }

    /// Opens the connection an `rdp://` link describes, after asking: any web page can offer one.
    func openExternal(_ profile: ConnectionProfile) {
        if confirmExternal(profile) { open(profile) }
    }

    /// What the user is agreeing to: account, gateway, shared devices, extra options.
    static func externalDetails(_ profile: ConnectionProfile) -> String {
        var lines = [L10n.externalMessage, ""]
        if !profile.accountLabel.isEmpty { lines.append(L10n.externalUser(profile.accountLabel)) }
        if profile.gateway.enabled { lines.append(L10n.externalGateway(profile.gateway.host)) }
        let r = profile.redirection
        let devices = [(r.clipboard, L10n.fieldClipboard), (r.microphone, L10n.fieldMicrophone),
                       (r.camera, L10n.fieldCamera), (r.printers, L10n.fieldPrinters),
                       (r.smartCards, L10n.fieldSmartCards)].filter(\.0).map(\.1)
        if !devices.isEmpty { lines.append(L10n.externalDevices(devices.joined(separator: ", "))) }
        let extra = profile.extraArguments.split(whereSeparator: \.isNewline).joined(separator: " ")
        if !extra.isEmpty { lines.append(L10n.externalOptions(extra.count > 300 ? extra.prefix(300) + "…" : extra)) }
        return lines.joined(separator: "\n")
    }

    private func askExternal(_ profile: ConnectionProfile) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.externalTitle(profile.address)
        alert.informativeText = Self.externalDetails(profile)
        // Return cancels: a stray key press must not accept a connection the user did not start.
        alert.addButton(withTitle: L10n.actionCancel)
        alert.addButton(withTitle: L10n.actionConnect)
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    func presentAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: L10n.actionOK)
        run(alert) { _ in }
    }

    private func run(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        // A sheet cannot be attached to a window that already shows one (the editor).
        if let window, window.isVisible, window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }
}
