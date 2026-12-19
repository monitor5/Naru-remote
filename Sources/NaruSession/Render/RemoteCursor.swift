import AppKit
import CoreGraphics

/// A remote cursor shape, converted once on the protocol thread. Immutable.
final class RemotePointer: @unchecked Sendable {
    /// Content hash (pixels + size + hotspot); identical shapes share one instance.
    let id: UInt64
    let image: CGImage
    let width: Int
    let height: Int
    let hotX: Int
    let hotY: Int

    init(id: UInt64, image: CGImage, width: Int, height: Int, hotX: Int, hotY: Int) {
        self.id = id
        self.image = image
        self.width = width
        self.height = height
        self.hotX = hotX
        self.hotY = hotY
    }

    /// FNV-1a over the pixel data and geometry.
    static func hash(bgra: UnsafePointer<UInt8>, width: Int, height: Int, hotX: Int, hotY: Int) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        let prime: UInt64 = 0x0000_0100_0000_01b3
        // Mix eight bytes per step; cursor data is tiny, but this keeps it negligible.
        let count = width * height * 4
        let words = count / 8
        let raw = UnsafeRawPointer(bgra)
        for i in 0..<words {
            h = (h ^ raw.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)) &* prime
        }
        for i in (words * 8)..<count {
            h = (h ^ UInt64(bgra[i])) &* prime
        }
        h = (h ^ UInt64(truncatingIfNeeded: width)) &* prime
        h = (h ^ UInt64(truncatingIfNeeded: height)) &* prime
        h = (h ^ UInt64(truncatingIfNeeded: hotX)) &* prime
        h = (h ^ UInt64(truncatingIfNeeded: hotY)) &* prime
        return h
    }

    /// Straight-alpha BGRA → premultiplied RGBA `CGImage`.
    static func make(id: UInt64, bgra: UnsafePointer<UInt8>, width: Int, height: Int,
                     hotX: Int, hotY: Int) -> RemotePointer? {
        guard width > 0, height > 0 else { return nil }
        let count = width * height * 4
        var rgba = Data(count: count)
        rgba.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            guard let dst = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var i = 0
            while i < count {
                let b = UInt32(bgra[i])
                let g = UInt32(bgra[i + 1])
                let r = UInt32(bgra[i + 2])
                let a = UInt32(bgra[i + 3])
                dst[i] = UInt8((r * a + 127) / 255)
                dst[i + 1] = UInt8((g * a + 127) / 255)
                dst[i + 2] = UInt8((b * a + 127) / 255)
                dst[i + 3] = UInt8(a)
                i += 4
            }
        }
        guard let provider = CGDataProvider(data: rgba as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(
                  width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: width * 4, space: space,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: true,
                  intent: .defaultIntent)
        else { return nil }
        return RemotePointer(id: id, image: image, width: width, height: height,
                             hotX: min(max(0, hotX), width - 1), hotY: min(max(0, hotY), height - 1))
    }
}

/// What the session view shows as its cursor.
enum RemoteCursorState {
    case systemDefault
    case hidden
    case shape(RemotePointer)
}

/// Builds and caches `NSCursor`s for remote shapes at the scale the desktop is shown at.
@MainActor
final class CursorFactory {
    private struct Key: Hashable {
        var id: UInt64
        /// View points per remote pixel, quantised to 1/64.
        var scale: Int
    }

    private var cache: [Key: NSCursor] = [:]
    private var order: [Key] = []
    private static let capacity = 96

    /// Invisible cursor (used inside the session view only).
    static let hidden: NSCursor = {
        let image = NSImage(size: NSSize(width: 16, height: 16))
        image.lockFocus()
        NSColor.clear.set()
        NSRect(x: 0, y: 0, width: 16, height: 16).fill()
        image.unlockFocus()
        return NSCursor(image: image, hotSpot: .zero)
    }()

    /// `pointsPerRemotePixel`: how many view points one remote pixel covers (0.5 for a
    /// pixel-exact session on a 2x display).
    func cursor(for pointer: RemotePointer, pointsPerRemotePixel: CGFloat) -> NSCursor {
        let clamped = min(max(pointsPerRemotePixel, 1.0 / 16.0), 8.0)
        let key = Key(id: pointer.id, scale: Int((clamped * 64).rounded()))
        if let hit = cache[key] { return hit }

        let scale = CGFloat(key.scale) / 64
        let size = NSSize(width: max(1, CGFloat(pointer.width) * scale),
                          height: max(1, CGFloat(pointer.height) * scale))
        let rep = NSBitmapImageRep(cgImage: pointer.image)
        rep.size = size
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        let hot = NSPoint(x: CGFloat(pointer.hotX) * scale, y: CGFloat(pointer.hotY) * scale)
        let cursor = NSCursor(image: image, hotSpot: hot)

        cache[key] = cursor
        order.append(key)
        if order.count > Self.capacity {
            let evicted = order.removeFirst()
            cache[evicted] = nil
        }
        return cursor
    }
}
