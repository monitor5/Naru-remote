import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// The model behind the interpolator. Process-wide and shared by every FrameInterpolator
/// (every RDP session, every resize): sessions and processing buffers are cached per size.
protocol InterpolationBackend: AnyObject {
    var name: String { get }
    /// Pixel format of processing buffers (source and destination).
    var pixelFormat: OSType { get }
    /// Starts a session for this processing size in the background if there is none.
    /// Returns the state right now.
    func prepare(width: Int, height: Int) -> InterpBackendState
    /// State without starting anything.
    func state(width: Int, height: Int) -> InterpBackendState?
    /// A processing buffer of this size from the backend's pool.
    func makeBuffer(width: Int, height: Int) throws -> CVPixelBuffer
    /// Synchronous: generates `destinations[i]` at `phases[i]` between previous and current.
    /// Calls for the same size are serialized; different sizes may overlap.
    func interpolate(previous: CVPixelBuffer, current: CVPixelBuffer, phases: [Double],
                     destinations: [CVPixelBuffer], seq: UInt64, timeout: Double) throws
}

enum InterpBackendState: Equatable {
    case ready, starting, failed(String)
}

enum InterpBackendFactory {
    /// The best backend on this OS / hardware, or nil (macOS < 26 or VT says unsupported).
    static func make() -> InterpolationBackend? {
        if #available(macOS 26.0, *) {
            if VTLowLatencyFrameInterpolationConfiguration.isSupported { return VTLowLatencyBackend.shared }
        }
        return nil
    }

    static var isAvailable: Bool {
        if #available(macOS 26.0, *) { return VTLowLatencyFrameInterpolationConfiguration.isSupported }
        return false
    }

    /// VT's processing sizes must be multiples of 16 in both dimensions (measured: other sizes
    /// fail with kVTFrameProcessor -19740 / paramErr).
    static let alignment = 16
}

/// VideoToolbox low-latency frame interpolation (macOS 26+, runs on the Neural Engine).
///
/// Shared, because of two measured VT behaviours (macOS 27, M1 Max):
/// - a session keeps every distinct IOSurface it has seen until `endSession` (≈ one buffer
///   per call with fresh buffers: 1.8 MB/call at 1280×720), so all buffers come from bounded
///   per-size pools;
/// - start → process → endSession cycles with fresh buffers leak ≈ 1.1 MB per cycle even after
///   endSession, so sessions are kept per size (LRU, at most `maxSessions`) instead of being
///   created per RDP session / resize.
@available(macOS 26.0, *)
final class VTLowLatencyBackend: InterpolationBackend {
    static let shared = VTLowLatencyBackend()

    let name = "VT low-latency"
    let pixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    static let maxSessions = 4

    private final class Session {
        let width: Int
        let height: Int
        let processor = VTFrameProcessor()
        /// Serializes process calls (several RDP sessions may share one size).
        let busy = NSLock()
        var state: InterpBackendState = .starting
        var lastUse: Double = InterpClock.now()
        init(width: Int, height: Int) { self.width = width; self.height = height }
    }

    private let lock = NSLock()
    private var sessions: [Int: Session] = [:]   // key: width << 20 | height
    private var pools: [Int: CVPixelBufferPool] = [:]
    /// Session start-up (model load) is slow (~1 s on first use of a size per boot, 25–90 ms
    /// when cached on disk): never on the caller's thread.
    private let startQueue = DispatchQueue(label: "naru.interp.vtstart", qos: .userInitiated)

    private static func key(_ w: Int, _ h: Int) -> Int { (w << 20) | h }

    func state(width: Int, height: Int) -> InterpBackendState? {
        lock.lock(); defer { lock.unlock() }
        return sessions[Self.key(width, height)]?.state
    }

    func prepare(width: Int, height: Int) -> InterpBackendState {
        lock.lock()
        defer { lock.unlock() }
        let k = Self.key(width, height)
        if let s = sessions[k] { s.lastUse = InterpClock.now(); return s.state }
        let s = Session(width: width, height: height)
        sessions[k] = s
        evictLocked()
        startQueue.async { [self] in start(s) }
        return .starting
    }

    private func evictLocked() {
        guard sessions.count > Self.maxSessions else { return }
        let victims = sessions.values.filter { $0.state != .starting }.sorted { $0.lastUse < $1.lastUse }
        for v in victims.prefix(sessions.count - Self.maxSessions) {
            sessions.removeValue(forKey: Self.key(v.width, v.height))
            pools.removeValue(forKey: Self.key(v.width, v.height))
            startQueue.async {
                v.busy.lock()          // after any in-flight call
                if v.state == .ready { v.processor.endSession() }
                v.busy.unlock()
            }
        }
    }

    private func start(_ s: Session) {
        let result: InterpBackendState
        do {
            // numberOfInterpolatedFrames 3 = phases on a 1/8 grid (2^3 − 1 points). Cost depends
            // on the phases requested (dyadic passes), not on this number.
            guard let config = VTLowLatencyFrameInterpolationConfiguration(
                frameWidth: s.width, frameHeight: s.height, numberOfInterpolatedFrames: 3) else {
                throw NSError(domain: "naru.interp", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "configuration rejected \(s.width)x\(s.height)"])
            }
            try s.processor.startSession(configuration: config)
            // startSession succeeds even for sizes the model cannot run (the first process call
            // then fails with -19730 "Processor is not initialized"): validate with one pass.
            let a = try makeBuffer(width: s.width, height: s.height)
            let b = try makeBuffer(width: s.width, height: s.height)
            let d = try makeBuffer(width: s.width, height: s.height)
            for pb in [a, b] { Self.fill(pb) }
            try run(processor: s.processor, previous: a, current: b, phases: [0.5], destinations: [d],
                    seq: 1, timeout: 5)
            result = .ready
        } catch {
            result = .failed(String(describing: error))
        }
        lock.lock()
        s.state = result
        let orphan = sessions[Self.key(s.width, s.height)] !== s
        lock.unlock()
        if orphan || result != .ready { s.processor.endSession() }
    }

    func makeBuffer(width w: Int, height h: Int) throws -> CVPixelBuffer {
        let k = Self.key(w, h)
        lock.lock()
        var pool = pools[k]
        if pool == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 6] as CFDictionary,
                                    attrs as CFDictionary, &p)
            pool = p
            pools[k] = p
        }
        lock.unlock()
        var pb: CVPixelBuffer?
        if let pool {
            // Bounded: a pool that grows past this means buffers are leaking somewhere.
            let aux = [kCVPixelBufferPoolAllocationThresholdKey as String: 24] as CFDictionary
            CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, aux, &pb)
        }
        guard let pb else {
            throw NSError(domain: "naru.interp", code: 7, userInfo: [NSLocalizedDescriptionKey: "buffer pool \(w)x\(h) exhausted"])
        }
        return pb
    }

    func interpolate(previous: CVPixelBuffer, current: CVPixelBuffer, phases: [Double],
                     destinations: [CVPixelBuffer], seq: UInt64, timeout: Double) throws {
        let w = CVPixelBufferGetWidth(current), h = CVPixelBufferGetHeight(current)
        lock.lock()
        let s = sessions[Self.key(w, h)]
        s?.lastUse = InterpClock.now()
        let ok = s?.state == .ready
        lock.unlock()
        guard ok, let s else {
            throw NSError(domain: "naru.interp", code: 3, userInfo: [NSLocalizedDescriptionKey: "no session \(w)x\(h)"])
        }
        s.busy.lock()
        defer { s.busy.unlock() }
        try run(processor: s.processor, previous: previous, current: current, phases: phases,
                destinations: destinations, seq: seq, timeout: timeout)
    }

    private func run(processor: VTFrameProcessor, previous: CVPixelBuffer, current: CVPixelBuffer,
                     phases: [Double], destinations: [CVPixelBuffer], seq: UInt64, timeout: Double) throws {
        // Timestamps only need to be increasing and consistent: prev = 2·seq−2, cur = 2·seq.
        let scale: Int32 = 1_000
        let base = Int64(seq) * 2 * Int64(scale)
        guard let src = VTFrameProcessorFrame(buffer: current, presentationTimeStamp: CMTime(value: base, timescale: scale)),
              let prev = VTFrameProcessorFrame(buffer: previous,
                                               presentationTimeStamp: CMTime(value: base - 2 * Int64(scale), timescale: scale))
        else { throw NSError(domain: "naru.interp", code: 4, userInfo: [NSLocalizedDescriptionKey: "frame wrap failed"]) }
        var dsts: [VTFrameProcessorFrame] = []
        for (i, d) in destinations.enumerated() {
            let pts = CMTime(value: base - 2 * Int64(scale) + Int64(phases[i] * 2 * Double(scale)), timescale: scale)
            guard let f = VTFrameProcessorFrame(buffer: d, presentationTimeStamp: pts) else {
                throw NSError(domain: "naru.interp", code: 4, userInfo: [NSLocalizedDescriptionKey: "dest wrap failed"])
            }
            dsts.append(f)
        }
        guard let params = VTLowLatencyFrameInterpolationParameters(
            sourceFrame: src, previousFrame: prev, interpolationPhase: phases.map { Float($0) },
            destinationFrames: dsts) else {
            throw NSError(domain: "naru.interp", code: 5, userInfo: [NSLocalizedDescriptionKey: "parameters rejected \(phases)"])
        }
        let done = DispatchSemaphore(value: 0)
        let box = ErrorBox()
        processor.process(parameters: params) { _, error in
            box.error = error
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            // The completion still fires later; the buffers stay retained by `params` until then.
            throw NSError(domain: "naru.interp", code: 6, userInfo: [NSLocalizedDescriptionKey: "timeout"])
        }
        if let e = box.error { throw e }
    }

    private final class ErrorBox: @unchecked Sendable { var error: Error? }

    /// App termination / tests: ends every session.
    func endAllSessions() {
        lock.lock()
        let all = Array(sessions.values)
        sessions.removeAll()
        pools.removeAll()
        lock.unlock()
        startQueue.sync {
            for s in all where s.state == .ready {
                s.busy.lock(); s.processor.endSession(); s.busy.unlock()
            }
        }
    }

    private static func fill(_ pb: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pb, [])
        for p in 0..<CVPixelBufferGetPlaneCount(pb) {
            if let a = CVPixelBufferGetBaseAddressOfPlane(pb, p) {
                memset(a, p == 0 ? 16 : 128, CVPixelBufferGetBytesPerRowOfPlane(pb, p) * CVPixelBufferGetHeightOfPlane(pb, p))
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
    }
}

/// Monotonic clock with the same base as CACurrentMediaTime.
enum InterpClock {
    static func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
}
