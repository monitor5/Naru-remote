import Foundation

// Values the session engine hands to the UI (moved from NaruSession/Engine/RDPSession.swift and
// Window/SessionOverlay.swift). The conversions from the C facade's types stay in NaruSession.

public struct DisconnectReason: Sendable {
    public var errorCode: UInt32
    public var errorName: String
    public var errorText: String
    public var errorInfo: UInt32
    public var infoText: String
    public var byUser: Bool
    /// The engine gave up because every automatic reconnect was closed again right away.
    public var unstable: Bool = false
    /// The server could not be reached any more (link dead / reconnects failed for the give-up
    /// period), not a server decision: the window reconnects by itself when the network changes.
    public var networkFailure: Bool = false

    public init(errorCode: UInt32, errorName: String, errorText: String, errorInfo: UInt32, infoText: String,
                byUser: Bool, unstable: Bool = false, networkFailure: Bool = false) {
        self.errorCode = errorCode
        self.errorName = errorName
        self.errorText = errorText
        self.errorInfo = errorInfo
        self.infoText = infoText
        self.byUser = byUser
        self.unstable = unstable
        self.networkFailure = networkFailure
    }
}

public struct CertificatePrompt: Sendable {
    public var host: String
    public var port: UInt16
    public var commonName: String
    public var subject: String
    public var issuer: String
    public var fingerprint: String
    public var flags: UInt32
    public var changed: Bool
    public var oldSubject: String
    public var oldIssuer: String
    public var oldFingerprint: String

    public init(host: String, port: UInt16, commonName: String, subject: String, issuer: String,
                fingerprint: String, flags: UInt32, changed: Bool, oldSubject: String, oldIssuer: String,
                oldFingerprint: String) {
        self.host = host
        self.port = port
        self.commonName = commonName
        self.subject = subject
        self.issuer = issuer
        self.fingerprint = fingerprint
        self.flags = flags
        self.changed = changed
        self.oldSubject = oldSubject
        self.oldIssuer = oldIssuer
        self.oldFingerprint = oldFingerprint
    }
}

public enum CredentialKind: Sendable { case server, gateway, smartcardPIN, other }

public struct CredentialPrompt: Sendable {
    public var kind: CredentialKind
    public var username: String
    public var domain: String

    public init(kind: CredentialKind, username: String, domain: String) {
        self.kind = kind
        self.username = username
        self.domain = domain
    }
}

public struct CredentialAnswer: Sendable {
    public var username: String
    public var domain: String
    public var password: String
    public var remember: Bool

    public init(username: String, domain: String, password: String, remember: Bool) {
        self.username = username
        self.domain = domain
        self.password = password
        self.remember = remember
    }
}

/// Swift-side mirror of `naru_cert_decision`.
public enum CertDecision { case reject, trustOnce, trustAlways }

/// Display parameters for `naru_session_set_display` / `naru_session_resize`.
public struct RemoteDisplay: Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var desktopScale: Int
    public var deviceScale: Int

    public init(width: Int, height: Int, desktopScale: Int, deviceScale: Int) {
        self.width = width
        self.height = height
        self.desktopScale = desktopScale
        self.deviceScale = deviceScale
    }
}

/// The engine session's state (`SessionState(naru_state)` is in NaruSession).
public enum SessionState: Equatable, Sendable {
    case idle, connecting, connected, reconnecting, disconnected
}

/// Numbers the adaptive Retina policy watches (`RDPSession.LinkQuality`).
public struct LinkSample: Sendable {
    public var rttMs: Int          // 0 = not reported
    public var bandwidthKbps: Int  // 0 = not reported
    public var fps: Double
    public var decodeMs: Double

    public init(rttMs: Int, bandwidthKbps: Int, fps: Double, decodeMs: Double) {
        self.rttMs = rttMs
        self.bandwidthKbps = bandwidthKbps
        self.fps = fps
        self.decodeMs = decodeMs
    }
}

/// What the graphics pipeline is doing right now (codec-verification.md; `RDPSession.VideoCodecState`).
public struct VideoCodecSample: Sendable {
    public var capsVersion: UInt32      // RDPGFX capset the server confirmed, 0 = none
    public var codec: String            // e.g. "HEVC 4:2:0", "H.264 AVC444v2", "" = none yet
    public var isHEVC: Bool { codec.hasPrefix("HEVC") }
    public var codecFailures: UInt64    // dropped video commands (decode failed)
    public var failureRun: UInt32       // consecutive failures now (picture stale while > 0)
    public var gfxChannelClosed: UInt32 // graphics channel closed while connected: frozen picture
    public var lastFailedCodec: UInt32  // RDPGFX codecId of the last failure (0x01 AV1, 0x10 HEVC …)
    public var refreshRequests: UInt32

    public init(capsVersion: UInt32, codec: String, codecFailures: UInt64, failureRun: UInt32,
                gfxChannelClosed: UInt32, lastFailedCodec: UInt32, refreshRequests: UInt32) {
        self.capsVersion = capsVersion
        self.codec = codec
        self.codecFailures = codecFailures
        self.failureRun = failureRun
        self.gfxChannelClosed = gfxChannelClosed
        self.lastFailedCodec = lastFailedCodec
        self.refreshRequests = refreshRequests
    }
}
