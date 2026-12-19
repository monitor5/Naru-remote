import Foundation
import NaruCore

extension HostTuning {
    /// What Naru changed on one host, saved BEFORE the write runs (so undo works even if the app
    /// stops half way), then updated with the verification.
    public struct Record: Codable, Hashable, Sendable, Identifiable {
        public enum Verification: String, Codable, Sendable {
            /// Not checked yet (write started, no read back).
            case pending
            /// Read back: the value is what was written.
            case matched
            /// Read back: the value is not what was written (UAC declined, write failed, policy refresh).
            case mismatch
        }

        public struct Entry: Codable, Hashable, Sendable {
            public var item: ItemID?
            public var ref: ValueRef
            /// State before the write ("absent" if the value did not exist).
            public var before: ValueState
            public var after: ValueState
            public var verification: Verification
            /// What the read-back found (when mismatched).
            public var observed: ValueState?
            /// reg.exe exit code from apply.log, if it arrived.
            public var exitCode: Int?

            public init(item: ItemID?, ref: ValueRef, before: ValueState, after: ValueState,
                        verification: Verification = .pending, observed: ValueState? = nil, exitCode: Int? = nil) {
                self.item = item
                self.ref = ref
                self.before = before
                self.after = after
                self.verification = verification
                self.observed = observed
                self.exitCode = exitCode
            }
        }

        public var id: UUID
        public var hostKey: String
        public var computerName: String?
        public var date: Date
        public var practice: Bool
        /// The practice root key did not exist before (undo deletes it).
        public var createdPracticeRoot: Bool
        public var entries: [Entry]
        /// Set when the record was undone.
        public var undone: Date?
        /// "This record is an undo of record X" (undo runs are recorded too).
        public var undoOf: UUID?

        public init(id: UUID = UUID(), hostKey: String, computerName: String?, date: Date, practice: Bool,
                    createdPracticeRoot: Bool = false, entries: [Entry], undone: Date? = nil, undoOf: UUID? = nil) {
            self.id = id
            self.hostKey = hostKey
            self.computerName = computerName
            self.date = date
            self.practice = practice
            self.createdPracticeRoot = createdPracticeRoot
            self.entries = entries
            self.undone = undone
            self.undoOf = undoOf
        }

        public var items: [ItemID] {
            var seen = Set<ItemID>()
            return entries.compactMap(\.item).filter { seen.insert($0).inserted }
        }

        public var fullyVerified: Bool { entries.allSatisfy { $0.verification == .matched } }
    }

    /// Builds the record for a set of changes (before running them).
    public static func makeRecord(changes: [Change], hostKey: String, facts: Facts, date: Date, practice: Bool) -> Record {
        let entries = changes.filter { !$0.ref.name.isEmpty }.map {
            Record.Entry(item: $0.item, ref: $0.ref, before: $0.from, after: $0.to, verification: .pending)
        }
        return Record(hostKey: hostKey, computerName: facts.computerName, date: date, practice: practice,
                      createdPracticeRoot: practice && facts.practiceRootExists == false, entries: entries)
    }

    /// Fills in the verification of `record` from a fresh read and the apply log.
    public static func verify(_ record: Record, facts: Facts, log: [String: Int]?) -> Record {
        var r = record
        for i in r.entries.indices {
            let e = r.entries[i]
            let now = facts.value(e.ref) ?? .absent
            r.entries[i].exitCode = log?[e.ref.id]
            if now == e.after {
                r.entries[i].verification = .matched
                r.entries[i].observed = nil
            } else {
                r.entries[i].verification = .mismatch
                r.entries[i].observed = now
            }
        }
        return r
    }

    /// The changes that restore exactly the state before `record` (absent → delete), newest first.
    /// Entries whose write never took effect (mismatch, value still the old one) are skipped.
    public static func undoChanges(for record: Record) -> [Change] {
        var out: [Change] = record.entries.reversed().compactMap { e in
            if e.verification == .mismatch, e.observed == e.before { return nil }
            return Change(item: e.item, ref: e.ref, from: e.after, to: e.before)
        }
        if record.practice, record.createdPracticeRoot {
            // the whole test key (empty value name = `reg delete <key> /f`)
            out.append(Change(item: nil, ref: ValueRef(.hkcu, practiceRoot, ""), from: .other(type: "key", text: "exists"), to: .absent))
        }
        return out
    }

    /// A value that someone else changed since Naru wrote it.
    public struct UndoConflict: Hashable, Sendable {
        public var ref: ValueRef
        /// What Naru wrote.
        public var expected: ValueState
        /// What is there now.
        public var found: ValueState
        /// What undo would set.
        public var restore: ValueState
    }

    /// Undo checked against a fresh read: values changed by someone else since Naru wrote them are
    /// left alone unless `force`, and reported as conflicts. Values already in the old state are skipped.
    public static func undoPlan(for record: Record, current: Facts, force: Bool = false) -> (changes: [Change], conflicts: [UndoConflict]) {
        var changes: [Change] = []
        var conflicts: [UndoConflict] = []
        for c in undoChanges(for: record) {
            if c.ref.name.isEmpty {
                // the practice root: delete only if every value goes back to absent
                changes.append(c)
                continue
            }
            let now = current.value(c.ref) ?? .absent
            if now == c.to { continue }               // already restored
            if now != c.from && !force {
                conflicts.append(UndoConflict(ref: c.ref, expected: c.from, found: now, restore: c.to))
                continue
            }
            changes.append(Change(item: c.item, ref: c.ref, from: now, to: c.to))
        }
        // Keep the practice-root delete only if all its values are being restored and none conflict.
        if !conflicts.isEmpty { changes.removeAll { $0.ref.name.isEmpty } }
        return (changes, conflicts)
    }

    /// A stable key for a host: "host:port" (same as HostCodecMemory).
    public static func hostKey(host: String, port: Int) -> String {
        HostCodecMemory.hostKey(host: host, port: port)
    }
}

/// Per-host optimizer memory: last facts, observation and every change record, one JSON file per host
/// in `~/Library/Application Support/Naru/HostTuning/` (tests pass another directory).
public final class HostTuningStore: @unchecked Sendable {
    public struct HostFile: Codable, Hashable, Sendable {
        public var hostKey: String
        public var facts: HostTuning.Facts?
        public var factsDate: Date?
        public var observation: HostTuning.SessionObservation?
        public var records: [HostTuning.Record] = []

        public init(hostKey: String) { self.hostKey = hostKey }

        /// Records that are in effect (not undone, not undo runs), newest first.
        public var activeRecords: [HostTuning.Record] {
            records.filter { $0.undone == nil && $0.undoOf == nil }.sorted { $0.date > $1.date }
        }
    }

    public static let shared = HostTuningStore()

    public let directory: URL
    private let lock = NSLock()

    public init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.directory = base.appendingPathComponent("Naru/HostTuning", isDirectory: true)
        }
    }

    func url(for hostKey: String) -> URL {
        let safe = hostKey.unicodeScalars.map { c -> String in
            CharacterSet.alphanumerics.contains(c) || c == "." || c == "-" ? String(c) : "_"
        }.joined()
        return directory.appendingPathComponent(safe + ".json")
    }

    public func load(hostKey: String) -> HostFile {
        lock.lock(); defer { lock.unlock() }
        return loadUnlocked(hostKey)
    }

    private func loadUnlocked(_ hostKey: String) -> HostFile {
        guard let data = try? Data(contentsOf: url(for: hostKey)) else { return HostFile(hostKey: hostKey) }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode(HostFile.self, from: data)) ?? HostFile(hostKey: hostKey)
    }

    @discardableResult
    public func update(hostKey: String, _ change: (inout HostFile) -> Void) -> HostFile {
        lock.lock(); defer { lock.unlock() }
        var file = loadUnlocked(hostKey)
        change(&file)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(file) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: url(for: hostKey), options: .atomic)
        }
        return file
    }

    public func saveFacts(_ facts: HostTuning.Facts, hostKey: String, date: Date = Date()) {
        update(hostKey: hostKey) {
            $0.facts = facts
            $0.factsDate = date
        }
    }

    public func saveObservation(_ o: HostTuning.SessionObservation, hostKey: String) {
        update(hostKey: hostKey) { $0.observation = o }
    }

    /// Inserts or replaces (by id).
    public func save(record: HostTuning.Record) {
        update(hostKey: record.hostKey) { file in
            if let i = file.records.firstIndex(where: { $0.id == record.id }) {
                file.records[i] = record
            } else {
                file.records.append(record)
            }
        }
    }
}
