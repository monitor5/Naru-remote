import CoreVideo
import Foundation
import NaruCore
import XCTest
@testable import NaruRender

// Deferred uploads (architecture.md §6, latent bug 6): when the GPU still samples the back buffer
// after the upload's bounded wait, the upload is deferred (never written while in flight). If the
// server then goes static, the deferred frame must still reach the screen without another upload.
// Headless: a real MetalRenderer, no window; a "draw" is simulated by marking the shown buffer in
// flight and releasing it through the same path as a command buffer's completion handler.
final class DeferredUploadTests: XCTestCase {
    private let w = 320, h = 200
    private var stride: Int { w * 4 }
    private var fb: UnsafeMutablePointer<UInt8>!
    private var renderer: MetalRenderer!
    private var token: UInt64 = 0
    private var savedFlag = true

    override func setUpWithError() throws {
        guard let r = MetalRenderer() else { throw XCTSkip("no Metal device") }
        renderer = r
        savedFlag = MetalRenderer.deferFlush
        fb = .allocate(capacity: stride * h)
        fb.initialize(repeating: 0, count: stride * h)
        token = r.setFramebuffer(owner: r.beginOwner(), pixels: fb, width: w, height: h, stride: stride)
        XCTAssertNotEqual(token, 0)
    }

    override func tearDown() {
        MetalRenderer.deferFlush = savedFlag
        renderer = nil
        fb?.deallocate()
        fb = nil
    }

    /// Paints `rect` of the framebuffer with a pattern derived from `value`, then uploads it.
    private func frame(_ value: UInt8, _ rects: [DirtyRect]) {
        for q in rects {
            for y in Int(q.y)..<Int(q.y + q.h) {
                let row = fb + y * stride
                for x in Int(q.x)..<Int(q.x + q.w) {
                    row[x * 4] = value; row[x * 4 + 1] = UInt8(truncatingIfNeeded: x &+ Int(value))
                    row[x * 4 + 2] = UInt8(truncatingIfNeeded: y); row[x * 4 + 3] = 255
                }
            }
        }
        rects.withUnsafeBufferPointer {
            renderer.upload(token: token, base: fb, stride: stride, rects: $0.baseAddress!, count: rects.count)
        }
    }

    /// What a draw holds: the shown buffer of region `region`, marked in flight under the mutex.
    private func holdShown(region: Int = 0) -> MetalRenderer.Slot {
        pthread_mutex_lock(renderer.mutex)
        let d = renderer.desktop!
        let slot = d.regions[region].slots[d.front]
        slot.inFlight += 1
        pthread_mutex_unlock(renderer.mutex)
        return slot
    }

    /// Differing pixels between the shown buffers (every region's front buffer) and the framebuffer.
    private func shownDiff() -> Int {
        pthread_mutex_lock(renderer.mutex)
        guard let d = renderer.desktop else { pthread_mutex_unlock(renderer.mutex); return -1 }
        let shown = d.regions.map { ($0.rect, $0.slots[d.front]) }
        pthread_mutex_unlock(renderer.mutex)
        var bad = 0
        for (rr, slot) in shown {
            for y in 0..<rr.height {
                let a = slot.base + y * slot.bytesPerRow, b = fb + (rr.y + y) * stride + rr.x * 4
                if memcmp(a, b, rr.width * 4) != 0 {
                    for x in 0..<rr.width where memcmp(a + 4 * x, b + 4 * x, 4) != 0 { bad += 1 }
                }
            }
        }
        return bad
    }

    /// Waits up to `timeout` for the shown buffer to equal the framebuffer; returns the last diff.
    private func waitShown(_ timeout: Double = 1.0) -> Int {
        let end = Date().addingTimeInterval(timeout)
        var d = shownDiff()
        while d != 0, Date() < end { usleep(2_000); d = shownDiff() }
        return d
    }

    private let a = DirtyRect(x: 0, y: 0, w: 320, h: 200)
    private let b = DirtyRect(x: 10, y: 20, w: 100, h: 50)
    private let c = DirtyRect(x: 200, y: 120, w: 64, h: 64)

    /// Frames A, B (shown buffer of A held by a draw), C → C is deferred; the server goes static;
    /// the GPU releases A's buffer → C must be shown without another upload.
    func testDeferredFrameIsShownWhenServerGoesStatic() {
        frame(1, [a])
        let held = holdShown()
        frame(2, [b])                 // writes the other buffer, publishes it
        frame(3, [c])                 // the back buffer is A's, still held: deferred
        XCTAssertEqual(renderer.uploadWaitStats().deferred, 1)
        XCTAssertNotEqual(shownDiff(), 0, "C is not shown yet")
        renderer.releaseInFlight(held)
        XCTAssertEqual(waitShown(), 0, "deferred frame shown once the buffer is free")
        XCTAssertEqual(renderer.uploadWaitStats().inFlightWrites, 0)
    }

    /// Two uploads deferred in a row: the newest content is what reaches the screen.
    func testSeveralDeferredUploadsShowTheNewest() {
        frame(1, [a])
        let held = holdShown()
        frame(2, [b])
        frame(3, [c])
        frame(4, [b, DirtyRect(x: 150, y: 0, w: 20, h: 200)])
        XCTAssertEqual(renderer.uploadWaitStats().deferred, 2)
        renderer.releaseInFlight(held)
        XCTAssertEqual(waitShown(), 0)
        XCTAssertEqual(renderer.uploadWaitStats().inFlightWrites, 0)
        // and the alternate buffer stays consistent: further frames are exact
        frame(5, [c])
        XCTAssertEqual(shownDiff(), 0)
        frame(6, [b])
        XCTAssertEqual(shownDiff(), 0)
    }

    /// A normal upload after the deferral (buffer freed first) carries the deferred rectangles;
    /// a flush that runs after it must not bring back older content.
    func testUploadAfterDeferralStaysExact() {
        frame(1, [a])
        let held = holdShown()
        frame(2, [b])
        frame(3, [c])
        renderer.releaseInFlight(held)
        frame(4, [DirtyRect(x: 0, y: 150, w: 320, h: 10)])
        XCTAssertEqual(shownDiff(), 0)
        usleep(50_000)                // any flush still queued has run
        XCTAssertEqual(shownDiff(), 0)
        frame(5, [b])
        XCTAssertEqual(shownDiff(), 0)
        XCTAssertEqual(renderer.uploadWaitStats().inFlightWrites, 0)
    }

    /// The flush never writes a buffer that is (again) in flight: while held, nothing changes.
    func testNoFlushWhileStillHeld() {
        frame(1, [a])
        let held = holdShown()
        frame(2, [b])
        let held2 = holdShown()       // B's buffer is drawn too
        frame(3, [c])                 // deferred (A's buffer held)
        usleep(30_000)
        XCTAssertNotEqual(shownDiff(), 0)
        renderer.releaseInFlight(held2)   // B's buffer is the shown one: no change for the back buffer
        usleep(30_000)
        XCTAssertNotEqual(shownDiff(), 0, "A's buffer is still held: no write")
        renderer.releaseInFlight(held)
        XCTAssertEqual(waitShown(), 0)
        XCTAssertEqual(renderer.uploadWaitStats().inFlightWrites, 0)
    }

    /// Per-monitor textures (two regions): the flush catches up and writes each region, and
    /// waits until every region's back buffer is free.
    func testDeferredFlushWithPerMonitorRegions() throws {
        let saved = MetalRenderer.forcePerMonitorTextures
        defer { MetalRenderer.forcePerMonitorTextures = saved }
        MetalRenderer.forcePerMonitorTextures = true
        guard let r = MetalRenderer() else { throw XCTSkip("no Metal device") }
        renderer = r
        let owner = r.beginOwner()
        r.planMonitors([1: PixelRect(x: 0, y: 0, width: w / 2, height: h), 2: PixelRect(x: w / 2, y: 0, width: w / 2, height: h)],
                       primaryKey: 1)
        token = r.setFramebuffer(owner: owner, pixels: fb, width: w, height: h, stride: stride)
        XCTAssertEqual(r.desktop?.regions.count, 2)
        frame(1, [a])
        let held0 = holdShown(region: 0), held1 = holdShown(region: 1)
        frame(2, [b])
        frame(3, [DirtyRect(x: 100, y: 60, w: 140, h: 80)])     // spans both monitors: deferred
        XCTAssertEqual(r.uploadWaitStats().deferred, 1)
        renderer.releaseInFlight(held0)
        usleep(30_000)
        XCTAssertNotEqual(shownDiff(), 0, "region 1's back buffer is still held")
        renderer.releaseInFlight(held1)
        XCTAssertEqual(waitShown(), 0)
        frame(4, [c, b])
        XCTAssertEqual(shownDiff(), 0)
        XCTAssertEqual(r.uploadWaitStats().inFlightWrites, 0)
    }

    /// NARU_DEFER_FLUSH=0: the old behaviour (the deferred frame waits for the next upload).
    func testSwitchOffRestoresOldBehaviour() {
        MetalRenderer.deferFlush = false
        frame(1, [a])
        let held = holdShown()
        frame(2, [b])
        frame(3, [c])
        renderer.releaseInFlight(held)
        usleep(50_000)
        XCTAssertNotEqual(shownDiff(), 0, "old behaviour: stale until the next upload")
        frame(4, [b])
        XCTAssertEqual(shownDiff(), 0, "the next upload carries the deferred rectangles")
    }
}
