import Foundation

/// Adaptive Retina (moved from `SessionWindowController.adaptiveRetinaTick` / `setRetinaDemoted`
/// / `startAdaptiveRetina`). Which display the window is on is handled by `DesiredDisplay`
/// (backing scale). This part watches the link: on a Retina display the session runs at 2x
/// while the connection and decoder keep up, falls back to point resolution (a quarter of the
/// pixels, upscaled locally) when they do not, and returns to 2x once things have been good
/// for a while. Hysteresis keeps it from flapping, since every switch makes Windows re-lay-out
/// the desktop. The 2 s timer stays with the caller; time comes in as `now` (seconds,
/// CACurrentMediaTime in the app).
public struct AdaptiveRetinaPolicy: Equatable, Sendable {
    public static let interval: TimeInterval = 2
    public static let demoteTicks = 3      // 6 s of trouble
    public static let promoteTicks = 15    // 30 s of calm
    public static let minDwell: Double = 60
    /// Longest wait before 2x is tried again.
    public static let maxDwell: Double = 1800

    /// Running at point resolution instead of 2x.
    public private(set) var demoted = false
    public private(set) var badTicks = 0
    public private(set) var goodTicks = 0
    /// When `demoted` last changed.
    public private(set) var lastSwitch: Double = 0

    /// How long to stay at point resolution before trying 2x again. Point resolution always looks
    /// good to a decoder that cannot keep up at 2x, so without a memory the session went
    /// 2x → 1x → 2x every minute, re-laying-out the desktop each time. A return to 2x that fails
    /// within `minDwell` makes the next wait four times as long; one that lasts resets it.
    public private(set) var dwell: Double = AdaptiveRetinaPolicy.minDwell
    private var promoted = false

    public init() {}

    /// A (re)connect starts judging afresh. `enabled`: follow-window sizing with Retina and
    /// adaptive Retina on; when it is not, the session is not demoted.
    public mutating func reset(enabled: Bool) {
        badTicks = 0
        goodTicks = 0
        if !enabled {
            demoted = false
            promoted = false
            dwell = Self.minDwell
        }
    }

    /// One 2 s tick with the link's numbers (the caller ticks only while connected, resizable,
    /// on a 2x display and visible). Returns the new `demoted` value when it changed, else nil;
    /// the caller then re-sends the display size.
    public mutating func tick(_ q: LinkSample, now: Double) -> Bool? {
        let slowLink = LinkPolicy.isSlowLink(bandwidthKbps: q.bandwidthKbps, rttMs: q.rttMs)
        let slowDecode = LinkPolicy.isSlowDecode(fps: q.fps, decodeMs: q.decodeMs)
        let fastLink = LinkPolicy.isFastLink(bandwidthKbps: q.bandwidthKbps, rttMs: q.rttMs)

        if !demoted {
            badTicks = (slowLink || slowDecode) ? badTicks + 1 : 0
            if badTicks >= Self.demoteTicks {
                setDemoted(true, at: now)
                return true
            }
        } else {
            goodTicks = (fastLink && q.decodeMs < LinkPolicy.fastDecodeMs) ? goodTicks + 1 : 0
            if goodTicks >= Self.promoteTicks, now - lastSwitch >= dwell {
                setDemoted(false, at: now)
                return false
            }
        }
        return nil
    }

    private mutating func setDemoted(_ value: Bool, at now: Double) {
        if value {
            let failed = promoted && now - lastSwitch < Self.minDwell
            dwell = failed ? min(Self.maxDwell, dwell * 4) : Self.minDwell
        }
        promoted = !value
        demoted = value
        badTicks = 0
        goodTicks = 0
        lastSwitch = now
    }
}
