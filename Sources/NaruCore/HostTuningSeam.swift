import Foundation

/// Which optimizer flow to open (`HostTuning.FlowKind` is a typealias of this).
public enum HostTuningFlowKind: String, Codable, CaseIterable, Sendable {
    /// Read and show (the user may go on to apply).
    case check
    /// Read, preselect the recommended items.
    case applyRecommended
    /// The "H.265 (HEVC) setup…" entry: only the `hevc` item.
    case hevc
    /// Undo Naru's latest changes on this host.
    case undo
}

/// The session layer's side of the optimizer, reached through `SessionHub.shared.hostTuning` so the
/// library UI does not import NaruSession.
@MainActor
public protocol HostTuningRunner: AnyObject {
    /// A session to this profile is connected (the optimizer needs one: everything runs inside it).
    func isConnected(profileID: UUID) -> Bool
    /// Opens the optimizer flow in that profile's session window.
    func start(kind: HostTuningFlowKind, profileID: UUID)
}
