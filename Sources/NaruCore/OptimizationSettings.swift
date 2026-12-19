import Foundation

/// What a connection is optimized for (design-rdp-optimizer §6). Naru-side only: never touches the remote PC.
public enum OptimizationGoal: String, Codable, CaseIterable, Sendable {
    /// Smoothness first (bad links): 4:2:0, fewer visual effects, frame interpolation.
    case smooth
    /// Default: H.264 4:4:4 within the H.264 size limit, HEVC above it.
    case balanced
    /// Sharp text first: H.264 4:4:4, every visual effect.
    case sharp
    /// Weak remote PC: H.264 4:2:0, visual effects off, interpolation.
    case lowSpec
    /// The connection's own Performance settings, untouched.
    case custom
}

/// Per-profile optimizer settings (`ConnectionProfile.optimization`).
public struct OptimizationSettings: Codable, Hashable, Sendable {
    public var goal: OptimizationGoal = .balanced
    /// On connect, check the session statistics (no input to the remote PC) and say when something could be better.
    public var notifyOnConnect: Bool = true
    /// Adjust Naru's connection settings to the goal and to what is known about the host. Off: the
    /// Performance tab's settings are used as they are.
    public var autoAdjust: Bool = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        goal = (try? c.decodeIfPresent(OptimizationGoal.self, forKey: .goal)) ?? .balanced
        notifyOnConnect = (try? c.decodeIfPresent(Bool.self, forKey: .notifyOnConnect)) ?? true
        autoAdjust = (try? c.decodeIfPresent(Bool.self, forKey: .autoAdjust)) ?? false
    }
}
