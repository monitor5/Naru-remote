// MetalRenderer, protocol thread: upload (wait, defer, copy, publish, promote) (architecture.md §4.2).
// The renderer mutex is taken and released exactly where it was before the split.
import CoreVideo
import Foundation
import Metal
import NaruCore
import QuartzCore

extension MetalRenderer {
    public func uploadWaitStats() -> (waits: UInt64, waitMs: Double, deferred: UInt64, inFlightWrites: UInt64) {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        return (uploadWaits, Double(uploadWaitNanos) / 1e6, uploadDeferred, uploadInFlightWrites)
    }

    /// Copies `rects` (already clipped to the slot) from the session framebuffer. Large
    /// rectangles are copied by several threads (one core moves ~16 GB/s: a 4K frame would take
    /// ~2 ms on the protocol thread).
    static func copy(_ rects: [DirtyRect], from base: UnsafePointer<UInt8>, stride: Int,
                             into slot: Slot) {
        let dstBase = slot.base, dstStride = slot.bytesPerRow
        for r in rects {
            let x = Int(r.x), y = Int(r.y), w = Int(r.w), h = Int(r.h)
            let bytes = w * 4
            let rows = { (from: Int, to: Int) in
                var src = base + (y + from) * stride + x * 4
                var dst = dstBase + (y + from) * dstStride + x * 4
                for _ in from..<to {
                    memcpy(dst, src, bytes)
                    src += stride
                    dst += dstStride
                }
            }
            let parts = min(8, max(1, bytes * h / (1 << 20)))
            if parts == 1 {
                rows(0, h)
            } else {
                DispatchQueue.concurrentPerform(iterations: parts) { i in
                    rows(h * i / parts, h * (i + 1) / parts)
                }
            }
        }
    }

    /// Copies the changed rectangles of the session framebuffer into the desktop's back buffers
    /// and publishes them. `base` only needs to be valid for the duration of the call.
    /// `hdr`: where the HDR plane is copied from while a view presents HDR (the session; nil, or
    /// no HDR view: nothing happens beyond the SDR path).
    public func upload(token: UInt64, base: UnsafePointer<UInt8>, stride: Int,
                rects: UnsafePointer<DirtyRect>, count: Int, hdr hdrSource: HDRPlaneSource? = nil) {
        let traceStages = Self.traceUploadStages
        let uploadStart = traceStages ? CACurrentMediaTime() : 0
        pthread_mutex_lock(mutex)
        guard token != 0, token == generation, let target = pending ?? desktop else {
            pthread_mutex_unlock(mutex)
            return
        }
        pthread_mutex_unlock(mutex)
        target.writeLock.lock()
        defer { target.writeLock.unlock() }
        pthread_mutex_lock(mutex)
        let wantPlane = !hdrViews.isEmpty && hdrSource != nil
        let toPending = target === pending
        let wasShown = target.hasContent
        let backIndex = 1 - target.front

        if target.regions.contains(where: { $0.slots[backIndex].inFlight > 0 }) {
            // The GPU still samples a back buffer for an earlier frame (it fell more than a
            // frame behind); give it a moment, but never more than `inFlightWaitNanos` in total
            // (the protocol thread must not stall).
            let start = DispatchTime.now().uptimeNanoseconds
            let deadline = start + UInt64(Self.inFlightWaitNanos)
            while target.regions.contains(where: { $0.slots[backIndex].inFlight > 0 }) {
                let now = DispatchTime.now().uptimeNanoseconds
                if now >= deadline { break }
                var timeout = timespec(tv_sec: 0, tv_nsec: Int(deadline - now))
                if pthread_cond_timedwait_relative_np(cond, mutex, &timeout) != 0 { break }
            }
            uploadWaits += 1
            uploadWaitNanos += DispatchTime.now().uptimeNanoseconds - start
        }
        if target.regions.contains(where: { $0.slots[backIndex].inFlight > 0 }) {
            // Still held after the bounded wait: do not touch it. Keep this frame's rectangles
            // for the next upload (it copies them from the framebuffer, which by then holds
            // this content or newer) and publish nothing now — a skipped frame, never a torn one.
            uploadDeferred += 1
            for i in 0..<count { target.deferred.append(rects[i]) }
            if target.deferred.count > Self.maxStaleRects {
                let box = Self.boundingBox(target.deferred)
                target.deferred = [box]
            }
            pthread_mutex_unlock(mutex)
            return
        }
        // Rectangles deferred by earlier uploads go out with this one.
        let deferred = target.deferred
        target.deferred.removeAll(keepingCapacity: true)

        // Clip this frame's rectangles to the desktop.
        var changed: [DirtyRect] = []
        changed.reserveCapacity(count + deferred.count)
        var pixels = 0
        let tw = target.width, th = target.height
        for i in 0..<(count + deferred.count) {
            let r = i < count ? rects[i] : deferred[i - count]
            var x = Int(r.x), y = Int(r.y), w = Int(r.w), h = Int(r.h)
            if x < 0 { w += x; x = 0 }
            if y < 0 { h += y; y = 0 }
            if x + w > tw { w = tw - x }
            if y + h > th { h = th - y }
            if w <= 0 || h <= 0 { continue }
            changed.append(DirtyRect(x: Int32(x), y: Int32(y), w: Int32(w), h: Int32(h)))
            pixels += w * h
        }
        // Per region: this frame's rectangles in region coordinates, and what the back buffer
        // is missing (everything published since it was last current).
        var local: [[DirtyRect]] = []
        var refresh: [[DirtyRect]] = []
        for region in target.regions {
            let rr = region.rect
            var mine: [DirtyRect] = []
            if target.isPlain {
                mine = changed
            } else {
                for c in changed {
                    let x0 = max(Int(c.x), rr.x), y0 = max(Int(c.y), rr.y)
                    let x1 = min(Int(c.x) + Int(c.w), rr.maxX), y1 = min(Int(c.y) + Int(c.h), rr.maxY)
                    if x1 > x0, y1 > y0 {
                        mine.append(DirtyRect(x: Int32(x0 - rr.x), y: Int32(y0 - rr.y), w: Int32(x1 - x0), h: Int32(y1 - y0)))
                    }
                }
            }
            let back = region.slots[backIndex]
            local.append(mine)
            let behind = Self.catchUp(back.staleAll ? [Self.fullRect(region)] : back.stale, coveredBy: mine)
            // …and this frame's rectangles that a remaining catch-up rectangle already copies
            // (a whole-buffer refresh, or a bounding box): copied once, not twice.
            refresh.append(behind + Self.catchUp(mine, coveredBy: behind))
        }
        // Ownership check (a draw only ever samples the front buffer, so once this holds the
        // back buffer stays ours until it is published below).
        if target.regions.contains(where: { $0.slots[backIndex].inFlight > 0 }) { uploadInFlightWrites += 1 }
        pthread_mutex_unlock(mutex)
        let copyStart = traceStages ? CACurrentMediaTime() : 0

        for (k, region) in target.regions.enumerated() where !refresh[k].isEmpty {
            Self.copy(refresh[k], from: base + region.rect.y * stride + region.rect.x * 4, stride: stride,
                      into: region.slots[backIndex])
        }
        // HDR plane next to the frame it belongs to (same back buffer, same publish)
        var planeCopy: PlaneCopy?
        if wantPlane, let src = hdrSource { planeCopy = copyHDRPlane(target, backIndex: backIndex, source: src) }

        pthread_mutex_lock(mutex)
        if wantPlane || target.hdrPlaneKey != nil { applyPlaneCopyLocked(planeCopy, to: target, backIndex: backIndex) }
        sequence &+= 1
        let arrival = CACurrentMediaTime()
        for (k, region) in target.regions.enumerated() {
            let back = region.slots[backIndex]
            back.stale.removeAll(keepingCapacity: true)
            back.staleAll = false
            let front = region.slots[target.front]
            if !front.staleAll {
                front.stale.append(contentsOf: local[k])
                if front.stale.count > Self.maxStaleRects {
                    // Their bounding box (a superset: copying more is always correct), not the
                    // whole buffer — a video in a window arrives as hundreds of tiles per frame,
                    // and the next frame's tiles usually cover the box again (`catchUp`).
                    let box = Self.boundingBox(front.stale)
                    front.stale.removeAll(keepingCapacity: true)
                    front.stale.append(box)
                }
            }
            back.dirtyRects = local[k]
            back.arrival = arrival
            back.uploadStart = uploadStart
            back.copyStart = copyStart
            back.sequence = sequence
        }
        target.front = backIndex
        target.hasPrevious = true
        target.hasContent = true

        var promoted = false
        if toPending {
            Self.notePainted(changed, targets: target.paintTargets, painted: &target.painted, covered: &target.covered)
            // Every monitor (or the whole desktop) mostly arrived, or it has been long enough
            // since something arrived: show it.
            let complete = Self.mostlyPainted(targets: target.paintTargets, covered: target.covered)
            if complete || (target.covered.contains { $0 > 0 } && CACurrentMediaTime() - pendingSince > Self.pendingMaxAge) {
                promotePendingLocked()
                promoted = true
            }
        }
        // Only frames of the desktop that is shown feed the interpolator (a plain desktop: the
        // interpolator is off while several monitors are shown).
        let interp = target === desktop && target.isPlain ? interpolator : nil
        let shownKeys = Set(target.map.keys)
        pthread_mutex_unlock(mutex)

        if let interp, !changed.isEmpty {
            let back = target.regions[0].slots[backIndex]
            // `back` is now the published frame; the next upload writes the other buffer, and
            // writers of this desktop are serialised by `writeLock` (still held), so it is stable.
            // A CPU dirty-rect copy into the interpolator's history (same cost as `copy` above).
            let seq = interp.ingest(base: UnsafeRawPointer(back.base), stride: back.bytesPerRow,
                                    dirty: changed.map(InterpRect.init), time: back.arrival)
            if seq != 0, let hook = interpolatorFeedHook {
                hook(seq, UnsafePointer(back.base), back.bytesPerRow, tw, th, changed)
            }
        }

        stats.noteRemoteUpdate(pixels: pixels)
        if promoted {
            signal.forceRedrawAll()
            notifyShown(shownKeys)
        } else if toPending {
            signal.contentChanged()          // keeps the links ticking for the age promotion
        } else {
            if !wasShown { notifyShown(shownKeys) }
            signal.contentChanged(rects: changed)
        }
    }

    /// How long a resized desktop that is partly painted (< 90 % of a monitor) may stay hidden
    /// behind the previous frame. One that has received nothing is never shown (no bright /
    /// black flash on reconnect or resize).
    static let pendingMaxAge: CFTimeInterval = 1.0

    func promotePendingLocked() {
        guard let fresh = pending else { return }
        desktop = fresh
        pending = nil
        // The interpolator follows the size that is shown, never the one still being filled.
        if fresh.isPlain {
            interpolator?.configure(width: fresh.width, height: fresh.height, pixelFormat: Self.desktopPixelFormat)
        }
    }

    /// True while a resized desktop is waiting to be shown (the view keeps ticking so
    /// the swap is not missed when the server stays quiet).
    public func hasPendingDesktop() -> Bool {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        // Only a desktop that already has content can still be promoted by age; one that has
        // none waits for an upload (which wakes the link itself), so nothing spins meanwhile.
        return pending?.covered.contains { $0 > 0 } ?? false
    }
}
