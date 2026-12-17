import Combine
import Foundation
import NaruModel

/// The saved connections. One JSON file, written atomically a moment after each change.
@MainActor
final class ConnectionStore: ObservableObject {
    /// What went wrong the last time the library was loaded (shown once in the UI).
    enum LoadIssue: Equatable {
        /// The file could not be parsed at all; it was moved aside.
        case corrupt(backup: URL?)
        /// Some profiles could not be decoded; the original file was copied aside first.
        case skippedProfiles(count: Int, backup: URL?)
    }

    @Published private(set) var profiles: [ConnectionProfile] = []
    /// Groups the user created explicitly (they survive being empty).
    @Published private(set) var explicitGroups: [String] = []
    @Published private(set) var loadIssue: LoadIssue?
    @Published private(set) var lastSaveError: String?

    let directory: URL
    var fileURL: URL { directory.appendingPathComponent("connections.json") }

    private let credentials: CredentialStoring?
    private let saveDelay: TimeInterval
    private var pendingSave: DispatchWorkItem?

    nonisolated static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Naru", isDirectory: true)
    }

    /// - Parameters:
    ///   - directory: where `connections.json` lives (injectable for tests).
    ///   - credentials: passwords are removed from here when a profile is deleted.
    init(directory: URL = ConnectionStore.defaultDirectory,
         credentials: CredentialStoring? = nil,
         saveDelay: TimeInterval = 0.4) {
        self.directory = directory
        self.credentials = credentials
        self.saveDelay = saveDelay
    }

    // MARK: - Persistence

    private struct FileV1: Encodable {
        var version = 1
        var groups: [String]
        var profiles: [ConnectionProfile]
    }

    /// Decodes whatever it can; an element that fails becomes `nil` instead of failing
    /// the whole array.
    private struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws {
            value = try? T(from: decoder)
        }
    }

    private struct LossyFile: Decodable {
        var groups: [String]?
        var profiles: [Lossy<ConnectionProfile>]
    }

    struct Decoded {
        var profiles: [ConnectionProfile]
        var groups: [String]
        var skipped: Int
    }

    nonisolated static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    nonisolated static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// Throws only when the top level is unusable. Accepts `{ "profiles": [...] }` and,
    /// for hand-written files, a bare array of profiles.
    nonisolated static func decode(_ data: Data) throws -> Decoded {
        let data = fillingNestedDefaults(data)
        let decoder = makeDecoder()
        let lossy: [Lossy<ConnectionProfile>]
        var groups: [String] = []
        do {
            let file = try decoder.decode(LossyFile.self, from: data)
            lossy = file.profiles
            groups = file.groups ?? []
        } catch {
            lossy = try decoder.decode([Lossy<ConnectionProfile>].self, from: data)
        }
        var seen = Set<UUID>()
        var profiles: [ConnectionProfile] = []
        for element in lossy {
            guard var profile = element.value else { continue }
            if !seen.insert(profile.id).inserted {
                profile.id = UUID()
                seen.insert(profile.id)
            }
            profiles.append(profile)
        }
        return Decoded(profiles: profiles, groups: groups, skipped: lossy.count - profiles.count)
    }

    /// The nested settings structs (`DisplaySettings`, …) use synthesized `Codable`, which
    /// fails on any missing key — so a field added in a later version would make every
    /// older saved profile unreadable. Before decoding, each nested object is laid over the
    /// encoded defaults, so missing keys get their default value. Values of the wrong type
    /// still fail (and the profile is skipped, as before). Returns the input unchanged when
    /// it is not JSON of the expected shape.
    nonisolated static func fillingNestedDefaults(_ data: Data) -> Data {
        guard let root = try? JSONSerialization.jsonObject(with: data),
              let defaultsData = try? makeEncoder().encode(ConnectionProfile()),
              let defaults = (try? JSONSerialization.jsonObject(with: defaultsData)) as? [String: Any]
        else { return data }

        let nestedKeys = ["display", "gateway", "redirection", "keyboard", "performance", "security"]
        func repair(_ element: Any) -> Any {
            guard var profile = element as? [String: Any] else { return element }
            for key in nestedKeys {
                guard let stored = profile[key] as? [String: Any],
                      var merged = defaults[key] as? [String: Any] else { continue }
                merged.merge(stored) { _, new in new }
                if key == "redirection", let folders = merged["folders"] as? [Any] {
                    merged["folders"] = folders.map { folder -> Any in
                        guard var folder = folder as? [String: Any] else { return folder }
                        if folder["id"] == nil { folder["id"] = UUID().uuidString }
                        return folder
                    }
                }
                profile[key] = merged
            }
            return profile
        }

        let repaired: Any
        if var file = root as? [String: Any], let profiles = file["profiles"] as? [Any] {
            file["profiles"] = profiles.map(repair)
            repaired = file
        } else if let profiles = root as? [Any] {
            repaired = profiles.map(repair)
        } else {
            return data
        }
        return (try? JSONSerialization.data(withJSONObject: repaired)) ?? data
    }

    func load() {
        pendingSave?.cancel()
        pendingSave = nil
        loadIssue = nil
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            profiles = []
            explicitGroups = []
            return
        }
        do {
            let data = try Data(contentsOf: url)
            let decoded = try Self.decode(data)
            profiles = decoded.profiles
            explicitGroups = Self.normalizedGroups(decoded.groups)
            if decoded.skipped > 0 {
                // Keep the untouched original: the next save drops what we could not read.
                let backup = setAside(url, label: "partial", move: false)
                loadIssue = .skippedProfiles(count: decoded.skipped, backup: backup)
                Log.library.error("Skipped \(decoded.skipped, privacy: .public) unreadable profile(s)")
            }
        } catch {
            let backup = setAside(url, label: "corrupt", move: true)
            profiles = []
            explicitGroups = []
            loadIssue = .corrupt(backup: backup)
            Log.library.error("Library file unreadable, starting empty: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func setAside(_ url: URL, label: String, move: Bool) -> URL? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        var target = directory.appendingPathComponent("connections.\(label)-\(stamp).json")
        var counter = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = directory.appendingPathComponent("connections.\(label)-\(stamp)-\(counter).json")
            counter += 1
        }
        do {
            if move {
                try FileManager.default.moveItem(at: url, to: target)
            } else {
                try FileManager.default.copyItem(at: url, to: target)
            }
            return target
        } catch {
            Log.library.error("Could not set aside library file: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func scheduleSave() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.saveNow()
            }
        }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + saveDelay, execute: work)
    }

    /// Writes immediately if a save is pending (call before the app quits).
    func flush() {
        guard pendingSave != nil else { return }
        saveNow()
    }

    func saveNow() {
        pendingSave?.cancel()
        pendingSave = nil
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = FileV1(groups: explicitGroups, profiles: profiles)
            let data = try Self.makeEncoder().encode(file)
            try data.write(to: fileURL, options: .atomic)
            if lastSaveError != nil { lastSaveError = nil }
        } catch {
            lastSaveError = error.localizedDescription
            Log.library.error("Saving the library failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func dismissLoadIssue() {
        loadIssue = nil
    }

    // MARK: - Profiles

    func profile(id: UUID) -> ConnectionProfile? {
        profiles.first { $0.id == id }
    }

    func contains(_ id: UUID) -> Bool {
        profiles.contains { $0.id == id }
    }

    func add(_ profile: ConnectionProfile) {
        var profile = profile
        if contains(profile.id) { profile.id = UUID() }
        profile.group = Self.cleanGroup(profile.group)
        profiles.append(profile)
        scheduleSave()
    }

    /// Replaces the profile with the same id; adds it when it is new.
    func upsert(_ profile: ConnectionProfile) {
        var profile = profile
        profile.group = Self.cleanGroup(profile.group)
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            guard profiles[index] != profile else { return }
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        scheduleSave()
    }

    /// Mutates one profile in place. Returns false when the id is unknown.
    @discardableResult
    func modify(_ id: UUID, _ change: (inout ConnectionProfile) -> Void) -> Bool {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return false }
        var copy = profiles[index]
        change(&copy)
        copy.id = id
        guard copy != profiles[index] else { return true }
        profiles[index] = copy
        scheduleSave()
        return true
    }

    func delete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let before = profiles.count
        profiles.removeAll { ids.contains($0.id) }
        guard profiles.count != before else { return }
        for id in ids { credentials?.deleteAll(for: id) }
        scheduleSave()
    }

    /// Copies the profiles (and their saved passwords). Returns the new ids.
    @discardableResult
    func duplicate(_ ids: Set<UUID>, nameSuffix: String = " copy") -> [UUID] {
        var created: [UUID] = []
        for original in profiles where ids.contains(original.id) {
            var copy = original
            copy.id = UUID()
            copy.name = original.displayName + nameSuffix
            copy.lastConnected = nil
            created.append(copy.id)
            if let credentials {
                for kind in [CredentialKind.desktop, .gateway] where credentials.hasPassword(for: original.id, kind: kind) {
                    if let secret = credentials.password(for: original.id, kind: kind) {
                        try? credentials.setPassword(secret, for: copy.id, kind: kind, label: nil)
                    }
                }
            }
            if let index = profiles.firstIndex(where: { $0.id == original.id }) {
                profiles.insert(copy, at: index + 1)
            } else {
                profiles.append(copy)
            }
        }
        if !created.isEmpty { scheduleSave() }
        return created
    }

    func move(_ ids: Set<UUID>, toGroup group: String) {
        let group = Self.cleanGroup(group)
        var changed = false
        for index in profiles.indices where ids.contains(profiles[index].id) && profiles[index].group != group {
            profiles[index].group = group
            changed = true
        }
        if changed { scheduleSave() }
    }

    func setFavorite(_ ids: Set<UUID>, _ favorite: Bool) {
        var changed = false
        for index in profiles.indices where ids.contains(profiles[index].id) && profiles[index].isFavorite != favorite {
            profiles[index].isFavorite = favorite
            changed = true
        }
        if changed { scheduleSave() }
    }

    func markConnected(_ id: UUID, at date: Date = Date()) {
        modify(id) { $0.lastConnected = date }
    }

    /// A saved profile for the same machine and account, if there is one.
    func existingProfile(host: String, port: Int, username: String, domain: String) -> ConnectionProfile? {
        func same(_ a: String, _ b: String) -> Bool {
            a.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(b.trimmingCharacters(in: .whitespaces)) == .orderedSame
        }
        return profiles.first {
            same($0.host, host) && $0.port == port && same($0.username, username) && same($0.domain, domain)
        }
    }

    // MARK: - Groups and tags

    static func cleanGroup(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizedGroups(_ groups: [String]) -> [String] {
        var seen = Set<String>()
        return groups.map(cleanGroup).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Every group: explicit ones plus those used by a profile, in Finder-like order.
    var groups: [String] {
        var set = Set(explicitGroups)
        for profile in profiles where !profile.group.isEmpty { set.insert(profile.group) }
        return set.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func count(inGroup group: String) -> Int {
        profiles.reduce(0) { $0 + ($1.group == group ? 1 : 0) }
    }

    /// Returns the cleaned name, or nil when it is empty.
    @discardableResult
    func addGroup(_ name: String) -> String? {
        let name = Self.cleanGroup(name)
        guard !name.isEmpty else { return nil }
        if !explicitGroups.contains(name) {
            explicitGroups.append(name)
            scheduleSave()
        }
        return name
    }

    func renameGroup(_ old: String, to new: String) {
        let new = Self.cleanGroup(new)
        guard !new.isEmpty, new != old else { return }
        for index in profiles.indices where profiles[index].group == old {
            profiles[index].group = new
        }
        explicitGroups.removeAll { $0 == old }
        if !explicitGroups.contains(new) { explicitGroups.append(new) }
        scheduleSave()
    }

    /// Removes the folder; its connections stay, ungrouped.
    func deleteGroup(_ name: String) {
        for index in profiles.indices where profiles[index].group == name {
            profiles[index].group = ""
        }
        explicitGroups.removeAll { $0 == name }
        scheduleSave()
    }

    /// Tags with usage counts, alphabetical.
    var tags: [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for profile in profiles {
            for tag in Set(profile.tags) where !tag.isEmpty { counts[tag, default: 0] += 1 }
        }
        return counts
            .map { (name: $0.key, count: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: - Queries

    var favorites: [ConnectionProfile] {
        profiles.filter(\.isFavorite)
    }

    /// Most recently connected first.
    func recents(limit: Int = 25) -> [ConnectionProfile] {
        let connected = profiles
            .filter { $0.lastConnected != nil }
            .sorted { ($0.lastConnected ?? .distantPast) > ($1.lastConnected ?? .distantPast) }
        return Array(connected.prefix(limit))
    }

    func search(_ query: String) -> [ConnectionProfile] {
        Self.filter(profiles, query: query)
    }

    // MARK: - Search (pure)

    nonisolated static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    nonisolated static func tokens(_ query: String) -> [String] {
        fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Everything a profile can be found by, folded.
    nonisolated static func haystack(_ profile: ConnectionProfile) -> String {
        var parts = [profile.name, profile.host, profile.address, profile.username, profile.domain, profile.group, profile.notes]
        parts.append(contentsOf: profile.tags)
        if !profile.domain.isEmpty, !profile.username.isEmpty {
            parts.append(profile.domain + "\\" + profile.username)
        }
        if !profile.username.isEmpty {
            parts.append(profile.username + "@" + profile.address)
        }
        return fold(parts.joined(separator: "\n"))
    }

    /// Every whitespace-separated word of the query must occur somewhere in the profile.
    nonisolated static func filter(_ profiles: [ConnectionProfile], query: String) -> [ConnectionProfile] {
        let words = tokens(query)
        guard !words.isEmpty else { return profiles }
        return profiles.filter { profile in
            let hay = haystack(profile)
            return words.allSatisfy { hay.contains($0) }
        }
    }
}
