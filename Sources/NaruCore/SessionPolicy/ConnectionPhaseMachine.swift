import Foundation

/// Steady presentation while the link flaps (no dim on/off, no title/bar flicker). Moved from
/// `SessionWindowController` (`phase`, `reconnectStarts`, `hasConnectedOnce`, `lastStatus`,
/// `quietConnect`, `isUnstable`, the hold computed in `didConnect`, the reveal condition of
/// `waitThenPresentConnected`, the choice of the reconnecting card's text).
///
/// The controller feeds it the engine's events in the order it gets them and performs the side
/// effects (phase in the title / bar, overlay card, timers); this type keeps the state and makes
/// the decisions. Time comes in as `now` (seconds, CACurrentMediaTime in the app).
public struct ConnectionPhaseMachine: Equatable, Sendable {
    /// Reconnects counted for "unstable" (two within this window).
    public static let unstableWindow: Double = 30
    /// An unstable link keeps the reconnecting card until the connection has lasted this long.
    public static let stableAfter: Double = 10
    /// After an automatic reconnect the card stays at least this long.
    public static let reconnectHold: Double = 2.5
    /// The overlay goes once a new frame is on screen, or after this long without one.
    public static let firstFrameTimeout: Double = 3

    /// The phase shown in the title, tab and bar.
    public private(set) var phase: SessionPhase = .connecting
    /// Times automatic reconnects started (last 30 s).
    public private(set) var reconnectStarts: [Double] = []
    public private(set) var hasConnectedOnce = false
    /// The engine's last status text.
    public private(set) var lastStatus = ""
    /// The next connect is a deliberate display-mode reconnect: no overlay, no phase change,
    /// the last frame stays on screen.
    public private(set) var quietConnect = false

    public init() {}

    /// Two or more automatic reconnects started within `unstableWindow`.
    public func isUnstable(now: Double) -> Bool {
        reconnectStarts.filter { now - $0 < Self.unstableWindow }.count >= 2
    }

    // MARK: events

    /// The phase the controller now shows.
    public mutating func enter(_ p: SessionPhase) {
        phase = p
    }

    /// A display-mode / host-setup reconnect: the next connect is quiet.
    public mutating func quietReconnectRequested() {
        quietConnect = true
    }

    /// A new engine session is being started. Returns true when the connect is announced
    /// (phase "connecting" and the connecting card); false for a quiet connect.
    public mutating func connectStarted() -> Bool {
        lastStatus = ""
        return !quietConnect
    }

    /// The engine session could not be started.
    public mutating func connectFailed() {
        quietConnect = false
    }

    /// The engine reports idle / connecting: true when the phase "connecting" is shown.
    public var announcesConnecting: Bool { !quietConnect }

    /// What `connected` asks the controller to do.
    public struct Connected: Equatable, Sendable {
        /// Show the "unstable, reconnecting" card now (the reveal waits `holdFor`).
        public var showUnstableCard: Bool
        /// Seconds before the overlay may go and "connected" may show.
        public var holdFor: Double
        /// The first successful connection of this window.
        public var firstConnect: Bool
    }

    /// The engine connected. The overlay (and the phase shown in the title, tab and bar) changes
    /// only once the new connection's first frame is on screen — and, while the link keeps
    /// dropping right after reconnecting, only once it has lasted `stableAfter` s. So a flapping
    /// link shows one steady "reconnecting" card instead of the dim switching on and off. After
    /// an automatic reconnect the card also stays `reconnectHold` s, so a link that drops again
    /// right away (the engine backs off 2/4/8 s) never toggles the dim at all. A display-mode
    /// reconnect is a new connection by choice: no hold, no "unstable".
    public mutating func connected(now: Double) -> Connected {
        let unstable = isUnstable(now: now)
        let afterReconnect = phase == .reconnecting
        let quiet = quietConnect
        quietConnect = false
        let hold = quiet ? 0 : unstable ? Self.stableAfter : (afterReconnect ? Self.reconnectHold : 0)
        let first = !hasConnectedOnce
        hasConnectedOnce = true
        return Connected(showUnstableCard: unstable && !quiet, holdFor: hold, firstConnect: first)
    }

    /// The reveal condition (polled at 30 Hz after `connected`): a new frame was presented or
    /// `firstFrameTimeout` passed, and the hold is over.
    public static func shouldReveal(framePresented: Bool, elapsed: Double, holdFor: Double) -> Bool {
        (framePresented || elapsed >= firstFrameTimeout) && elapsed >= holdFor
    }

    /// The engine started an automatic reconnect. The controller then shows the reconnecting
    /// card (`reconnectStatus`) and the phase "reconnecting" if it is not shown yet.
    public mutating func autoReconnectStarted(now: Double) {
        quietConnect = false
        reconnectStarts.append(now)
        reconnectStarts.removeAll { now - $0 > Self.unstableWindow }
    }

    /// The engine session ended.
    public mutating func disconnected() {
        quietConnect = false
    }

    /// The engine sent a status text.
    public mutating func statusChanged(_ status: String) {
        lastStatus = status
    }

    /// The reconnecting card's text, before localization.
    public enum ReconnectStatus: Equatable, Sendable {
        /// The engine's reconnect-storm guard waits this many seconds.
        case stormRetry(seconds: Int)
        case unstable
        case liveness(DisconnectPolicy.LivenessStatus)
        /// The engine's status as it is (may be empty).
        case engine(String)
    }

    public func reconnectStatus(now: Double) -> ReconnectStatus {
        if let seconds = DisconnectPolicy.stormRetrySeconds(lastStatus) { return .stormRetry(seconds: seconds) }
        if isUnstable(now: now) { return .unstable }
        if let l = DisconnectPolicy.livenessStatus(lastStatus) { return .liveness(l) }
        return .engine(lastStatus)
    }
}
