import Foundation
import QuartzCore
import os

/// Runs `body` on the main thread, asynchronously, with main-actor isolation.
@inline(__always)
func onMain(_ body: @escaping @MainActor () -> Void) {
    DispatchQueue.main.async {
        MainActor.assumeIsolated(body)
    }
}

/// A boolean shared between the protocol thread and the main thread. Backed by an
/// unfair lock (uncontended cost is a few nanoseconds, no allocation per access).
final class AtomicFlag: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<Bool>

    init(_ initial: Bool = false) {
        lock = OSAllocatedUnfairLock(initialState: initial)
    }

    var value: Bool {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }

    /// Stores `newValue` and returns what was there before.
    @discardableResult
    func exchange(_ newValue: Bool) -> Bool {
        lock.withLock { state in
            let old = state
            state = newValue
            return old
        }
    }
}

/// Counters for the connection HUD. Written from the protocol thread (remote updates)
/// and the main thread (presented frames), read by the HUD twice a second.
final class FrameStats: @unchecked Sendable {
    struct Snapshot: Sendable {
        var presentedFrames: UInt64 = 0
        var remoteUpdates: UInt64 = 0
        var uploadedPixels: UInt64 = 0
        /// `CACurrentMediaTime()` of the last remote update; 0 = never.
        var lastUpdateTime: CFTimeInterval = 0
        var remoteWidth: Int = 0
        var remoteHeight: Int = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: Snapshot())

    func notePresented() {
        lock.withLock { $0.presentedFrames &+= 1 }
    }

    func noteRemoteUpdate(pixels: Int) {
        let now = CACurrentMediaTime()
        lock.withLock { state in
            state.remoteUpdates &+= 1
            state.uploadedPixels &+= UInt64(max(0, pixels))
            state.lastUpdateTime = now
        }
    }

    func setRemoteSize(width: Int, height: Int) {
        lock.withLock { state in
            state.remoteWidth = width
            state.remoteHeight = height
        }
    }

    func snapshot() -> Snapshot {
        lock.withLock { $0 }
    }
}

/// Wakes the (possibly paused) display link when the protocol thread produced a frame.
/// The display link only runs while there is something to draw, so idle sessions cost
/// nothing.
final class FrameSignal: @unchecked Sendable {
    let dirty = AtomicFlag(false)
    let paused = AtomicFlag(true)
    private let wakePending = AtomicFlag(false)
    private let wakeLock = OSAllocatedUnfairLock<(@MainActor () -> Void)?>(initialState: nil)

    /// Main thread: installs the closure that resumes the display link.
    func setWake(_ wake: (@MainActor () -> Void)?) {
        wakeLock.withLock { $0 = wake }
    }

    /// Any thread: there is new content to present.
    func contentChanged() {
        dirty.value = true
        // Order matters: `dirty` is set before `paused` is read, and the main thread
        // sets `paused` before it re-reads `dirty`, so a frame can never be stranded.
        if paused.value, !wakePending.exchange(true) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.wakePending.value = false
                    let wake = self.wakeLock.withLock { $0 }
                    wake?()
                }
            }
        }
    }
}

/// Where the remote desktop lands inside the drawable: aspect-fit, centred, whole pixels.
struct FitGeometry: Equatable, Sendable {
    var x: Int = 0
    var y: Int = 0
    var width: Int = 0
    var height: Int = 0

    var isEmpty: Bool { width <= 0 || height <= 0 }

    static func fit(remoteWidth rw: Int, remoteHeight rh: Int,
                    drawableWidth dw: Int, drawableHeight dh: Int) -> FitGeometry {
        guard rw > 0, rh > 0, dw > 0, dh > 0 else { return FitGeometry() }
        let scale = min(Double(dw) / Double(rw), Double(dh) / Double(rh))
        let w = max(1, min(dw, Int((Double(rw) * scale).rounded())))
        let h = max(1, min(dh, Int((Double(rh) * scale).rounded())))
        return FitGeometry(x: (dw - w) / 2, y: (dh - h) / 2, width: w, height: h)
    }
}
