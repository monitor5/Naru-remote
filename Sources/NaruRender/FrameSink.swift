import Foundation

/// A changed framebuffer rectangle (pixels). Same memory layout as the engine's `naru_rect`
/// (four `Int32`: x, y, w, h), so the engine's rectangle array is passed to the renderer by
/// rebinding the pointer, without a copy (the session layer asserts the layout).
public struct DirtyRect: Sendable {
    public var x: Int32
    public var y: Int32
    public var w: Int32
    public var h: Int32

    @inlinable public init(x: Int32, y: Int32, w: Int32, h: Int32) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }
}

/// The engine's HDR plane while it is locked (hdr.md §3.2): desktop sized, `stride` 32-bit
/// words per row, two words per pixel (`.rg32Uint`). `texels` is valid until `unlockPlane()`.
public struct HDRPlaneView {
    public var texels: UnsafePointer<UInt32>?
    public var width: UInt32
    public var height: UInt32
    public var stride: UInt32
    /// Union of the areas written since the last lock (the lock clears it).
    public var dirty: DirtyRect

    public init(texels: UnsafePointer<UInt32>?, width: UInt32, height: UInt32, stride: UInt32, dirty: DirtyRect) {
        self.texels = texels
        self.width = width
        self.height = height
        self.stride = stride
        self.dirty = dirty
    }
}

/// Where the renderer copies the HDR plane from (the session: it wraps the engine's
/// lock / unlock of the plane). Called on the protocol thread, inside `upload`.
public protocol HDRPlaneSource: AnyObject {
    /// Locks the plane and clears its dirty rectangle; nil (not locked) when there is no plane.
    func lockPlane() -> HDRPlaneView?
    /// Releases a lock taken by a successful `lockPlane()`.
    func unlockPlane()
}

/// What a session feeds decoded frames into (the renderer).
public protocol FrameSink: AnyObject, Sendable {
    /// Main thread: a new session is about to feed the sink; returns its owner id.
    func beginOwner() -> UInt64
    /// Protocol thread: the remote desktop was (re)allocated. Returns the token later uploads
    /// must present (0: `owner` is no longer current).
    func setFramebuffer(owner: UInt64, pixels: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int) -> UInt64
    /// Protocol thread: `rects` of the framebuffer at `base` changed. `hdr`: where the HDR plane
    /// is copied from while a view presents HDR (nil: SDR only).
    func upload(token: UInt64, base: UnsafePointer<UInt8>, stride: Int, rects: UnsafePointer<DirtyRect>, count: Int,
                hdr: HDRPlaneSource?)
}
