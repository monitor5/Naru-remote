import Foundation

/// Codec failure fallback (codec-verification.md), moved from `SessionWindowController.noteVideoCodec`.
/// Measured on the real Windows 11 host: after one lost HEVC picture every following frame
/// failed for as long as we watched (> 7 s); neither the facade's Refresh Rect nor a Suppress
/// Output toggle brought a key frame. Only a new connection does: so a failure run that outlives
/// one tick (2–4 s), or a graphics channel that closed under a live session, gets a quiet
/// reconnect, at most once a minute. An AV1 failure also takes AV1 off for this host.
/// Fed every 2 s while connected; time comes in as `now` (seconds, CACurrentMediaTime in the app).
public struct CodecRecoveryPolicy: Equatable, Sendable {
    /// At most one recovery reconnect per this many seconds.
    public static let minInterval: Double = 60
    /// RDPGFX codecId of AV1.
    public static let av1CodecID: UInt32 = 0x01

    /// Failures seen at the last tick (0 while no failure run was open).
    public private(set) var codecFailuresSeen: UInt64 = 0
    /// Graphics-channel closes seen at the last tick.
    public private(set) var gfxClosedSeen: UInt32 = 0
    /// Time of the last recovery reconnect.
    public private(set) var lastRecovery: Double = -1000

    public init() {}

    /// The server's codec choice is worth remembering for this host (caps confirmed, a codec in use).
    public static func remembersCodec(_ v: VideoCodecSample) -> Bool {
        v.capsVersion != 0 && !v.codec.isEmpty
    }

    public enum Decision: Equatable, Sendable {
        /// Reconnect quietly; `av1Failed`: the failure was AV1's, take AV1 off for this host.
        case recover(av1Failed: Bool)
    }

    /// One 2 s tick. Returns a decision when the picture is stuck (a failure run still open at two
    /// ticks in a row) or the graphics channel closed, and the last recovery is over a minute ago.
    public mutating func tick(_ v: VideoCodecSample, now: Double) -> Decision? {
        // a run still open at two ticks in a row: no good video frame for 2 s or more
        let stuck = v.failureRun > 0 && codecFailuresSeen > 0
        let closed = v.gfxChannelClosed > gfxClosedSeen
        codecFailuresSeen = v.failureRun > 0 ? v.codecFailures : 0
        gfxClosedSeen = v.gfxChannelClosed
        guard stuck || closed else { return nil }
        guard now - lastRecovery > Self.minInterval else { return nil }
        lastRecovery = now
        codecFailuresSeen = 0
        gfxClosedSeen = 0
        return .recover(av1Failed: v.lastFailedCodec == Self.av1CodecID)
    }
}
