import Foundation
import NaruCore
import NaruEngine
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

/// Wakes the (possibly paused) display links of the views showing a desktop when the protocol
/// thread produced a frame. A display link only runs while there is something to draw, so
/// idle sessions cost nothing.
///
/// One `Tap` per view (multi-monitor: one view per remote monitor, all showing one desktop).
/// A tap has a region — the framebuffer rectangle its view samples — so an update elsewhere
/// does not wake it: a monitor nobody touches stays at ~0 cost.
final class FrameSignal: @unchecked Sendable {
    final class Tap: @unchecked Sendable {
        /// Something new to present.
        let dirty = AtomicFlag(false)
        /// The view's display link is paused (set by the view before it re-reads `dirty`).
        let paused = AtomicFlag(true)
        /// The same frame must be drawn again (drawable size, scaling, another desktop shown),
        /// as opposed to `dirty`, which also fires for frames the interpolator may delay.
        let force = AtomicFlag(false)
        fileprivate let wakePending = AtomicFlag(false)
        fileprivate let wake: @MainActor () -> Void
        /// present-latency.md: when set, every frame also schedules this on the main queue
        /// (coalesced) so the view can draw on arrival instead of waiting for the next tick.
        fileprivate let arrival: (@MainActor () -> Void)?
        fileprivate let arrivalPending = AtomicFlag(false)
        /// Framebuffer area the view samples; nil = all of it.
        fileprivate let region = OSAllocatedUnfairLock<PixelRect?>(initialState: nil)
        fileprivate init(wake: @escaping @MainActor () -> Void, arrival: (@MainActor () -> Void)?) {
            self.wake = wake
            self.arrival = arrival
        }
    }

    private let taps = OSAllocatedUnfairLock<[Tap]>(initialState: [])

    /// Main thread: a view starts showing the desktop; `wake` resumes its display link.
    func addTap(wake: @escaping @MainActor () -> Void, arrival: (@MainActor () -> Void)? = nil) -> Tap {
        let t = Tap(wake: wake, arrival: arrival)
        taps.withLock { $0.append(t) }
        return t
    }

    func removeTap(_ tap: Tap) {
        taps.withLock { $0.removeAll { $0 === tap } }
        tap.paused.value = true
    }

    /// The framebuffer rectangle the tap's view samples (nil: the whole desktop).
    func setRegion(_ r: PixelRect?, for tap: Tap) {
        tap.region.withLock { $0 = r }
    }

    /// Any thread: there is new content for every view.
    func contentChanged() {
        for t in taps.withLock({ $0 }) { mark(t) }
    }

    /// Any thread: every view must draw again, even an unchanged frame.
    func forceRedrawAll() {
        for t in taps.withLock({ $0 }) {
            t.force.value = true
            mark(t)
        }
    }

    /// Any thread: these framebuffer rectangles changed; wakes the views that sample them.
    func contentChanged(rects: [naru_rect]) {
        for t in taps.withLock({ $0 }) {
            guard let r = t.region.withLock({ $0 }) else { mark(t); continue }
            if rects.contains(where: { Int($0.x) < r.maxX && r.x < Int($0.x) + Int($0.w)
                                       && Int($0.y) < r.maxY && r.y < Int($0.y) + Int($0.h) }) {
                mark(t)
            }
        }
    }

    private func mark(_ t: Tap) {
        t.dirty.value = true
        // Order matters: `dirty` is set before `paused` is read, and the main thread
        // sets `paused` before it re-reads `dirty`, so a frame can never be stranded.
        if let arrival = t.arrival, !t.arrivalPending.exchange(true) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    t.arrivalPending.value = false
                    arrival()
                }
            }
        }
        if t.paused.value, !t.wakePending.exchange(true) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    t.wakePending.value = false
                    t.wake()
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
