import Foundation
import NaruEngine

/// Link liveness glue (docs/handoff/liveness.md): network / sleep hints into the engine, and
/// the engine's liveness numbers out for the HUD.
extension RDPSession {
    /// Called from `start()` once the engine runs: forward every network event to it.
    @MainActor func startNetworkWatch() {
        guard naru_liveness_is_enabled() else { return } // off by default until verified
        let monitor = NetworkMonitor.shared
        monitor.observe(self) { [weak self] event in
            guard let self, let h = self.handle else { return }
            naru_session_network_event(h, event.engine)
        }
        // started while the Mac has no network: the first attempts wait for it
        if !monitor.isUp, let h = handle { naru_session_network_event(h, NARU_NET_PATH_DOWN) }
    }

    /// Called from `close()`.
    @MainActor func stopNetworkWatch() {
        NetworkMonitor.shared.remove(self)
    }

    /// Engine liveness snapshot (any state), nil once closed.
    @MainActor func liveness() -> naru_liveness_info? {
        guard let h = handle else { return nil }
        var info = naru_liveness_info()
        return naru_session_get_liveness(h, &info) ? info : nil
    }
}

extension RDPSession {
    /// HUD "Link" row: time since the server last sent anything, and the last probe round trip.
    static func linkText(_ st: naru_stats) -> String {
        let names = ["—", "connecting", "ok", "quiet", "suspect", "dead", "waiting for network", "backoff"]
        let state = Int(st.liveness_state) < names.count ? names[Int(st.liveness_state)] : "?"
        var text = "\(state) · rx \(st.last_rx_ms_ago) ms ago"
        if st.probe_rtt_ms > 0 { text += " · probe \(st.probe_rtt_ms) ms" }
        return text
    }
}

extension SessionWindowController {
    /// The engine's reconnect statuses (naru_liveness.c), localized; nil for other texts.
    static func livenessStatusText(_ status: String) -> String? {
        if status.hasPrefix("Waiting for the network") { return L10n.waitingForNetwork }
        if let r = status.range(of: "Reconnecting — attempt "),
           let n = Int(status[r.upperBound...].prefix { $0.isNumber }) { return L10n.reconnectAttempt(n) }
        if let r = status.range(of: "Reconnecting — next attempt in "),
           let n = Int(status[r.upperBound...].prefix { $0.isNumber }) { return L10n.reconnectNextAttempt(n) }
        return nil
    }
}
