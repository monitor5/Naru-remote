import Foundation

/// What each host was seen to send, remembered across sessions (codec-verification.md, "HEVC
/// size policy"). The H.264 size wall (4096 wide, 36 864 macroblocks; Windows switches to a
/// non-video codec above it, and this Mac's H.264 hardware decoder stops there too) does not
/// apply to a session the server runs in HEVC: measured on the real Windows 11 host, 4112×2582
/// stayed HEVC 4:2:0 in hardware at 64 fps and a live resize 1080p → 4112×2582 kept the session.
/// The session only learns the codec after connecting, so the window asks this store before
/// it picks a connect-time size.
public final class HostCodecMemory: @unchecked Sendable {
    public static let shared = HostCodecMemory()

    /// How long an observation counts: host settings (the HEVC policy) can be changed.
    public static let validity: TimeInterval = 30 * 24 * 3600

    private let defaults: UserDefaults
    private let key = "naru.hostCodecMemory.v1"
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// "host:port", lower-cased (the same host via another name is another entry).
    public static func hostKey(host: String, port: Int) -> String {
        "\(host.trimmingCharacters(in: .whitespaces).lowercased()):\(port)"
    }

    /// The host sent HEVC (confirmed RDPGFX 11.2+ and HEVC frames) within `validity`.
    public func sendsHEVC(host: String, port: Int, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let t = table()[Self.hostKey(host: host, port: port)] else { return false }
        return now.timeIntervalSince1970 - t < Self.validity
    }

    /// Records what a connected session decoded. `hevc == false` forgets the host only when the
    /// session was offered HEVC (the server had the choice and did not take it).
    public func note(host: String, port: Int, hevc: Bool, offeredHEVC: Bool, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        var t = table()
        let k = Self.hostKey(host: host, port: port)
        if hevc {
            // write at most once a day per host
            if let old = t[k], now.timeIntervalSince1970 - old < 24 * 3600 { return }
            t[k] = now.timeIntervalSince1970
        } else if offeredHEVC, t[k] != nil {
            t[k] = nil
        } else {
            return
        }
        defaults.set(t, forKey: key)
    }

    // ---- AV1 failures: AV1 decode failed on this host → stop offering AV1 there for a week

    private let av1Key = "naru.hostCodecMemory.av1Failed.v1"
    public static let av1Avoidance: TimeInterval = 7 * 24 * 3600

    public func avoidsAV1(host: String, port: Int, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let t = defaults.dictionary(forKey: av1Key) as? [String: Double] ?? [:]
        guard let at = t[Self.hostKey(host: host, port: port)] else { return false }
        return now.timeIntervalSince1970 - at < Self.av1Avoidance
    }

    public func noteAV1Failure(host: String, port: Int, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        var t = defaults.dictionary(forKey: av1Key) as? [String: Double] ?? [:]
        t[Self.hostKey(host: host, port: port)] = now.timeIntervalSince1970
        defaults.set(t, forKey: av1Key)
    }

    public func forget(host: String, port: Int) {
        lock.lock(); defer { lock.unlock() }
        var t = table()
        t[Self.hostKey(host: host, port: port)] = nil
        defaults.set(t, forKey: key)
    }

    private func table() -> [String: Double] {
        defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
    }
}

public extension PerformanceSettings.Codec {
    /// The session may run a video codec (H.264 or HEVC) at all.
    var allowsVideoCodec: Bool {
        switch self {
        case .auto, .av1, .hevc, .avc444, .avc420: return true
        case .progressive, .legacy: return false
        }
    }

    /// HEVC is offered to the server.
    var offersHEVC: Bool { self == .auto || self == .av1 || self == .hevc }
}
