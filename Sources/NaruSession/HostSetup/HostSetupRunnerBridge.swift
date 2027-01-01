import AppKit
import NaruCore
import NaruHostTuning

/// `SessionHub.shared.hostTuning`: lets the settings UI (NaruLibraryUI) start the optimizer in a
/// connected session of a profile without importing the session layer.
@MainActor
final class HostSetupRunnerBridge: HostTuningRunner {
    static let shared = HostSetupRunnerBridge()

    /// Installed when the first session window is created (no session → nothing to run in).
    static func install() {
        if SessionHub.shared.hostTuning !== shared { SessionHub.shared.hostTuning = shared }
    }

    private func controller(for profileID: UUID) -> SessionWindowController? {
        let all = SessionManager.shared.controllers.filter { $0.profile.id == profileID }
        return all.first { $0.inputSession != nil } ?? all.first
    }

    func isConnected(profileID: UUID) -> Bool {
        controller(for: profileID)?.inputSession != nil
    }

    func start(kind: HostTuning.FlowKind, profileID: UUID) {
        guard let c = controller(for: profileID) else { return }
        if c.window?.isMiniaturized == true { c.window?.deminiaturize(nil) }
        c.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        c.hostSetup.start(kind: kind)
    }
}
