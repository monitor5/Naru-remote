// MetalRenderer: HDR presentation and the HDR plane copy (hdr.md §3.3; architecture.md §4.2).
import CoreVideo
import Foundation
import Metal
import NaruCore
import QuartzCore

extension MetalRenderer {
    // MARK: - HDR presentation (main thread; hdr.md §3.3)

    /// View `id` presents HDR (its layer is `.rgb10a2Unorm` + PQ) or not. Returns whether any
    /// view of this renderer does (the session then asks the engine for the HDR plane). The first
    /// HDR view turns interpolation off and makes uploads copy the plane; the last one leaving
    /// frees the plane textures.
    @discardableResult
    public func setHDRView(_ id: Int, _ on: Bool) -> Bool {
        pthread_mutex_lock(mutex)
        let before = !hdrViews.isEmpty
        if on { hdrViews.insert(id) } else { hdrViews.remove(id) }
        let after = !hdrViews.isEmpty
        let desktops = [desktop, pending].compactMap { $0 }
        pthread_mutex_unlock(mutex)
        guard before != after else { return after }
        if !after {
            // zero cost again: drop every plane copy (a writer holds `writeLock` while it copies)
            for d in desktops {
                d.writeLock.lock()
                pthread_mutex_lock(mutex)
                Self.dropPlanesLocked(d)
                pthread_mutex_unlock(mutex)
                d.writeLock.unlock()
            }
        }
        updateInterpolator()
        signal.forceRedrawAll()
        return after
    }

    public var hdrPresentationActive: Bool {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        return !hdrViews.isEmpty
    }

    static func dropPlanesLocked(_ d: Desktop) {
        d.hdrPlaneKey = nil
        for r in d.regions {
            for s in r.slots {
                s.hdrPlane = nil
                s.hdrValid = false
                s.hdrStaleAll = true
                s.hdrStale.removeAll()
            }
        }
    }

    /// Tests: plane textures alive (0 whenever no view presents HDR).
    func hdrPlaneTextureCountForTest() -> Int {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        return [desktop, pending].compactMap { $0 }.reduce(0) { n, d in
            n + d.regions.reduce(0) { $0 + $1.slots.filter { $0.hdrPlane != nil }.count }
        }
    }

    /// Tests / HUD: whether the frame on screen has a valid plane copy (HDR texels can show).
    func hdrPlaneShownForTest() -> Bool {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        guard let d = desktop else { return false }
        return d.regions.allSatisfy { $0.slots[d.front].hdrValid && $0.slots[d.front].hdrPlane != nil }
    }


    /// What `copyHDRPlane` did (applied to the slots under the mutex).
    struct PlaneCopy {
        /// The engine plane copied from (nil: there is none).
        var key: (base: UnsafeRawPointer, width: UInt32, height: UInt32)?
        var sizeMismatch = false
        /// Per region: the plane's dirty rectangle in region coordinates (for the other buffer).
        var dirtyLocal: [[DirtyRect]] = []
        /// Plane textures allocated for the back buffers (region index -> texture).
        var newTextures: [Int: MTLTexture] = [:]
    }

    func makePlaneTexture(width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg32Uint, width: width, height: height,
                                                            mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        let t = device.makeTexture(descriptor: desc)
        t?.label = "naru.hdrplane \(width)x\(height)"
        return t
    }

    static func sameKey(_ a: (base: UnsafeRawPointer, width: UInt32, height: UInt32)?,
                                _ b: (base: UnsafeRawPointer, width: UInt32, height: UInt32)?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.base == b.base && a.width == b.width && a.height == b.height
    }

    /// Protocol thread, `d.writeLock` held, renderer mutex not held: copies what changed in the
    /// engine's HDR plane (hdr.md §3.2) into the back buffers' plane textures — the plane's dirty
    /// rectangle plus what the back buffer missed since it was last current, or all of it after a
    /// new plane / a new texture. The plane is locked for the copies only.
    func copyHDRPlane(_ d: Desktop, backIndex: Int, source: HDRPlaneSource) -> PlaneCopy {
        var out = PlaneCopy()
        guard let p = source.lockPlane() else { return out }
        defer { source.unlockPlane() }
        guard let texels = p.texels else { return out }
        let key = (base: UnsafeRawPointer(texels), width: p.width, height: p.height)
        out.key = key
        guard Int(p.width) == d.width, Int(p.height) == d.height else {
            out.sizeMismatch = true      // a resize racing the plane: copy again once they agree
            return out
        }
        let same = Self.sameKey(d.hdrPlaneKey, key)
        let stride = Int(p.stride)
        for (k, region) in d.regions.enumerated() {
            let rr = region.rect
            var local: [DirtyRect] = []
            if p.dirty.w > 0, p.dirty.h > 0 {
                let x0 = max(Int(p.dirty.x), rr.x), y0 = max(Int(p.dirty.y), rr.y)
                let x1 = min(Int(p.dirty.x) + Int(p.dirty.w), rr.maxX), y1 = min(Int(p.dirty.y) + Int(p.dirty.h), rr.maxY)
                if x1 > x0, y1 > y0 {
                    local.append(DirtyRect(x: Int32(x0 - rr.x), y: Int32(y0 - rr.y), w: Int32(x1 - x0), h: Int32(y1 - y0)))
                }
            }
            out.dirtyLocal.append(local)
            let back = region.slots[backIndex]
            var texture = back.hdrPlane
            if texture == nil {
                texture = makePlaneTexture(width: rr.width, height: rr.height)
                if let t = texture { out.newTextures[k] = t }
            }
            guard let tex = texture else { continue }
            let full = !same || back.hdrStaleAll || back.hdrPlane == nil
            for r in full ? [Self.fullRect(region)] : back.hdrStale + local {
                tex.replace(region: MTLRegionMake2D(Int(r.x), Int(r.y), Int(r.w), Int(r.h)), mipmapLevel: 0,
                            withBytes: texels + ((rr.y + Int(r.y)) * stride + 2 * (rr.x + Int(r.x))),
                            bytesPerRow: stride * 4)
            }
        }
        return out
    }

    /// Mutex held: the bookkeeping of a plane copy (after the back buffer was written).
    func applyPlaneCopyLocked(_ pc: PlaneCopy?, to d: Desktop, backIndex: Int) {
        guard !hdrViews.isEmpty else {
            if d.hdrPlaneKey != nil || d.regions.contains(where: { $0.slots.contains { $0.hdrPlane != nil } }) {
                Self.dropPlanesLocked(d)      // presentation ended while this upload copied
            }
            return
        }
        func invalidateAll() {
            for r in d.regions { for s in r.slots { s.hdrValid = false; s.hdrStaleAll = true; s.hdrStale.removeAll() } }
        }
        guard let pc, let key = pc.key, !pc.sizeMismatch else {
            // no plane (none produced, freed) or a size race: every copy is stale; draws show SDR
            if d.hdrPlaneKey != nil || pc?.sizeMismatch == true { invalidateAll() }
            d.hdrPlaneKey = nil
            return
        }
        if !Self.sameKey(d.hdrPlaneKey, key) { invalidateAll() }
        d.hdrPlaneKey = key
        for (k, region) in d.regions.enumerated() {
            let back = region.slots[backIndex]
            if let t = pc.newTextures[k] { back.hdrPlane = t }
            guard back.hdrPlane != nil else { continue }
            back.hdrStale.removeAll(keepingCapacity: true)
            back.hdrStaleAll = false
            back.hdrValid = true
            let other = region.slots[1 - backIndex]
            if !other.hdrStaleAll, k < pc.dirtyLocal.count {
                other.hdrStale.append(contentsOf: pc.dirtyLocal[k])
                if other.hdrStale.count > Self.maxStaleRects {
                    other.hdrStale.removeAll()
                    other.hdrStaleAll = true
                }
            }
        }
    }
}
