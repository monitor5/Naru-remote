// Host setup runtime, pure part: the closed loop. The app never reads the remote screen; it
// knows a command ran only when the command's marker file appears in the setup share (written by
// Windows through \\tsclient\<share>\…). Watched with a kqueue vnode source on the folder plus
// polling (the drive channel writes through ordinary file calls, but a missed event must not
// hang a flow), with a deadline.

import Foundation

@MainActor
final class MarkerWatcher {
    enum Result: Equatable, Sendable {
        /// The marker exists; `elapsed` seconds after the watch started.
        case arrived(URL, elapsed: TimeInterval)
        case timedOut
        case cancelled
    }

    let directory: URL
    let clock: HostSetupClock
    /// Fallback poll interval (the vnode source usually reports first).
    var pollInterval: TimeInterval = 0.25
    /// A marker counts once its size has not changed for this long (Windows creates the file,
    /// then writes it; a marker may carry content, e.g. an exit code).
    var settleTime: TimeInterval = 0.2

    private var watches: [UUID: Watch] = [:]
    private var source: DispatchSourceFileSystemObject?
    private var pollTimer: HostSetupTimer?

    private struct Watch {
        var name: String
        var startedAt: TimeInterval
        var deadline: TimeInterval
        var minimumSize: Int
        var completion: (Result) -> Void
        var timer: HostSetupTimer?
        var seen: (size: Int, at: TimeInterval)?
        var settleTimer: HostSetupTimer?
    }

    init(directory: URL, clock: HostSetupClock) {
        self.directory = directory
        self.clock = clock
    }

    var activeCount: Int { watches.count }

    /// Calls `completion` once: when `<directory>/<name>` exists (with at least `minimumSize`
    /// bytes) and stayed the same size for `settleTime`, after `timeout` seconds, or on cancel.
    /// A marker that is already there counts after `settleTime`.
    @discardableResult
    func watch(_ name: String, timeout: TimeInterval, minimumSize: Int = 0,
               completion: @escaping (Result) -> Void) -> UUID {
        let id = UUID()
        let start = clock.now
        var w = Watch(name: name, startedAt: start, deadline: start + timeout, minimumSize: minimumSize,
                      completion: completion)
        w.timer = clock.after(timeout) { [weak self] in self?.expire(id) }
        watches[id] = w
        startObserving()
        check()
        return id
    }

    func cancel(_ id: UUID) {
        guard let w = watches.removeValue(forKey: id) else { return }
        w.timer?.cancel()
        w.settleTimer?.cancel()
        stopObservingIfIdle()
        w.completion(.cancelled)
    }

    func cancelAll() {
        for id in Array(watches.keys) { cancel(id) }
    }

    /// Looks for every watched marker now (also called by the source and the poll).
    func check() {
        for (id, w) in watches {
            let url = directory.appendingPathComponent(w.name)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  (attrs[.type] as? FileAttributeType) == .typeRegular
            else { continue }
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            guard size >= w.minimumSize else { continue }
            if let seen = w.seen, seen.size == size {
                guard clock.now - seen.at >= settleTime else { continue }
            } else {
                // first sight (or it grew): look again once it had time to settle
                var updated = w
                updated.seen = (size, clock.now)
                updated.settleTimer?.cancel()
                updated.settleTimer = clock.after(settleTime) { [weak self] in self?.check() }
                watches[id] = updated
                continue
            }
            watches[id] = nil
            w.timer?.cancel()
            w.settleTimer?.cancel()
            w.completion(.arrived(url, elapsed: clock.now - w.startedAt))
        }
        stopObservingIfIdle()
    }

    private func expire(_ id: UUID) {
        guard watches[id] != nil else { return }
        check() // a marker that arrived right at the deadline still counts
        guard let w = watches.removeValue(forKey: id) else { return }
        w.settleTimer?.cancel()
        stopObservingIfIdle()
        w.completion(.timedOut)
    }

    private func startObserving() {
        if source == nil {
            let fd = open(directory.path, O_EVTONLY)
            if fd >= 0 {
                let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .attrib, .link],
                                                                  queue: .main)
                s.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.check() } }
                s.setCancelHandler { close(fd) }
                s.resume()
                source = s
            }
        }
        schedulePoll()
    }

    private func schedulePoll() {
        guard pollTimer == nil, !watches.isEmpty else { return }
        pollTimer = clock.after(pollInterval) { [weak self] in
            guard let self else { return }
            self.pollTimer = nil
            self.check()
            self.schedulePoll()
        }
    }

    private func stopObservingIfIdle() {
        guard watches.isEmpty else { return }
        source?.cancel()
        source = nil
        pollTimer?.cancel()
        pollTimer = nil
    }
}
