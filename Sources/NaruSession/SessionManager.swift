import AppKit
import NaruModel

/// Public entry point of the session layer: owns every session window and keeps
/// `SessionHub.activeSessions` in sync.
@MainActor
public final class SessionManager {
    public static let shared = SessionManager()

    private(set) var controllers: [SessionWindowController] = []

    private init() {}

    /// Installs the SessionHub closures. Called once at app launch.
    public func install() {
        let hub = SessionHub.shared
        hub.openSession = { [weak self] request in self?.open(request) }
        hub.focusSession = { [weak self] id in self?.focus(id) }
        hub.closeSession = { [weak self] id in self?.close(id) }
    }

    public var hasOpenSessions: Bool { !controllers.isEmpty }

    /// Disconnects and tears down every session (app termination). Blocks briefly at most.
    public func shutdown() {
        let all = controllers
        all.forEach { $0.shutdown() }
        controllers.removeAll()
        publish()
        RDPSession.waitForTeardown(timeout: 2.0)
    }

    // MARK: - hub actions

    func open(_ request: SessionRequest) {
        if !request.newWindow,
           let existing = controllers.first(where: { $0.profile.id == request.profile.id }) {
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard let controller = SessionWindowController(request: request) else {
            let alert = NSAlert()
            alert.messageText = L10n.startFailed
            alert.informativeText = "Metal is not available on this Mac."
            alert.runModal()
            return
        }
        controller.onPhaseChange = { [weak self] _ in self?.publish() }
        controller.onClose = { [weak self] c in
            guard let self else { return }
            self.controllers.removeAll { $0 === c }
            self.publish()
        }
        controllers.append(controller)
        publish()
        controller.start()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Accepts a session id, or a profile id as a fallback.
    private func controller(for id: UUID) -> SessionWindowController? {
        controllers.first { $0.id == id } ?? controllers.first { $0.profile.id == id }
    }

    func focus(_ id: UUID) {
        guard let c = controller(for: id) else { return }
        if c.window?.isMiniaturized == true { c.window?.deminiaturize(nil) }
        c.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close(_ id: UUID) {
        controller(for: id)?.closeSession()
    }

    private func publish() {
        let sessions = controllers.map {
            ActiveSession(id: $0.id, profileID: $0.profile.id, title: $0.profile.displayName, phase: $0.phase)
        }
        if SessionHub.shared.activeSessions != sessions {
            SessionHub.shared.activeSessions = sessions
        }
    }

    // MARK: - diagnostics (tests)

    /// Engine sessions not yet freed (protocol threads that may still be running).
    public static var liveEngineSessions: Int { RDPSession.liveEngineSessions }

    /// Waits (main thread, at most `timeout`) until closed sessions are freed.
    @discardableResult
    public static func waitForTeardown(timeout: TimeInterval) -> Bool {
        RDPSession.waitForTeardown(timeout: timeout)
    }
}
