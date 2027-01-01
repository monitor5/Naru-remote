import Foundation

/// Large desktops vs H.264 (chrome.md "H.264 envelope"), moved from `SessionWindowController`
/// (`h264Session`, `lastSizeChange`, `lastModeSwitch`, `fitsCodec`, `modeSwitchNeeded`).
/// Windows picks H.264 per connection from the connect-time size; a live resize of an H.264
/// connection beyond the envelope ends the session. So such changes reconnect quietly with the
/// new size instead ("display-mode switch"). Time comes in as `now` (seconds, CACurrentMediaTime
/// in the app).
public struct DisplayModePolicy: Equatable, Sendable {
    /// Into the envelope only once the size has settled this long.
    public static let settle: Double = 1.0
    /// Never more than one switch per this interval.
    public static let minInterval: Double = 3.0

    /// The current connection's connect-time desktop (every monitor) was inside the H.264
    /// envelope and the profile allows H.264: it may be an H.264 session.
    public private(set) var h264Session = false
    /// When the wanted size last changed (window resized, display changed).
    public private(set) var lastSizeChange: Double = 0
    public private(set) var lastModeSwitch: Double = -100

    public init() {}

    public static func fitsCodec(_ d: RemoteDisplay) -> Bool {
        MultiMonitorLayout.fitCodecLimits(width: d.width, height: d.height) == (d.width, d.height)
    }

    /// Per monitor: Windows encodes one GFX surface per monitor. Evidence (real Windows 11):
    /// live layouts with desktops of 4800×1080, 4160×1600 and 7680×2160 (every monitor inside
    /// the envelope) in a session that connected at 1920×1080 were honoured and kept running,
    /// while one monitor of 4112×2582 ended the session (multimon.md §14).
    public static func fitsCodec(_ l: RemoteLayout) -> Bool {
        l.monitors.allSatisfy { MultiMonitorLayout.fitCodecLimits(width: $0.rect.width, height: $0.rect.height) == ($0.rect.width, $0.rect.height) }
    }

    /// A new engine session starts with this connect-time layout (multi-monitor) or display.
    public mutating func connectStarted(codecAllowsH264: Bool, layout: RemoteLayout?, display: RemoteDisplay) {
        h264Session = codecAllowsH264 && (layout.map { Self.fitsCodec($0) } ?? Self.fitsCodec(display))
    }

    /// An automatic reconnect connected: it announced the current size / layout (engine), which
    /// decides whether the new connection can be an H.264 session.
    public mutating func autoReconnected(codecAllowsH264: Bool, multiActive: Bool, plannedLayout: RemoteLayout?,
                                         requestedDisplay: RemoteDisplay?) {
        h264Session = codecAllowsH264 && (multiActive ? plannedLayout.map { Self.fitsCodec($0) } ?? false
                                                      : requestedDisplay.map { Self.fitsCodec($0) } ?? false)
    }

    /// The wanted size changed.
    public mutating func sizeChanged(now: Double) {
        lastSizeChange = now
    }

    /// A display-mode reconnect starts.
    public mutating func switched(now: Double) {
        lastModeSwitch = now
    }

    /// `.nativeResolution`: nil = a live resize / layout is fine; else a display-mode reconnect
    /// is needed after the returned delay (0 = now). Into the envelope only once the size has
    /// settled for `settle`; never more than one switch per `minInterval`.
    /// - Parameters:
    ///   - inside: the wanted size / layout fits the envelope.
    ///   - hevcSession: evaluated only for `.nativeResolution` with H.264 allowed.
    public func switchNeeded(inside: Bool, largeDesktopPolicy: DisplaySettings.LargeDesktopPolicy,
                             codecAllowsH264: Bool, hevcSession: @autoclosure () -> Bool, multiActive: Bool,
                             now: Double) -> Double? {
        guard largeDesktopPolicy == .nativeResolution, codecAllowsH264 else { return nil }
        // HEVC: no size wall, live resize works (real host, single monitor 4112×2582). Multi-monitor
        // HEVC is not measured yet: keep the H.264 rule there.
        if hevcSession(), !multiActive { return nil }
        let interval = lastModeSwitch + Self.minInterval - now
        if h264Session, !inside { return max(0, interval) }
        if !h264Session, inside { return max(0, max(interval, lastSizeChange + Self.settle - now)) }
        return nil
    }
}
