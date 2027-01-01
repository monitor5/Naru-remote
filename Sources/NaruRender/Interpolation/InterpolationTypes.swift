import Foundation

// Client-side frame interpolation: shared value types.
// Self-contained: no dependency on other NaruSession files (names are prefixed `Interp…`
// to stay clear of FrameStats / FitGeometry / FrameSignal in the session layer).

/// How many output frames per source frame. Mirrors `PerformanceSettings.FrameInterpolation`
/// (NaruCore) without depending on it: `InterpolationMode(multiplier: setting.multiplier)`.
public enum InterpolationMode: Equatable, Sendable {
    case off
    /// Fill up to the fastest attached display's refresh rate (capped at 4×).
    case auto
    /// Fixed multiple (2…4), capped at the display rate.
    case fixed(Int)

    /// `multiplier` as defined by NaruCore: nil = auto, 1 = off, n = fixed.
    public init(multiplier: Int?) {
        switch multiplier {
        case nil: self = .auto
        case let m? where m >= 2: self = .fixed(min(m, 4))
        default: self = .off
        }
    }

    public var isOff: Bool { self == .off }
}

/// Integer pixel rectangle in framebuffer coordinates (origin top-left).
struct InterpRect: Equatable, Sendable {
    var x: Int
    var y: Int
    var width: Int
    var height: Int

    init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    static let zero = InterpRect(x: 0, y: 0, width: 0, height: 0)
    var isEmpty: Bool { width <= 0 || height <= 0 }
    var area: Int { isEmpty ? 0 : width * height }
    var maxX: Int { x + width }
    var maxY: Int { y + height }

    func union(_ o: InterpRect) -> InterpRect {
        if isEmpty { return o }
        if o.isEmpty { return self }
        let nx = min(x, o.x), ny = min(y, o.y)
        return InterpRect(x: nx, y: ny, width: max(maxX, o.maxX) - nx, height: max(maxY, o.maxY) - ny)
    }

    func clamped(width w: Int, height h: Int) -> InterpRect {
        let nx = max(0, x), ny = max(0, y)
        let r = InterpRect(x: nx, y: ny, width: min(maxX, w) - nx, height: min(maxY, h) - ny)
        return r.isEmpty ? .zero : r
    }

    func padded(_ p: Int) -> InterpRect {
        InterpRect(x: x - p, y: y - p, width: width + 2 * p, height: height + 2 * p)
    }
}

/// Why a source pair was not interpolated (HUD / tests).
enum InterpSkipReason: Int, CaseIterable, Sendable {
    case modeOff, idleGap, sourceAtDisplayRate, tinyChange, sceneCut, discontinuous, busy, backendWarming, backendError, historyFull
    /// Content changed in place with no coherent motion (text redrawn, counters, a console
    /// flooding with new lines): any in-between frame would be a cross-fade, so none is made.
    case inPlaceChange
    /// `auto` only: the source is close to the display rate (e.g. 65 fps on 120 Hz); shown as is.
    case nearDisplayRate

    var label: String {
        switch self {
        case .modeOff: return "off"
        case .idleGap: return "idle gap"
        case .sourceAtDisplayRate: return "at display rate"
        case .tinyChange: return "tiny change"
        case .sceneCut: return "scene cut"
        case .discontinuous: return "jump"
        case .busy: return "busy"
        case .backendWarming: return "warming"
        case .backendError: return "error"
        case .historyFull: return "history full"
        case .inPlaceChange: return "in-place change"
        case .nearDisplayRate: return "near display rate"
        }
    }
}

/// Counters and gauges for the HUD. Counters are cumulative; the HUD differentiates them.
struct InterpolationStats: Sendable {
    var backend: String = "none"
    var available = false
    var mode: InterpolationMode = .off
    /// Median of recent source inter-frame intervals, as frames per second (0 = unknown).
    var sourceFPS: Double = 0
    /// Output frames per source frame currently planned (1 = pass-through).
    var multiplier: Int = 1
    var realFrames: UInt64 = 0
    var pairsInterpolated: UInt64 = 0
    var generatedFrames: UInt64 = 0
    /// Generated frames that some view actually presented.
    var generatedShown: UInt64 = 0
    /// Generated frames that were never shown (not ready for their slot, or superseded).
    var generatedDropped: UInt64 = 0
    var skipped: [Int] = Array(repeating: 0, count: InterpSkipReason.allCases.count)
    /// Last / smoothed wall time of one pair (convert + VT + composite), ms.
    var lastProcessingMs: Double = 0
    var avgProcessingMs: Double = 0
    /// Real-frame arrival → generated frames ready (history copy + queue + job), ms (smoothed).
    /// This, not `avgProcessingMs`, drives the schedule.
    var avgArrivalToReadyMs: Double = 0
    /// VT call alone, ms (smoothed).
    var avgModelMs: Double = 0
    /// Processing session size and the source-to-processing scale of the last pair.
    var processingWidth = 0
    var processingHeight = 0
    var processingScale: Double = 0
    var level = 0
    /// Planned display delay of real frames while interpolating, ms (0 when idle).
    var realFrameDelayMs: Double = 0
    var lastError: String?
    /// Pairs made by the exact translation path (scroll / rigid move: shifted real pixels, no
    /// model) and by the VT model.
    var translatedPairs: UInt64 = 0
    var modelPairs: UInt64 = 0
    /// Motion of the last translated pair (frame px, cur = prev shifted by this).
    var lastMotion: (dx: Int, dy: Int)?
    /// Recent pairs: seq -> translation used (nil entry = model path). Tests / diagnostics.
    var recentPaths: [(seq: UInt64, motion: (dx: Int, dy: Int)?)] = []

    func skipped(_ r: InterpSkipReason) -> Int { skipped[r.rawValue] }
}

/// Tunables. Defaults are what the harness measured as sensible on M1 Max.
struct InterpolationTuning: Sendable {
    /// Source intervals longer than this end a motion run: the next frame is shown at once.
    var idleGap: Double = 0.2
    /// …or longer than this multiple of the recent median interval.
    var idleGapFactor: Double = 2.5
    /// Changed area (sum of dirty rects, px) below which a pair is not interpolated:
    /// caret blink, a typed character, a clock tick. 4 096 px = 64×64 (a 48 px icon being
    /// dragged, old + new rect = 4 608 px, still interpolates).
    var minChangedPixels = 4_096
    /// …or when the changed bounding box is thinner than this (progress bars, carets).
    var minChangedExtent = 24
    /// Scene cut: changed box covers at least this fraction of the frame and the luma
    /// histograms of the two frames differ by at least `sceneCutHistogramDistance` (L1, 0…2).
    var sceneCutAreaFraction = 0.4
    /// Jump: the frame's dirty rects form separate clusters (gap > `jumpGap` px), each no larger
    /// than `jumpMaxClusterPixels` — a small object redrawn away from where it was (its old and
    /// new rects do not touch). VT cannot follow motion larger than the object (measured: it
    /// cross-fades two ghosts), so such pairs are shown as is. Big separate regions still
    /// interpolate.
    var jumpGap = 16
    var jumpMaxClusterPixels = 65_536
    var sceneCutHistogramDistance = 0.6
    /// Pixel budget of the VT session at level 0. VT low-latency interpolation on macOS 27 /
    /// M1 Max fails ("Processor is not initialized") above 921 600 px except at exactly 1920×1080,
    /// which works but takes ~87 ms instead of ~6 ms. See docs/handoff/interpolation.md.
    var maxProcessingPixels = 921_600
    /// Adaptive levels: each level halves the processing pixel count.
    var maxLevel = 2
    /// Step down when two consecutive pairs take more than this fraction of the source interval…
    var stepDownFraction = 0.45
    /// …step up after `stepUpPairs` consecutive pairs below this fraction.
    var stepUpFraction = 0.15
    var stepUpPairs = 30
    /// Extra margin added to the measured processing time when planning real-frame delay.
    var scheduleMarginMs = 1.5
    /// Phase grid: VT computes phases on a dyadic grid; 1/4 keeps 3× and 4× at three
    /// passes (~17 ms at 1280×720) where 1/3, 2/3 would cost five passes (~28 ms).
    var phaseGrid = 4
    /// Guard in the model composite: where prev and cur are bit-identical, the real pixel wins
    /// (strict, per pixel). Text and UI that did not change are never touched by the model.
    var exactStaticGuard = true
    /// The earlier, looser guard (real pixel only on fully static 16 px tiles, or where the model
    /// agrees within 0.25): kept for A/B measurements only.
    var legacyTileGuard = false
    /// Exact translation path: when one integer translation explains the change (scrolling,
    /// a dragged window), in-between frames are made by shifting real pixels (no model, no
    /// 4:2:0, ~1 ms) instead of calling VT.
    var translationPath = true
    /// Share of the changed pixels a translation must explain (cur(p) = prev(p - v) or
    /// prev(p) = cur(p + v), within `translationTolerance`).
    var translationMinExplained = 0.8
    /// …used at once at or above this share; between the two only when the previous pair found
    /// the same motion (± 2 px): repeated glyphs in redrawn text can match by coincidence.
    var translationSureExplained = 0.97
    /// Per-channel tolerance (0…1) for "same pixel" after a shift: H.264 / AVC444 frames are
    /// lossy, so moved text is not bit-identical. 24 levels.
    var translationTolerance: Float = 24.0 / 255.0
    /// Largest translation searched (frame px) along one axis (scroll) and in 2-D (window drag).
    var translationMaxAxis = 512
    var translationMax2D = 64
    /// No translation and at least this share of the changed box is bit-identical in both
    /// frames: content changed in place (text redrawn) - skipped, never cross-faded.
    var inPlaceStaticFraction = 0.5
    /// `auto` interpolates every pair when the display shows at least `autoMinTicks` refreshes
    /// per source frame (30 -> 60, 24 -> 60, 60 -> 120); between `autoTranslateMinTicks` and that
    /// (65 -> 120 = 1.85, up to ~75 fps on 120 Hz) only pairs on the exact translation path
    /// (scroll / drag: ~4 ms, +~11 ms latency); model pairs there would add ~19 ms and miss half
    /// their slots, so the source is shown as is. Below: pass-through. A level change must hold
    /// for `autoHoldFrames` source frames. Fixed multiples keep the plain 1.5-tick rule.
    var autoMinTicks = 1.9
    var autoTranslateMinTicks = 1.6
    var autoHoldFrames = 5
    /// Hard cap on the planned display delay of a real frame (seconds). Phases that would need
    /// more are dropped (earliest first); generated frames never delay a real one.
    var maxRealFrameDelay = 0.100
}
