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

/// Maps a goal and what is known about the host to Naru's effective connection settings.
public enum NaruOptimizer {
    public struct Context: Hashable, Sendable {
        /// The host was seen sending HEVC (HostCodecMemory).
        public var hostSendsHEVC: Bool
        /// Hardware class from the last check (nil: never checked).
        public var hostClass: HostTuning.HostClass?
        /// Remote desktop size the session is about to request, in pixels (largest monitor).
        public var desktopWidth: Int?
        public var desktopHeight: Int?
        /// Last session's link observation.
        public var observation: HostTuning.SessionObservation?

        public init(hostSendsHEVC: Bool = false, hostClass: HostTuning.HostClass? = nil, desktopWidth: Int? = nil,
                    desktopHeight: Int? = nil, observation: HostTuning.SessionObservation? = nil) {
            self.hostSendsHEVC = hostSendsHEVC
            self.hostClass = hostClass
            self.desktopWidth = desktopWidth
            self.desktopHeight = desktopHeight
            self.observation = observation
        }

        var large: Bool {
            guard let w = desktopWidth, let h = desktopHeight else { return false }
            return HostTuning.exceedsH264Envelope(width: w, height: h)
        }
    }

    public struct Effective: Hashable, Sendable {
        public var goal: OptimizationGoal
        public var performance: PerformanceSettings
        public var largeDesktopPolicy: DisplaySettings.LargeDesktopPolicy
        /// RDP bulk compression (`/compression`). FreeRDP's default (on, highest level RDP 6.1 / XCRUSH)
        /// is kept for every goal: the server picks a level up to what the client accepts, and the
        /// remote PC's `MaxCompressionLevel` policy decides. `compressionLevel` nil = FreeRDP default.
        public var compression: Bool
        public var compressionLevel: Int?
        /// Field names that differ from the profile (for "Naru adjusted …" in the connection info).
        public var adjusted: [String]
    }

    /// The goal actually used. "Balanced" (the default) follows the host: a weak PC (class D) → low-spec,
    /// a bad link (RTT ≥ 100 ms or repeated reconnects) → smooth. Any other explicit goal wins.
    public static func resolvedGoal(_ settings: OptimizationSettings, context: Context) -> OptimizationGoal {
        guard settings.goal == .balanced else { return settings.goal }
        if context.hostClass == .d { return .lowSpec }
        if let o = context.observation, (o.rttMs ?? 0) >= 100 || o.reconnectCount >= 2 { return .smooth }
        return .balanced
    }

    /// Effective settings for a connection. With auto-adjust off or goal `custom`, the profile's own settings.
    public static func effective(profile: ConnectionProfile, context: Context) -> Effective {
        let s = profile.optimization
        guard s.autoAdjust, s.goal != .custom else {
            return Effective(goal: .custom, performance: profile.performance,
                             largeDesktopPolicy: profile.display.largeDesktopPolicy,
                             compression: true, compressionLevel: nil, adjusted: [])
        }
        return preset(resolvedGoal(s, context: context), base: profile, context: context)
    }

    /// The settings a goal stands for (also used by "Use these settings" in the editor, which writes them
    /// into the profile). UDP and frame-interpolation choices other than off/auto are the user's: UDP is
    /// never changed here (global default off, see PerformanceSettings.udpTransport).
    public static func preset(_ goal: OptimizationGoal, base profile: ConnectionProfile, context: Context) -> Effective {
        var p = profile.performance
        var large = profile.display.largeDesktopPolicy
        let hevc = context.hostSendsHEVC
        switch goal {
        case .custom:
            break
        case .sharp:
            p.codec = context.large && hevc ? .hevc : .avc444
            large = .nativeResolution
            p.wallpaper = true; p.fontSmoothing = true; p.themes = true
            p.menuAnimations = true; p.windowDrag = true; p.desktopComposition = true
            p.frameInterpolation = .off
            p.network = .auto
        case .balanced:
            p.codec = context.large && hevc ? .hevc : .avc444
            large = hevc ? .nativeResolution : .preferH264
            p.fontSmoothing = true; p.themes = true; p.windowDrag = true; p.desktopComposition = true
            p.wallpaper = true; p.menuAnimations = false
            p.frameInterpolation = .off
            p.network = .auto
        case .smooth:
            // Measured on Windows 11: a caps-8.1 ("AVC420") session gets no H.264 at all (ClearCodec/Progressive),
            // and at ≤4096×2304 AVC444v2 used ~40 % fewer bits than HEVC at the same fps (codec-verification.md §3).
            p.codec = context.large && hevc ? .hevc : .avc444
            large = hevc ? .nativeResolution : .preferH264
            p.wallpaper = false; p.menuAnimations = false
            p.fontSmoothing = true; p.themes = true; p.windowDrag = true; p.desktopComposition = true
            p.frameInterpolation = .auto
            p.network = .auto
        case .lowSpec:
            p.codec = .avc444   // not .avc420: Windows 11 then sends no H.264 (codec-verification.md §3)
            large = .preferH264
            p.wallpaper = false; p.themes = false; p.menuAnimations = false; p.windowDrag = false
            p.fontSmoothing = true; p.desktopComposition = true
            p.frameInterpolation = .auto
            p.network = .auto
        }
        var adjusted: [String] = []
        let o = profile.performance
        if p.codec != o.codec { adjusted.append("codec") }
        if large != profile.display.largeDesktopPolicy { adjusted.append("largeDesktopPolicy") }
        if p.wallpaper != o.wallpaper { adjusted.append("wallpaper") }
        if p.themes != o.themes { adjusted.append("themes") }
        if p.menuAnimations != o.menuAnimations { adjusted.append("menuAnimations") }
        if p.windowDrag != o.windowDrag { adjusted.append("windowDrag") }
        if p.fontSmoothing != o.fontSmoothing { adjusted.append("fontSmoothing") }
        if p.desktopComposition != o.desktopComposition { adjusted.append("desktopComposition") }
        if p.frameInterpolation != o.frameInterpolation { adjusted.append("frameInterpolation") }
        if p.network != o.network { adjusted.append("network") }
        return Effective(goal: goal, performance: p, largeDesktopPolicy: large, compression: true,
                         compressionLevel: nil, adjusted: adjusted)
    }

    /// The profile with the effective settings in place (what the session should connect with).
    public static func applying(_ e: Effective, to profile: ConnectionProfile) -> ConnectionProfile {
        var p = profile
        p.performance = e.performance
        p.display.largeDesktopPolicy = e.largeDesktopPolicy
        return p
    }
}
