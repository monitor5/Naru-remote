import AppKit
import Foundation
import Network
import NaruEngine

/// Network-path and sleep/wake hints for the engine's link liveness (docs/handoff/liveness.md,
/// WP3). One process-wide `NWPathMonitor` on the default (any-interface) path plus NSWorkspace
/// sleep/wake. Every update is classified (`classify`) and fanned out on the main thread to the
/// live sessions (RDPSession+Liveness.swift), which hand it to `naru_session_network_event`:
///  - path down: a running reconnect waits ("waiting for network") without using up attempts and
///    without giving up; a connected link is probed at once with short thresholds;
///  - path up / changed (Wi-Fi ↔ hotspot, VPN/utun route, gateway change) / wake: the link is
///    probed at once (a dead one is found in ~3 s instead of ~8 s), a waiting reconnect tries now;
///  - a window whose session ended for network reasons reconnects by itself on up / changed / wake.
/// No SCNetworkReachability, no NWConnection: the engine's own probe decides whether the
/// connection to the host survived; the monitor only says "look now".
@MainActor
final class NetworkMonitor {
    static let shared = NetworkMonitor()

    enum Event: Equatable, Sendable, CustomStringConvertible {
        case pathUp, pathDown, pathChanged, willSleep, didWake

        var engine: naru_net_event {
            switch self {
            case .pathUp: return NARU_NET_PATH_UP
            case .pathDown: return NARU_NET_PATH_DOWN
            case .pathChanged: return NARU_NET_PATH_CHANGED
            case .willSleep: return NARU_NET_WILL_SLEEP
            case .didWake: return NARU_NET_DID_WAKE
            }
        }
        var description: String {
            switch self {
            case .pathUp: return "path up"
            case .pathDown: return "path down"
            case .pathChanged: return "path changed"
            case .willSleep: return "will sleep"
            case .didWake: return "did wake"
            }
        }
        /// The network may work (again) in a different way: worth a reconnect of a dead session.
        var mayHeal: Bool { self == .pathUp || self == .pathChanged || self == .didWake }
    }

    /// A path as far as reconnect decisions care: usable or not, and which way out.
    struct PathSummary: Equatable, Sendable {
        var satisfied: Bool
        var signature: String
    }

    /// Pure classification of one update (unit tested by the liveness harness).
    nonisolated static func classify(previous: PathSummary?, current: PathSummary) -> Event? {
        guard let previous else { return current.satisfied ? nil : .pathDown }
        switch (previous.satisfied, current.satisfied) {
        case (true, false): return .pathDown
        case (false, true): return .pathUp
        case (true, true): return previous.signature == current.signature ? nil : .pathChanged
        case (false, false): return nil
        }
    }

    nonisolated static func summary(_ path: NWPath) -> PathSummary {
        let interfaces = path.availableInterfaces.map { "\($0.name):\($0.type)" }.joined(separator: ",")
        let gateways = path.gateways.map { "\($0)" }.sorted().joined(separator: ",")
        let flags = [path.isExpensive ? "exp" : "", path.isConstrained ? "con" : "",
                     path.supportsIPv4 ? "v4" : "", path.supportsIPv6 ? "v6" : "",
                     path.supportsDNS ? "dns" : ""].joined(separator: "")
        return PathSummary(satisfied: path.status == .satisfied,
                           signature: "\(interfaces)|\(gateways)|\(flags)")
    }

    private var handlers: [ObjectIdentifier: (Event) -> Void] = [:]
    private var monitor: NWPathMonitor?
    private var last: PathSummary?
    private var workspaceTokens: [NSObjectProtocol] = []
    /// false only while the current path is known to be unusable
    private(set) var isUp = true
    /// Recent events (tests, HUD).
    private(set) var history: [(Date, Event)] = []

    private init() {}

    /// Starts watching (idempotent; called by the first observer).
    func start() {
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { path in
            let s = NetworkMonitor.summary(path)
            DispatchQueue.main.async { MainActor.assumeIsolated { NetworkMonitor.shared.update(s) } }
        }
        m.start(queue: DispatchQueue(label: "naru.network-monitor", qos: .utility))
        monitor = m
        let nc = NSWorkspace.shared.notificationCenter
        workspaceTokens.append(nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { NetworkMonitor.shared.deliver(.willSleep) }
        })
        workspaceTokens.append(nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { NetworkMonitor.shared.deliver(.didWake) }
        })
    }

    /// A path update (also the injection point for tests).
    func update(_ s: PathSummary) {
        let event = Self.classify(previous: last, current: s)
        last = s
        isUp = s.satisfied
        if let event { deliver(event) }
    }

    /// Sends one event to every observer (also used by tests to simulate sleep / wake).
    func deliver(_ e: Event) {
        NSLog("Naru: network %@", e.description)
        history.append((Date(), e))
        if history.count > 50 { history.removeFirst(history.count - 50) }
        for h in Array(handlers.values) { h(e) }
    }

    func observe(_ owner: AnyObject, _ handler: @escaping (Event) -> Void) {
        start()
        handlers[ObjectIdentifier(owner)] = handler
    }

    func remove(_ owner: AnyObject) {
        handlers.removeValue(forKey: ObjectIdentifier(owner))
    }

    var observerCount: Int { handlers.count }
}
