import Foundation

/// Why a session ended, as the window shows it (moved from `SessionWindowController.describe`,
/// `isRemoteSignOut`, `stormRetrySeconds` and `livenessStatusText`). Stateless: a reason or an
/// engine status in, a kind out. The window turns the kind into localized text.
public enum DisconnectPolicy {
    /// The card the window shows for a disconnect. The cases are tried in declaration order
    /// (see `kind(_:hasConnectedOnce:)`).
    public enum Kind: Equatable, Sendable {
        case unstable
        case otherUser          // ERRINFO 0x5
        case loggedOff          // ERRINFO 0x2, 0xC
        case adminDisconnect    // ERRINFO 0x1, 0xB
        case idle               // ERRINFO 0x3, 0x4
        case serverDenied       // ERRINFO 0x7, 0x9
        case authFailed
        case passwordExpired
        /// `account`: the name mentions ACCOUNT_ (counts as an authentication failure).
        case accessDenied(account: Bool)
        case dns
        case tls
        case booting
        case network
        case connectionLost
        case generic

        /// The saved password is dropped for this kind.
        public var isAuthFailure: Bool {
            switch self {
            case .authFailed, .passwordExpired: return true
            case .accessDenied(let account): return account
            default: return false
            }
        }
    }

    /// The server ended the session because the user signed out / was logged off
    /// (ERRINFO_RPC_INITIATED_LOGOFF 0x2, ERRINFO_LOGOFF_BY_USER 0xC). Errors and "another user
    /// connected" (0x5) keep the Reconnect overlay.
    public static func isRemoteSignOut(_ reason: DisconnectReason?) -> Bool {
        guard let r = reason else { return false }
        return r.errorInfo == 0x2 || r.errorInfo == 0xC
    }

    /// Which card a disconnect gets. Server-side reasons (ERRINFO_*) first: they are the most
    /// specific; then the error name, matched by substring in a fixed order (the last group's
    /// "CONNECT" catches every remaining name that contains it).
    public static func kind(_ reason: DisconnectReason?, hasConnectedOnce: Bool) -> Kind {
        guard let r = reason else { return .connectionLost }
        let name = r.errorName.uppercased()

        if r.unstable { return .unstable }
        switch r.errorInfo {
        case 0x5: return .otherUser
        case 0x2, 0xC: return .loggedOff
        case 0x1, 0xB: return .adminDisconnect
        case 0x3, 0x4: return .idle
        case 0x7, 0x9: return .serverDenied
        default: break
        }
        if name.contains("AUTHENTICATION_FAILED") || name.contains("LOGON_FAILURE")
            || name.contains("WRONG_PASSWORD") || name.contains("NO_SUCH_USER") || name.contains("LOGON_TYPE") {
            return .authFailed
        }
        if name.contains("PASSWORD_EXPIRED") || name.contains("PASSWORD_MUST_CHANGE")
            || name.contains("PASSWORD_CERTAINLY_EXPIRED") {
            return .passwordExpired
        }
        if name.contains("ACCESS_DENIED") || name.contains("ACCOUNT_") || name.contains("INSUFFICIENT_PRIVILEGES") {
            return .accessDenied(account: name.contains("ACCOUNT_"))
        }
        if name.contains("DNS") { return .dns }
        if name.contains("TLS") || name.contains("SECURITY_NEGO") { return .tls }
        if name.contains("TARGET_BOOTING") { return .booting }
        if name.contains("CONNECT_FAILED") || name.contains("TRANSPORT") || name.contains("CONNECT_UNDEFINED")
            || name.contains("CONNECT") {
            return .network
        }
        if hasConnectedOnce { return .connectionLost }
        return .generic
    }

    /// The technical detail line's text (error text, info text if different, error name, joined
    /// by " — "); nil when there is none. The window wraps it in its "Details: …" string.
    public static func detail(_ reason: DisconnectReason?) -> String? {
        guard let r = reason else { return nil }
        var detailParts: [String] = []
        if !r.errorText.isEmpty { detailParts.append(r.errorText) }
        if !r.infoText.isEmpty, r.infoText != r.errorText { detailParts.append(r.infoText) }
        if !r.errorName.isEmpty { detailParts.append(r.errorName) }
        return detailParts.isEmpty ? nil : detailParts.joined(separator: " — ")
    }

    /// "… retrying in N s" from the engine's reconnect-storm guard.
    public static func stormRetrySeconds(_ status: String) -> Int? {
        guard status.hasPrefix("The connection was closed again right after reconnecting"),
              let r = status.range(of: "retrying in ") else { return nil }
        return Int(status[r.upperBound...].prefix { $0.isNumber })
    }

    /// The engine's reconnect statuses (naru_liveness.c).
    public enum LivenessStatus: Equatable, Sendable {
        case waitingForNetwork
        case attempt(Int)
        case nextAttempt(seconds: Int)
    }

    /// Parses a liveness status; nil for other texts.
    public static func livenessStatus(_ status: String) -> LivenessStatus? {
        if status.hasPrefix("Waiting for the network") { return .waitingForNetwork }
        if let r = status.range(of: "Reconnecting — attempt "),
           let n = Int(status[r.upperBound...].prefix { $0.isNumber }) { return .attempt(n) }
        if let r = status.range(of: "Reconnecting — next attempt in "),
           let n = Int(status[r.upperBound...].prefix { $0.isNumber }) { return .nextAttempt(seconds: n) }
        return nil
    }
}
