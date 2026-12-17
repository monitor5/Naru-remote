import Foundation

/// The session layer's side of the optimizer, reached through `SessionHub.shared.hostTuning` so the
/// library UI does not import NaruSession.
@MainActor
public protocol HostTuningRunner: AnyObject {
    /// A session to this profile is connected (the optimizer needs one: everything runs inside it).
    func isConnected(profileID: UUID) -> Bool
    /// Opens the optimizer flow in that profile's session window.
    func start(kind: HostTuning.FlowKind, profileID: UUID)
}
