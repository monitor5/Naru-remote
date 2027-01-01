import Foundation

/// liveness.md: a connect that died of the network (or a session whose reconnects gave up) is
/// retried with a fresh engine session after 2, 4, 8, 16, 30 s; then only a network change /
/// wake retries. Moved from `SessionWindowController.scheduleNetworkRetry` (the timer stays
/// there). The count is reset when a connection succeeds.
public struct NetworkRetryPolicy: Equatable, Sendable {
    public static let delays: [TimeInterval] = [2, 4, 8, 16, 30]

    /// Automatic retries scheduled since the last successful connect.
    public private(set) var retries = 0

    public init() {}

    /// The delay before the next automatic retry (and counts it), or nil when the retries are used up.
    public mutating func nextDelay() -> TimeInterval? {
        let delays = Self.delays
        guard retries < delays.count else { return nil }
        let delay = delays[retries]
        retries += 1
        return delay
    }

    /// A connection succeeded.
    public mutating func reset() {
        retries = 0
    }
}
