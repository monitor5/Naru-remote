// Host setup runtime, pure part: time source for the runner and the marker watcher, so the
// tests can run the timing gates on a virtual clock.

import Foundation

/// A cancellable scheduled block.
@MainActor
protocol HostSetupTimer: AnyObject {
    func cancel()
}

/// Time and delayed work on the main thread.
@MainActor
protocol HostSetupClock: AnyObject {
    /// Monotonic seconds.
    var now: TimeInterval { get }
    @discardableResult
    func after(_ seconds: TimeInterval, _ block: @escaping @MainActor () -> Void) -> HostSetupTimer
}

/// The real clock: DispatchQueue.main and the monotonic uptime.
@MainActor
final class MainQueueClock: HostSetupClock {
    static let shared = MainQueueClock()

    private final class Item: HostSetupTimer {
        let work: DispatchWorkItem
        init(_ work: DispatchWorkItem) { self.work = work }
        func cancel() { work.cancel() }
    }

    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    @discardableResult
    func after(_ seconds: TimeInterval, _ block: @escaping @MainActor () -> Void) -> HostSetupTimer {
        let work = DispatchWorkItem { MainActor.assumeIsolated { block() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, seconds), execute: work)
        return Item(work)
    }
}
