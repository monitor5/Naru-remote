import Foundation

/// The remote display that matches a window right now (moved from
/// `SessionWindowController.desiredDisplay`). Pure: the profile's display settings, the view's
/// backing scale and size (points), and the adaptive-Retina decision in; a `RemoteDisplay` out.
public enum DesiredDisplay {
    /// - Parameters:
    ///   - backingScale: the view's backing scale factor (2 on Retina).
    ///   - viewWidth, viewHeight: the view's bounds in points (unused for `.fixed` sizing).
    ///   - retinaDemoted: adaptive Retina stepped down to point resolution.
    ///   - hevcSession: the server runs this session in HEVC (evaluated only when the H.264
    ///     envelope could apply: follow-window sizing with `.preferH264`).
    public static func compute(_ d: DisplaySettings, backingScale backing: Double,
                               viewWidth: Double, viewHeight: Double, retinaDemoted: Bool,
                               hevcSession: @autoclosure () -> Bool) -> RemoteDisplay {
        let retina = d.useRetinaResolution && backing >= 2 && !retinaDemoted
        let desktopScale = d.remoteScalePercent > 0 ? min(500, max(100, d.remoteScalePercent)) : (retina ? 200 : 100)
        let deviceScale = desktopScale >= 200 ? 180 : 100
        var w: Int, h: Int
        if d.sizing == .fixed {
            w = d.fixedWidth
            h = d.fixedHeight
        } else {
            let factor = d.useRetinaResolution && !retinaDemoted ? backing : 1
            w = Int((viewWidth * factor).rounded())
            h = Int((viewHeight * factor).rounded())
        }
        // Real Windows ended the session (ERRINFO_GRAPHICS_SUBSYSTEM_FAILED) when the desktop was
        // resized to 4112×2582 (the built-in panel at 2x) mid-session: larger than an H.264
        // frame can be (4096 wide, 36 864 macroblocks ≈ 4096×2304). Keep the requested desktop
        // inside that, same aspect; the view scales the rest.
        // `.nativeResolution` (default) keeps every pixel instead: the size is never capped, and
        // crossing the limit reconnects (applyResize) rather than resizing an H.264 session live.
        if d.sizing == .followWindow, d.largeDesktopPolicy == .preferH264, !hevcSession() { (w, h) = MultiMonitorLayout.fitCodecLimits(width: w, height: h) }
        w = min(8192, max(200, w)) & ~1
        h = min(8192, max(200, h))
        return RemoteDisplay(width: w, height: h, desktopScale: desktopScale, deviceScale: deviceScale)
    }
}
