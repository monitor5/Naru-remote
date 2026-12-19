import CoreVideo
import Foundation
import Metal
import QuartzCore

/// What a view draws at one vsync: a real frame (from the interpolator's history) or a
/// generated one. Hold it for the GPU work that samples it:
///
///     let f = interpolator.frame(view: id, at: link.targetTimestamp, refreshInterval: dt)
///     … encode a draw sampling f.texture …
///     f.hold(until: commandBuffer)   // before commit
///
/// If `hold` is not called the texture is released when the object goes away.
final class InterpolatedFrame {
    let texture: MTLTexture
    /// Source frame sequence number this frame ends at (generated: the pair (seq-1, seq)).
    let seq: UInt64
    /// nil for a real frame.
    let phase: Double?
    /// Planned present time.
    let presentTime: Double
    /// False when this view already got this exact frame last time (nothing new to draw).
    let isNew: Bool
    /// The schedule has frames due later: keep the display link running.
    let keepTicking: Bool
    var release: (() -> Void)?

    var isGenerated: Bool { phase != nil }

    init(texture: MTLTexture, seq: UInt64, phase: Double?, presentTime: Double, isNew: Bool,
         keepTicking: Bool, release: @escaping () -> Void) {
        self.texture = texture
        self.seq = seq
        self.phase = phase
        self.presentTime = presentTime
        self.isNew = isNew
        self.keepTicking = keepTicking
        self.release = release
    }

    /// Keeps the texture from being reused until `commandBuffer` completes. Call before commit.
    func hold(until commandBuffer: MTLCommandBuffer) {
        guard let r = release else { return }
        release = nil
        commandBuffer.addCompletedHandler { _ in r() }
    }

    deinit { release?() }
}

/// Client-side frame interpolation for one remote desktop.
///
/// Feed every real frame (protocol / decoder thread) with its dirty rects; each display
/// link asks which texture to draw now. All GPU and Neural Engine work runs on a private
/// serial queue; neither feeding nor pulling ever waits for it.
///
/// Memory: a history of ≥ 4 full-size textures (copied by dirty rect, never whole frames after
/// the first) plus one full-size output texture per generated frame in flight (1 for 2×,
/// up to 3–6 for 4×), all allocated lazily. 3840×2160 BGRA = 33 MB each.
final class FrameInterpolator: @unchecked Sendable {
    let device: MTLDevice

    /// Called (any thread) when something new can be shown; wake the display link(s).
    var onNewContent: (() -> Void)?

    // MARK: private state — guarded by `lock`

    final class Slot {
        let texture: MTLTexture
        /// Frame this texture holds (0 = undefined / being written).
        var seq: UInt64 = 0
        /// GPU users (jobs, draws) still holding it.
        var gpuRefs = 0
        /// Output slots: the real frame they are a copy of outside `written` (0 = unknown), so
        /// the next composite only refreshes what changed since (no full-frame blit per pair).
        var baseSeq: UInt64 = 0
        var written = InterpRect.zero
        init(texture: MTLTexture) { self.texture = texture }
    }

    let lock = NSLock()
    var sched = InterpolationScheduler()
    var history: [Slot] = []
    var outputs: [Slot] = []
    var width = 0
    var height = 0
    var pixelFormat: MTLPixelFormat = .bgra8Unorm
    var generation: UInt64 = 0
    var lastSeq: UInt64 = 0
    var curSlot = -1
    var recentRects: [UInt64: [InterpRect]] = [:]
    var jobInFlight = false
    var closed = false
    var stats = InterpolationStats()
    var levelSizes: [(Int, Int)] = []
    var level = 0
    var calmPairs = 0
    var overrunPairs = 0
    var warmupPairs = 5
    var formatSupported = true
    var avgJob: Double = 0     // seconds
    /// The first samples of a fresh estimate are clamped (a cold first pair is not typical).
    var seedSamples = 3
    /// Consecutive pairs whose phases the plan dropped because the processing estimate does not
    /// fit the delay cap, the streak length after which the estimate is forgotten and a pair is
    /// tried again (doubles while retries keep failing), and planned pairs since the last streak.
    var unreachablePairs = 0
    var unreachableRetryAfter = 8
    var plannedSinceUnreachable = 0
    /// Recent arrival → ready times (seconds). The schedule plans with their 90th percentile:
    /// the earlier decaying max kept one slow pair (model warm-up: 100+ ms) in the plan for ~3 s,
    /// which is how a 30 -> 60 run once showed 100 ms latency (measured again: 71 ms planned
    /// with 8 ms jobs).
    var recentJobs: [Double] = []
    var views: [Int: (rate: Double, lastTarget: Double, lastItem: UInt64)] = [:]
    /// Measured display-link lead per view (targetTimestamp − time of the pull), decaying max.
    /// CADisplayLink on a 60 Hz external display was measured to ask ~2 refreshes ahead, not 1:
    /// planning with an assumed one-refresh lead made 97 % of generated frames miss their slot.
    var viewLeads: [Int: Double] = [:]
    var lastItemIDs: [Int: UInt64] = [:]
    /// Consecutive pairs classified "in-place change": the next pairs are shown at once (no
    /// delay) and only analysed, until motion shows up again.
    var inPlaceStreak = 0
    var lastMotion: (dx: Int, dy: Int)?
    /// Best translation found for the previous pair even if not used (job queue; under `lock`).
    /// A translation that is not near-perfect is only used when the previous pair agrees:
    /// scrolling and dragging are steady, coincidental matches in redrawn text are not.
    var lastCandidate: (dx: Int, dy: Int, seq: UInt64)?
    /// The last analysed pair took the translation path (auto, near-display-rate band).
    var lastPairTranslated = false

    // MARK: GPU objects (job queue only, after init)

    let backend: InterpolationBackend?
    let kernels: InterpolationKernels?
    let queue: MTLCommandQueue?
    var textureCache: CVMetalTextureCache?
    let jobQueue = DispatchQueue(label: "naru.interp.job", qos: .userInteractive)
    let histogram: MTLBuffer?

    static let maxHistory = 6
    static let debugTiming = ProcessInfo.processInfo.environment["NARU_INTERP_DEBUG"] != nil
    // x4 at 30 fps: up to 3 phases for each of ~3 pairs between ready and shown, plus one pair
    // being composited (8 ran out in the integrated renderer: "noBuffers(output slots)").
    static let maxOutputs = 14

    /// True when a backend exists on this OS / hardware (macOS 26+ with VT support).
    static var isAvailable: Bool { InterpBackendFactory.isAvailable }

    init(device: MTLDevice, tuning: InterpolationTuning = InterpolationTuning(),
         backend: InterpolationBackend? = InterpBackendFactory.make()) {
        self.device = device
        self.backend = backend
        sched.tuning = tuning
        kernels = try? InterpolationKernels.shared(device: device)
        queue = device.makeCommandQueue()
        queue?.label = "naru.interp"
        histogram = device.makeBuffer(length: InterpolationKernels.histogramBins * 2 * 4, options: .storageModeShared)
        var cache: CVMetalTextureCache?
        let texAttrs: [String: Any] = [kCVMetalTextureUsage as String:
                                        MTLTextureUsage([.shaderRead, .shaderWrite]).rawValue]
        CVMetalTextureCacheCreate(nil, nil, device, texAttrs as CFDictionary, &cache)
        textureCache = cache
        stats.backend = backend?.name ?? "none"
        stats.available = backend != nil && kernels != nil && queue != nil
    }

    deinit { shutdown() }

    // MARK: - configuration (any thread)

    func setMode(_ mode: InterpolationMode) {
        lock.lock()
        sched.mode = mode
        stats.mode = mode
        lock.unlock()
    }

    var tuning: InterpolationTuning {
        get { lock.lock(); defer { lock.unlock() }; return sched.tuning }
        set { lock.lock(); sched.tuning = newValue; lock.unlock() }
    }

    /// A view showing this session, with its display's refresh rate (NSScreen.maximumFramesPerSecond).
    /// Phases are planned for the fastest registered view; slower views pick the nearest frame.
    func setView(_ id: Int, refreshRate: Double) {
        lock.lock()
        let last = views[id]
        views[id] = (max(1, refreshRate), last?.lastTarget ?? 0, last?.lastItem ?? 0)
        updateDisplayIntervalLocked()
        lock.unlock()
    }

    func removeView(_ id: Int) {
        lock.lock()
        views.removeValue(forKey: id)
        viewLeads.removeValue(forKey: id)
        updateDisplayIntervalLocked()
        lock.unlock()
    }

    func updateDisplayIntervalLocked() {
        let fastest = views.values.map(\.rate).max() ?? 60
        sched.displayInterval = 1 / fastest
        // Lead: the largest measured one (or one refresh of each view until measured).
        var lead = 0.0
        for (id, v) in views { lead = max(lead, viewLeads[id] ?? 1 / v.rate) }
        sched.pickLead = lead > 0 ? lead : 1.0 / 60
    }

    /// Frame formats interpolation runs on. VT low-latency interpolation takes only 8-bit 4:2:0
    /// ('420v'), so HDR / 10-bit / float desktops are passed through untouched (future work).
    static func supports(pixelFormat f: MTLPixelFormat) -> Bool {
        f == .bgra8Unorm || f == .bgra8Unorm_srgb || f == .rgba8Unorm || f == .rgba8Unorm_srgb
    }

    /// The desktop was (re)allocated. Drops history and schedule; sessions for the new size
    /// start in the background (frames before that are shown without interpolation).
    /// The caller should bypass the interpolator entirely when `supports(pixelFormat:)` is false.
    func configure(width: Int, height: Int, pixelFormat: MTLPixelFormat = .bgra8Unorm) {
        lock.lock()
        formatSupported = Self.supports(pixelFormat: pixelFormat)
        generation &+= 1
        self.width = width
        self.height = height
        self.pixelFormat = pixelFormat
        history.removeAll()
        outputs.removeAll()
        recentRects.removeAll()
        sched.reset()
        lastSeq = 0
        curSlot = -1
        level = 0
        calmPairs = 0
        warmupPairs = 5
        inPlaceStreak = 0
        lastMotion = nil
        lastCandidate = nil
        recentJobs.removeAll()
        avgJob = 0
        seedSamples = 3
        unreachablePairs = 0
        unreachableRetryAfter = 8
        plannedSinceUnreachable = 0
        lastPairTranslated = false
        levelSizes = Self.levelSizes(width: width, height: height, tuning: sched.tuning)
        let first = levelSizes.first
        let on = !sched.mode.isOff
        lock.unlock()
        if let first, on { _ = backend?.prepare(width: first.0, height: first.1) }
    }

    /// Processing sizes per adaptive level: aspect of the frame, multiples of 16,
    /// at most `maxProcessingPixels` (halved per level), never larger than the frame.
    static func levelSizes(width: Int, height: Int, tuning: InterpolationTuning) -> [(Int, Int)] {
        guard width >= 64, height >= 64 else { return [] }
        let a = InterpBackendFactory.alignment
        var out: [(Int, Int)] = []
        var budget = Double(tuning.maxProcessingPixels)
        for _ in 0...tuning.maxLevel {
            let s = min(1, (budget / Double(width * height)).squareRoot())
            var w = Int(Double(width) * s) / a * a
            var h = Int(Double(height) * s) / a * a
            w = max(a * 4, w); h = max(a * 4, h)
            while w * h > Int(budget), w > a * 4 { w -= a }
            if out.last.map({ $0 == (w, h) }) != true { out.append((w, h)) }
            budget /= 2
        }
        return out
    }

    /// Generated frames the schedule no longer took when the job finished (part of `generatedDropped`).
    var droppedLate: UInt64 = 0
}
