// Host setup runtime, pure part: the exchange folder (H3). One folder per session under the
// app-support folder, private to the user (0700), emptied when a flow starts, deleted when the
// session ends. It is announced to Windows as a drive (\\tsclient\NaruSetup) only while a flow
// runs (HostSetupController shares / unshares it through the engine).

import Foundation

final class HostSetupShare {
    /// Drive name Windows sees (\\tsclient\NaruSetup). ASCII letters only (redirection.md
    /// "Drive names"); the scripts and command lines use the same constant.
    static let driveName = "NaruSetup"

    /// ~/Library/Application Support/Naru/HostSetup
    static var defaultBaseDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("Naru", isDirectory: true).appendingPathComponent("HostSetup", isDirectory: true)
    }

    let baseDirectory: URL
    let directory: URL

    init(sessionID: UUID, baseDirectory: URL = HostSetupShare.defaultBaseDirectory) {
        self.baseDirectory = baseDirectory
        self.directory = baseDirectory.appendingPathComponent(sessionID.uuidString, isDirectory: true)
    }

    enum ShareError: Error, Equatable {
        case cannotCreate(String)
        case badFileName(String)
        case cannotWrite(String)
    }

    /// Creates the folder (if needed) and removes everything in it.
    func prepare() throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            if fm.fileExists(atPath: directory.path) {
                for name in try fm.contentsOfDirectory(atPath: directory.path) {
                    try fm.removeItem(at: directory.appendingPathComponent(name))
                }
            } else {
                try fm.createDirectory(at: directory, withIntermediateDirectories: false,
                                       attributes: [.posixPermissions: 0o700])
            }
        } catch {
            throw ShareError.cannotCreate(error.localizedDescription)
        }
    }

    /// Writes files the remote side reads (scripts). Names must be plain file names.
    func place(_ files: [String: Data]) throws {
        for (name, data) in files {
            guard Self.isPlainFileName(name) else { throw ShareError.badFileName(name) }
            do {
                try data.write(to: directory.appendingPathComponent(name), options: .atomic)
            } catch {
                throw ShareError.cannotWrite(name)
            }
        }
    }

    /// Removes one file (e.g. a marker before the step that writes it again).
    func remove(_ name: String) {
        guard Self.isPlainFileName(name) else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
    }

    func url(_ name: String) -> URL? {
        Self.isPlainFileName(name) ? directory.appendingPathComponent(name) : nil
    }

    func read(_ name: String, limit: Int = 4 << 20) -> Data? {
        guard let url = url(name),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              ((attrs[.size] as? NSNumber)?.intValue ?? .max) <= limit
        else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Deletes the folder (session end).
    func destroy() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Removes folders of sessions that are gone (app crashed / quit while a flow ran).
    static func removeStale(baseDirectory: URL = defaultBaseDirectory, keeping live: Set<UUID>) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: baseDirectory.path) else { return }
        for name in names {
            guard let id = UUID(uuidString: name), !live.contains(id) else { continue }
            try? fm.removeItem(at: baseDirectory.appendingPathComponent(name))
        }
    }

    static func isPlainFileName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64 && name != "." && name != ".."
            && name.unicodeScalars.allSatisfy { s in
                (s.value >= 0x30 && s.value <= 0x39) || (s.value >= 0x41 && s.value <= 0x5A)
                    || (s.value >= 0x61 && s.value <= 0x7A) || s == "." || s == "-" || s == "_"
            }
    }
}
