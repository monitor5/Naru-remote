// MetalRenderer: the desktop buffers (slots, regions, desktops, planned layouts), their allocation
// and setFramebuffer (architecture.md §4.2). Frame pool work goes here.
import CoreVideo
import Foundation
import Metal
import NaruCore
import QuartzCore

extension MetalRenderer {
    /// One of the two buffers of a region.
    final class Slot {
        let pixelBuffer: CVPixelBuffer
        let texture: MTLTexture
        let base: UnsafeMutablePointer<UInt8>
        let bytesPerRow: Int
        /// Areas changed since this buffer was last current (to refresh before it is reused),
        /// in the region's own coordinates.
        var stale: [DirtyRect] = []
        var staleAll = false
        var inFlight = 0
        var dirtyRects: [DirtyRect] = []
        var arrival: CFTimeInterval = 0
        /// Diagnostics (`traceUploadStages`): upload entry / copy start of the frame it holds.
        var uploadStart: CFTimeInterval = 0
        var copyStart: CFTimeInterval = 0
        var sequence: UInt64 = 0
        // HDR presentation (hdr.md §3.3): this buffer's copy of the engine's HDR plane
        // (`.rg32Uint`, the region's size), allocated only while some view presents HDR.
        /// Plane areas changed since this buffer's plane copy was last refreshed.
        var hdrStale: [DirtyRect] = []
        var hdrStaleAll = true
        /// The texture holds the current plane (else the draw uses the zero plane: all SDR).
        var hdrValid = false
        var hdrPlane: MTLTexture?
        init(pixelBuffer: CVPixelBuffer, texture: MTLTexture, base: UnsafeMutablePointer<UInt8>, bytesPerRow: Int) {
            self.pixelBuffer = pixelBuffer
            self.texture = texture
            self.base = base
            self.bytesPerRow = bytesPerRow
        }
        deinit { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
    }

    /// A part of the desktop kept in its own pair of buffers: the whole desktop (single window,
    /// and multi-monitor desktops that fit one texture), or one remote monitor.
    final class Region {
        /// Framebuffer coordinates.
        let rect: PixelRect
        let slots: [Slot]
        init(rect: PixelRect, slots: [Slot]) {
            self.rect = rect
            self.slots = slots
        }
    }

    /// The buffers of one desktop size. With one region this is the plain single-texture
    /// desktop of the single-window path, unchanged.
    final class Desktop {
        let width: Int
        let height: Int
        /// Primary monitor first when split per monitor.
        let regions: [Region]
        var front = 0
        var hasPrevious = false
        /// The server painted into it at least once. A freshly allocated gdi buffer is undefined
        /// (it was bright before the facade zero-filled it): it is never presented.
        var hasContent = false
        /// Monitor key -> framebuffer rectangle (multi-monitor); empty for a plain desktop.
        var map: [Int: PixelRect]
        /// While pending: pixels painted per area that must be painted before it is shown (the
        /// monitors, or the whole desktop) — dead area between monitors is never painted.
        var paintTargets: [PixelRect]
        /// Painted pixels per paint target: the area of `painted` (`NARU_REGION_V2=0`: summed areas).
        var covered: [Int]
        var painted: [RectSet]
        /// Serialises writers of this desktop's back buffer (one protocol thread in practice;
        /// an old session still closing is turned away by the token before it gets here).
        let writeLock = NSLock()
        /// Rectangles of uploads that were not written because the GPU still held the back
        /// buffer (never write a buffer in flight); the next upload copies them too.
        var deferred: [DirtyRect] = []
        /// `deferFlush`: the framebuffer pixels of `deferred` (clipped, framebuffer coordinates,
        /// packed rect after rect, 4 bytes per pixel) as of the last deferred upload, so they can
        /// be published once the GPU frees the back buffer without waiting for another upload.
        /// Written and read only under `writeLock`; empty: nothing staged.
        var staged: [DirtyRect] = []
        var stage: UnsafeMutableRawPointer?
        var stageCapacity = 0
        /// The engine HDR plane the slots' plane copies were made from (base address and size;
        /// nil: none). Another plane (freed / reallocated) makes every copy stale.
        var hdrPlaneKey: (base: UnsafeRawPointer, width: UInt32, height: UInt32)?
        init(width: Int, height: Int, regions: [Region], map: [Int: PixelRect]) {
            self.width = width
            self.height = height
            self.regions = regions
            self.map = map
            paintTargets = map.isEmpty ? [PixelRect(x: 0, y: 0, width: width, height: height)]
                                       : Array(Set(map.values)).sorted { ($0.y, $0.x) < ($1.y, $1.x) }
            covered = Array(repeating: 0, count: paintTargets.count)
            painted = Array(repeating: RectSet(), count: paintTargets.count)
        }
        deinit { stage?.deallocate() }
        /// Copies `rects` of the framebuffer into the stage (under `writeLock`).
        func stageCopy(_ rects: [DirtyRect], from base: UnsafePointer<UInt8>, stride: Int) {
            let bytes = rects.reduce(0) { $0 + Int($1.w) * Int($1.h) * 4 }
            if bytes > stageCapacity {
                stage?.deallocate()
                stage = .allocate(byteCount: bytes, alignment: 64)
                stageCapacity = bytes
            }
            guard let stage else { return }
            var off = 0
            for r in rects {
                let rowBytes = Int(r.w) * 4
                var src = base + Int(r.y) * stride + Int(r.x) * 4
                for _ in 0..<Int(r.h) {
                    memcpy(stage + off, src, rowBytes)
                    src += stride
                    off += rowBytes
                }
            }
            staged = rects
        }
        /// Drops what was staged (the next upload copies newer content from the framebuffer).
        func unstage() {
            staged.removeAll()
            stage?.deallocate()
            stage = nil
            stageCapacity = 0
        }
        var isPlain: Bool { regions.count == 1 && regions[0].rect == PixelRect(x: 0, y: 0, width: width, height: height) }
        func region(containing r: PixelRect) -> Region? {
            regions.first { $0.rect.x <= r.x && $0.rect.y <= r.y && $0.rect.maxX >= r.maxX && $0.rect.maxY >= r.maxY }
        }
    }

    /// One planned multi-monitor layout: key -> rectangle in remote desktop coordinates
    /// (primary at (0,0)). Matched against the desktop the server allocates.
    struct Plan: Equatable {
        var rects: [Int: PixelRect]
        var primaryKey: Int?
        var bounds: PixelRect {
            let v = Array(rects.values)
            let x0 = v.map(\.x).min() ?? 0, y0 = v.map(\.y).min() ?? 0
            return PixelRect(x: x0, y: y0, width: (v.map(\.maxX).max() ?? 0) - x0, height: (v.map(\.maxY).max() ?? 0) - y0)
        }
    }


    /// Main thread: a new session is about to feed the renderer. The current picture stays
    /// on screen until the new session delivers its desktop.
    public func beginOwner() -> UInt64 {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        owner &+= 1
        generation &+= 1
        return owner
    }

    // MARK: - protocol thread

    func makeSlot(width: Int, height: Int) -> Slot? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var pb: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, Self.desktopCVFormat,
                                  attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let pixelBuffer = pb,
              let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Self.desktopPixelFormat, width: width, height: height, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc, iosurface: surface, plane: 0) else { return nil }
        texture.label = "naru.desktop \(width)x\(height)"
        // Locked for CPU access for the slot's whole life (unlocked in deinit): the protocol
        // thread writes it, Metal reads it through the IOSurface.
        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess,
              let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        return Slot(pixelBuffer: pixelBuffer, texture: texture,
                    base: base.assumingMemoryBound(to: UInt8.self),
                    bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer))
    }

    static func fullRect(_ r: Region) -> DirtyRect {
        DirtyRect(x: 0, y: 0, w: Int32(r.rect.width), h: Int32(r.rect.height))
    }

    /// Largest texture side on Apple GPUs.
    static let maxTextureSide = 16384
    /// Tests: always split a multi-monitor desktop per monitor.
    nonisolated(unsafe) static var forcePerMonitorTextures = ProcessInfo.processInfo.environment["NARU_PER_MONITOR_TEXTURES"] == "1"

    /// The monitors of a planned layout whose bounding box is `width`×`height` (framebuffer
    /// coordinates), and whether to keep them as separate textures.
    func plannedMapLocked(width: Int, height: Int) -> (map: [Int: PixelRect], primary: Int?)? {
        for plan in plans.reversed() {
            let b = plan.bounds
            guard b.width == width, b.height == height else { continue }
            var map: [Int: PixelRect] = [:]
            for (k, r) in plan.rects { map[k] = PixelRect(x: r.x - b.x, y: r.y - b.y, width: r.width, height: r.height) }
            return (map, plan.primaryKey)
        }
        return nil
    }

    func makeDesktop(width: Int, height: Int, map: [Int: PixelRect], primary: Int?) -> Desktop? {
        var rects = [PixelRect(x: 0, y: 0, width: width, height: height)]
        if map.count > 1 {
            let monitors = Array(Set(map.values))
            let area = monitors.reduce(0) { $0 + $1.width * $1.height }
            let tooBig = width > Self.maxTextureSide || height > Self.maxTextureSide
            let deadArea = (width * height - area) * 4 > width * height
            if tooBig || deadArea || Self.forcePerMonitorTextures {
                let p = primary.flatMap { map[$0] }
                rects = monitors.sorted { a, b in
                    if a == p { return true }
                    if b == p { return false }
                    return (a.y, a.x) < (b.y, b.x)
                }
            }
        }
        var regions: [Region] = []
        for r in rects {
            guard let a = makeSlot(width: r.width, height: r.height),
                  let b = makeSlot(width: r.width, height: r.height) else { return nil }
            regions.append(Region(rect: r, slots: [a, b]))
        }
        return Desktop(width: width, height: height, regions: regions, map: map)
    }

    /// The remote desktop was (re)allocated. Returns a token that later `upload` calls
    /// must present; uploads from an older framebuffer (or an older session) are ignored.
    /// Returns 0 (never a valid token) when `owner` is no longer the current one.
    public func setFramebuffer(owner: UInt64, pixels: UnsafePointer<UInt8>, width: Int, height: Int,
                        stride: Int) -> UInt64 {
        pthread_mutex_lock(mutex)
        let current = owner == self.owner
        let planned = plannedMapLocked(width: width, height: height)
        pthread_mutex_unlock(mutex)
        guard current else { return 0 }

        var fresh: Desktop?
        if width > 0, height > 0, stride >= width * 4,
           let d = makeDesktop(width: width, height: height, map: planned?.map ?? [:], primary: planned?.primary) {
            // Defined content everywhere, even where the server never paints.
            for r in d.regions {
                Self.copy([Self.fullRect(r)], from: pixels + r.rect.y * stride + r.rect.x * 4, stride: stride,
                          into: r.slots[0])
                r.slots[1].staleAll = true
            }
            fresh = d
        }

        pthread_mutex_lock(mutex)
        guard owner == self.owner else {
            pthread_mutex_unlock(mutex)
            return 0
        }
        generation &+= 1
        let token = generation
        if desktop == nil {
            desktop = fresh
            pending = nil
            if let d = fresh, d.isPlain {
                interpolator?.configure(width: d.width, height: d.height, pixelFormat: Self.desktopPixelFormat)
            }
        } else {
            // Keep showing the previous frame (scaled) until the new desktop has content.
            pending = fresh
            pendingSince = CACurrentMediaTime()
        }
        dropStaleDeferredFlushLocked()
        pthread_mutex_unlock(mutex)

        stats.setRemoteSize(width: width, height: height)
        signal.forceRedrawAll()
        return token
    }
}
