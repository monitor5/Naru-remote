import Combine
import Foundation

/// What the library UI hands to the session layer to open a desktop.
public struct SessionRequest: Sendable {
    public var profile: ConnectionProfile
    /// Password from the Keychain, if one is saved. `nil` → the session prompts.
    public var password: String?
    public var gatewayPassword: String?
    /// Open another window even if this profile already has a session
    /// (default: focus the existing one).
    public var newWindow: Bool

    public init(
        profile: ConnectionProfile, password: String? = nil, gatewayPassword: String? = nil,
        newWindow: Bool = false
    ) {
        self.profile = profile
        self.password = password
        self.gatewayPassword = gatewayPassword
        self.newWindow = newWindow
    }
}

public enum SessionPhase: String, Sendable {
    case connecting, connected, reconnecting, disconnected
}

/// One open session window, as the library UI sees it.
public struct ActiveSession: Identifiable, Hashable, Sendable {
    public var id: UUID
    public var profileID: UUID
    public var title: String
    public var phase: SessionPhase

    public init(id: UUID, profileID: UUID, title: String, phase: SessionPhase) {
        self.id = id
        self.profileID = profileID
        self.title = title
        self.phase = phase
    }
}

/// Credentials the user typed into a session prompt and asked to remember.
public struct CredentialsToSave: Sendable {
    public var profileID: UUID
    public var username: String
    public var domain: String
    public var password: String
    public var isGateway: Bool

    public init(profileID: UUID, username: String, domain: String, password: String, isGateway: Bool) {
        self.profileID = profileID
        self.username = username
        self.domain = domain
        self.password = password
        self.isGateway = isGateway
    }
}

/// The seam between the library UI and the session layer. Neither side imports the
/// other; the app target wires the closures at launch.
@MainActor
public final class SessionHub: ObservableObject {
    public static let shared = SessionHub()

    /// Sessions that currently have a window. Maintained by the session layer.
    @Published public var activeSessions: [ActiveSession] = []

    // --- implemented by the session layer ---------------------------------------------
    /// Opens a new session window (or focuses the existing one for that profile).
    public var openSession: ((SessionRequest) -> Void)?
    public var focusSession: ((UUID) -> Void)?
    public var closeSession: ((UUID) -> Void)?
    /// Remote PC optimizer (HostTuning): check / apply / undo inside a connected session.
    public var hostTuning: HostTuningRunner?

    // --- implemented by the library layer ---------------------------------------------
    /// Persist credentials entered in a session prompt (Keychain + profile username).
    public var saveCredentials: ((CredentialsToSave) -> Void)?
    /// A session reached the connected state (update "last connected").
    public var sessionDidConnect: ((UUID) -> Void)?
    /// Bring the connection library window to the front.
    public var showLibrary: (() -> Void)?

    private init() {}

    public func sessions(for profileID: UUID) -> [ActiveSession] {
        activeSessions.filter { $0.profileID == profileID }
    }
}
