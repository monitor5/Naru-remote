import Foundation
import QuartzCore

/// present-latency.md: keeps at most one drawable commit per compositor latch window.
///
/// Measured on macOS 27 (windowed, 60 Hz): a drawable committed before ≈1 ms ahead of a vsync
/// is on glass one refresh after that vsync; one committed later waits a whole extra refresh.
/// Drawables are shown in order, each for at least one refresh, so a second commit inside one
/// latch window (or a commit that missed its latch) starts a queue that then stays — +1..+2
/// refreshes of latency for as long as frames keep coming every refresh. The pacer refuses a
/// second commit per window, and when two presented frames in a row reach the glass later than
/// their window predicts, leaves one window empty so the queue drains.
public final class PresentPacer: @unchecked Sendable {
    public init() {}
    private let lock = NSLock()
    private var lastVsync: CFTimeInterval = 0
    private var refresh: CFTimeInterval = 1.0 / 60
    private var lastCommit: CFTimeInterval = 0
    private var skipUntil: CFTimeInterval = 0
    private var lateRun = 0
    private var drainPending = false
    private(set) var drains = 0
    /// Latch deadline ahead of the vsync (measured 0.7–1.2 ms; conservative).
    public static let latchMargin: CFTimeInterval = 0.0015
    public static let debug = ProcessInfo.processInfo.environment["NARU_PRESENT_DEBUG"] == "1"

    public func noteVsync(_ t: CFTimeInterval, refresh r: CFTimeInterval) {
        lock.lock(); defer { lock.unlock() }
        lastVsync = t
        if r > 0.002 && r < 0.05 { refresh = r }
    }

    private func windowStartLocked(_ t: CFTimeInterval) -> CFTimeInterval {
        let base = lastVsync - Self.latchMargin
        return base + ((t - base) / refresh).rounded(.down) * refresh
    }

    public func mayCommit(now: CFTimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard lastVsync > 0 else { return true }
        if now < skipUntil { return false }
        let ws = windowStartLocked(now)
        guard lastCommit < ws else { return false }
        if drainPending {
            // Leave this whole latch window without a commit: the compositor takes one queued
            // drawable and the queue shrinks by one.
            drainPending = false
            skipUntil = ws + refresh
            return false
        }
        return true
    }

    public func noteCommit(_ t: CFTimeInterval) {
        lock.lock(); lastCommit = max(lastCommit, t); lock.unlock()
    }

    /// Late latch: lead before the estimated latch deadline (adaptive, presented feedback).
    private(set) var lead: CFTimeInterval = 0.003
    public static let minLead: CFTimeInterval = 0.002, maxLead: CFTimeInterval = 0.010
    private var onTimeJIT = 0
    private(set) var jitLate = 0, jitCommits = 0

    /// When a late-latch commit should happen: just ahead of the deadline of the current
    /// window when it has no commit yet, else of the next one.
    public func lateLatchTime(now: CFTimeInterval) -> CFTimeInterval {
        lock.lock(); defer { lock.unlock() }
        guard lastVsync > 0 else { return now }
        let ws = windowStartLocked(now)
        let occupied = lastCommit >= ws || now < skipUntil || drainPending
        let target = ws + (occupied ? 2 : 1) * refresh - lead
        return target > now ? target : (occupied ? target + refresh : now)
    }

    /// Presented handler (any thread). `jit`: the commit was a late-latch one.
    public func feedback(jit: Bool) -> @Sendable (CFTimeInterval, CFTimeInterval) -> Void {
        { [weak self] committed, presented in self?.presented(committed: committed, at: presented, jit: jit) }
    }

    private func presented(committed: CFTimeInterval, at t: CFTimeInterval, jit: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        guard t > 0, lastVsync > 0 else { return }
        // Best achievable: the vsync that ends the commit's latch window, plus one refresh.
        let expected = windowStartLocked(committed) + refresh + Self.latchMargin + refresh
        let late = t > expected + refresh / 2
        if jit {
            jitCommits += 1
            if late {
                // The late-latch commit missed its latch: start earlier.
                jitLate += 1
                lead = min(Self.maxLead, lead + 0.001)
                onTimeJIT = 0
            } else {
                onTimeJIT += 1
                if onTimeJIT >= 120 { onTimeJIT = 0; lead = max(Self.minLead, lead - 0.00025) }
            }
        }
        lateRun = late ? lateRun + 1 : 0
        if Self.debug { print(String(format: "pacer: commit %.4f glass %.4f expected %.4f late %d run %d vs %.4f r %.4f jit %d lead %.2f", committed, t, expected, late ? 1 : 0, lateRun, lastVsync, refresh, jit ? 1 : 0, lead * 1000)) }
        if lateRun >= 2, !drainPending, skipUntil < t {
            lateRun = 0
            drainPending = true      // the next window that would get a commit stays empty
            drains += 1
        }
    }
}
