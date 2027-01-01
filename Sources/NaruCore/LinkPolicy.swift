import Foundation

/// One place for "is this link slow?" — used by adaptive Retina, the connection bar's link dot
/// and the remote-PC optimizer, which had three copies of the same numbers.
public enum LinkPolicy {
    /// Below this the link counts as slow (kbit/s).
    public static let slowBandwidthKbps = 10_000
    /// Above this the link counts as fast (kbit/s).
    public static let fastBandwidthKbps = 25_000
    public static let slowRttMs = 150
    public static let fastRttMs = 80
    /// A 60 Hz frame is 16.7 ms; upload and the rest of the frame need ~2 of them. (4K AVC444
    /// decodes in ~11 ms on an M1 Max, patch 0017.)
    public static let slowDecodeMs = 14.0
    public static let fastDecodeMs = 8.0
    /// Decode time only means something while frames are flowing.
    public static let decodeMinFps = 20.0

    /// The server's auto-detect "bandwidth" is what it measured on the traffic it happened to
    /// send, so on a quiet desktop over TCP it is only a floor (real Windows 11 on a LAN with
    /// 345 Mbit/s over UDP reported 0.5–13 Mbit/s over TCP, 2026-12-17). It says "slow link"
    /// only when the stream actually fills at least half of it; a high figure proves capacity.
    /// Otherwise: unknown (0).
    public static func trustedBandwidth(reportedKbps: Int, inKbps: Int) -> Int {
        guard reportedKbps > 0 else { return 0 }
        if reportedKbps >= fastBandwidthKbps { return reportedKbps }
        return inKbps * 2 >= reportedKbps ? reportedKbps : 0
    }

    /// `bandwidthKbps` 0 = unknown.
    public static func isSlowLink(bandwidthKbps: Int, rttMs: Int) -> Bool {
        (bandwidthKbps > 0 && bandwidthKbps < slowBandwidthKbps) || rttMs > slowRttMs
    }
    public static func isFastLink(bandwidthKbps: Int, rttMs: Int) -> Bool {
        (bandwidthKbps == 0 || bandwidthKbps > fastBandwidthKbps) && rttMs < fastRttMs
    }
    public static func isSlowDecode(fps: Double, decodeMs: Double) -> Bool {
        fps > decodeMinFps && decodeMs > slowDecodeMs
    }

    public enum Grade: String, Sendable { case good, fair, poor }
    public static func grade(rttMs: Int, bandwidthKbps: Int, fps: Double, decodeMs: Double) -> Grade {
        if isSlowLink(bandwidthKbps: bandwidthKbps, rttMs: rttMs) || isSlowDecode(fps: fps, decodeMs: decodeMs) { return .poor }
        if (bandwidthKbps > 0 && bandwidthKbps < fastBandwidthKbps) || rttMs >= fastRttMs || decodeMs >= fastDecodeMs { return .fair }
        return .good
    }
}
