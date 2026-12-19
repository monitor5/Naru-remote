import Foundation
import NaruCore

extension HostTuning {
    // MARK: Session observation (filled by the session layer from RDPSession statistics)

    public struct SessionObservation: Codable, Hashable, Sendable {
        public enum Transport: String, Codable, Sendable { case tcp, udp }

        /// Negotiated RDPGFX capability version (e.g. 0xA0701 = 10.7, 0xB0200 = 11.2); nil = no graphics pipeline.
        public var gfxCapsVersion: UInt32?
        /// Codec of the recent frames: "AVC444v2", "AVC444", "AVC420", "HEVC", "ClearCodec", "Progressive", "Planar", …
        public var codec: String?
        public var hardwareDecode: Bool?
        /// Frames per second received while the picture was moving (nil: not measured yet).
        public var fpsWhileMoving: Double?
        public var decodeMs: Double?
        public var rttMs: Double?
        public var bandwidthKbps: Double?
        public var transport: Transport?
        public var reconnectCount: Int
        public var desktopWidth: Int?
        public var desktopHeight: Int?
        public var monitorCount: Int

        public init(gfxCapsVersion: UInt32? = nil, codec: String? = nil, hardwareDecode: Bool? = nil,
                    fpsWhileMoving: Double? = nil, decodeMs: Double? = nil, rttMs: Double? = nil,
                    bandwidthKbps: Double? = nil, transport: Transport? = nil, reconnectCount: Int = 0,
                    desktopWidth: Int? = nil, desktopHeight: Int? = nil, monitorCount: Int = 1) {
            self.gfxCapsVersion = gfxCapsVersion
            self.codec = codec
            self.hardwareDecode = hardwareDecode
            self.fpsWhileMoving = fpsWhileMoving
            self.decodeMs = decodeMs
            self.rttMs = rttMs
            self.bandwidthKbps = bandwidthKbps
            self.transport = transport
            self.reconnectCount = reconnectCount
            self.desktopWidth = desktopWidth
            self.desktopHeight = desktopHeight
            self.monitorCount = monitorCount
        }

        public var capsMajor: Int? { gfxCapsVersion.map { Int($0 >> 16) } }
        public var isHEVC: Bool {
            guard let c = codec?.lowercased() else { return false }
            return c.contains("hevc") || c.contains("h265") || c.contains("h.265")
        }
        public var isAVC: Bool {
            guard let c = codec?.lowercased() else { return false }
            return c.contains("avc") || c.contains("h264") || c.contains("h.264")
        }
        public var isAVC420Only: Bool {
            guard let c = codec?.lowercased() else { return false }
            return c.contains("avc420") || c == "h264" || c == "h.264"
        }
        /// Larger than one H.264 frame can be (width > 4096 or more than 36,864 macroblocks).
        public var exceedsH264Envelope: Bool {
            guard let w = desktopWidth, let h = desktopHeight else { return false }
            return HostTuning.exceedsH264Envelope(width: w, height: h)
        }
    }

    public static func exceedsH264Envelope(width: Int, height: Int) -> Bool {
        let mbs = ((width + 15) / 16) * ((height + 15) / 16)
        return width > 4096 || height > 4096 || mbs > 36_864
    }

    // MARK: Passive diagnosis (design-rdp-optimizer §4.1) — statistics only, never certain

    public enum Likelihood: String, Codable, Sendable { case possible, likely }

    public enum FindingID: String, Codable, CaseIterable, Sendable {
        /// Desktop above the H.264 limit and the codec is not a video codec: the PC probably does not send HEVC.
        case noHEVCForLargeDesktop
        /// Graphics 10.x with AVC420 only: 4:4:4 may be off or unsupported by the encoder.
        case avc444Off
        /// Moving picture stops near 30 fps: the 60 fps setting may be missing.
        case fpsCappedAt30
        /// Low frame rate with fast decoding here: the remote PC may encode in software.
        case softwareEncoding
        /// High round-trip time or repeated reconnects: the link is the problem.
        case poorLink
        /// TCP on a high-latency link: UDP could help (with Naru's caveat).
        case udpMayHelp
        /// The Mac decodes in software (informational).
        case softwareDecode
        /// HEVC in use (informational, good).
        case hevcActive
    }

    public struct Finding: Hashable, Sendable, Identifiable {
        public var id: FindingID
        public var likelihood: Likelihood
        /// Remote PC items that address it (opens the optimizer with these preselected).
        public var items: [ItemID]
        /// Naru-side goal that addresses it.
        public var goal: OptimizationGoal?
        /// Measured numbers for the message (e.g. ["4112×2582", "ClearCodec"]).
        public var values: [String]
        /// Shown as a hint badge (false = informational only).
        public var actionable: Bool

        public var messageKey: String { "tuning.finding.\(id.rawValue)" }
    }

    public static func diagnose(observation o: SessionObservation) -> [Finding] {
        var out: [Finding] = []
        let size = (o.desktopWidth.flatMap { w in o.desktopHeight.map { "\(w)×\($0)" } }) ?? "?"
        let codec = o.codec ?? "?"
        if o.isHEVC {
            out.append(Finding(id: .hevcActive, likelihood: .likely, items: [], goal: nil, values: [size], actionable: false))
        } else if o.exceedsH264Envelope, o.gfxCapsVersion == nil || !o.isAVC {
            out.append(Finding(id: .noHEVCForLargeDesktop, likelihood: (o.capsMajor ?? 0) >= 11 ? .possible : .likely,
                               items: [.hevc], goal: nil, values: [size, codec], actionable: true))
        }
        if let major = o.capsMajor, major == 10, o.isAVC420Only {
            out.append(Finding(id: .avc444Off, likelihood: .possible, items: [.avc444], goal: nil, values: [codec], actionable: true))
        }
        if let fps = o.fpsWhileMoving {
            if fps >= 24, fps <= 32.5 {
                out.append(Finding(id: .fpsCappedAt30, likelihood: .possible, items: [.fps60], goal: nil,
                                   values: [String(format: "%.0f", fps)], actionable: true))
            } else if fps < 20, (o.decodeMs ?? 0) < 12, (o.rttMs ?? 0) < 80 {
                out.append(Finding(id: .softwareEncoding, likelihood: .possible, items: [.hwgpu, .hwenc], goal: .lowSpec,
                                   values: [String(format: "%.0f", fps)], actionable: true))
            }
        }
        let rtt = o.rttMs ?? 0
        if rtt >= 100 || o.reconnectCount >= 2 || (o.bandwidthKbps.map { $0 > 0 && $0 < 2_000 } ?? false) {
            out.append(Finding(id: .poorLink, likelihood: o.reconnectCount >= 2 || rtt >= 150 ? .likely : .possible,
                               items: [.compression], goal: .smooth,
                               values: [String(format: "%.0f", rtt), "\(o.reconnectCount)"], actionable: true))
        }
        if o.transport == .tcp, rtt >= 60 {
            out.append(Finding(id: .udpMayHelp, likelihood: .possible, items: [.udp], goal: nil,
                               values: [String(format: "%.0f", rtt)], actionable: true))
        }
        if o.hardwareDecode == false, o.isAVC || o.isHEVC {
            out.append(Finding(id: .softwareDecode, likelihood: .likely, items: [], goal: nil, values: [codec], actionable: false))
        }
        return out
    }

    // MARK: Recommendations (design-rdp-optimizer §5.3)

    public enum NotApplicableReason: String, Codable, Hashable, Sendable {
        /// No real graphics adapter.
        case noGPU
        /// Windows build below 26100 (HEVC).
        case buildTooOld
        /// The PC is weak (class D): keep its CPU for work.
        case lowSpecHost
        /// The current value could not be read.
        case unreadable
    }

    public enum ItemState: Hashable, Codable, Sendable {
        case applied
        case recommended
        case optional
        case notApplicable(NotApplicableReason)
        /// Written by Naru, takes effect after the remote PC restarts (it has not restarted since).
        case pendingRestart
        case blocked([BlockReason])

        public var canSelect: Bool {
            switch self {
            case .recommended, .optional: return true
            default: return false
            }
        }
    }

    public enum Note: String, Codable, Hashable, Sendable {
        /// The PC runs on battery: 60 fps and 4:4:4 lowered to optional.
        case onBattery
        /// Hardware encoder not confirmed (class B): enable and check event 170.
        case encoderUnconfirmed
        /// Rule for a PC without GPU (C/D) — an estimate, not measured.
        case estimate
        /// Experimental, undocumented value.
        case experimental
        /// The display is above the H.264 limit (reason HEVC is recommended).
        case largeDesktop
        /// Judged after reconnecting.
        case verifyAfterReconnect
    }

    public struct Recommendation: Hashable, Sendable, Identifiable {
        public var id: ItemID { item }
        public var item: ItemID
        public var state: ItemState
        /// Changes that would apply this item (empty when nothing to write).
        public var changes: [Change]
        public var notes: [Note]
        /// Current value per write, for the facts table.
        public var current: [ValueRef: ValueState]

        public var preselected: Bool { state == .recommended }
    }

    static func parseISO(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        // .NET "o" format has 7 fractional digits: trim to 3.
        if let dot = s.firstIndex(of: "."), let end = s[dot...].firstIndex(where: { !$0.isNumber && $0 != "." }) {
            let frac = s[s.index(after: dot)..<end].prefix(3)
            let fixed = String(s[..<dot]) + "." + frac + String(s[end...])
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f.date(from: fixed)
        }
        return nil
    }

    /// Real-host self-test (hidden; `defaults write <bundle id> NaruHostTuningSelfTest -bool YES`):
    /// an absent `SelectTransport` then counts as "not set", so a PC where everything is applied
    /// still has one harmless, reversible value to write (2 = the default behaviour) and undo.
    nonisolated(unsafe) public static var selfTestWritesAbsentDefault = false

    static func isSatisfied(_ w: Write, _ state: ValueState?, facts: Facts) -> Bool {
        guard let state else { return false }
        if state.dwordValue == w.data { return true }
        switch w.satisfied {
        case .equals: return false
        case .equalsOrAbsent: return state == .absent && !selfTestWritesAbsentDefault
        case .equalsOrAbsentOnClient: return state == .absent && facts.isClientEdition
        }
    }

    public static func recommendations(facts: Facts, observation: SessionObservation?, goal: OptimizationGoal,
                                       records: [Record] = []) -> [Recommendation] {
        let blocks = blockReasons(facts)
        let hw = hardwareClass(facts)
        let battery = facts.onBattery == true
        let boot = parseISO(facts.lastBoot)
        let large = observation?.exceedsH264Envelope ?? false
        let hasGPU = !facts.realGPUs.isEmpty
        let practice = facts.practice

        return catalog.map { item in
            let writes = item.practicePath(practice)
            var current: [ValueRef: ValueState] = [:]
            for w in writes { current[w.ref] = facts.value(w.ref) }
            var notes: [Note] = []
            if item.experimental { notes.append(.experimental) }
            let changes = writes.compactMap { w -> Change? in
                let now = current[w.ref] ?? .absent
                if isSatisfied(w, now, facts: facts) { return nil }
                return Change(item: item.id, ref: w.ref, from: now, to: .dword(w.data))
            }
            func rec(_ s: ItemState) -> Recommendation {
                Recommendation(item: item.id, state: s, changes: s.canSelect ? changes : [], notes: notes, current: current)
            }

            if !blocks.isEmpty { return rec(.blocked(blocks)) }
            if writes.contains(where: { if case .unreadable = current[$0.ref] ?? .absent { return true }; return false }) {
                return rec(.notApplicable(.unreadable))
            }
            if changes.isEmpty {
                // Already set. Restart pending if Naru wrote it after the last boot.
                if item.requiresRestart, let boot,
                   records.contains(where: { r in r.undone == nil && r.date > boot && r.entries.contains { e in writes.contains { $0.ref == e.ref } } }) {
                    return rec(.pendingRestart)
                }
                return rec(.applied)
            }

            // Not set yet: the rules.
            if hw == .c || hw == .d { notes.append(.estimate) }
            switch item.id {
            case .hwgpu, .hwenc:
                guard hasGPU else { return rec(.notApplicable(.noGPU)) }
                if hw == .b, item.id == .hwenc { notes.append(.encoderUnconfirmed) }
                return rec(.recommended)
            case .avc444:
                if hw == .d { return rec(.notApplicable(.lowSpecHost)) }
                if battery { notes.append(.onBattery); return rec(.optional) }
                if hw == .c || goal == .smooth || goal == .lowSpec { return rec(.optional) }
                return rec(.recommended)
            case .fps60:
                if hw == .d { return rec(.notApplicable(.lowSpecHost)) }
                if battery { notes.append(.onBattery); return rec(.optional) }
                if hw == .b { notes.append(.encoderUnconfirmed); return rec(.optional) }
                if hw == .c || goal == .lowSpec { return rec(.optional) }
                return rec(.recommended)
            case .hevc:
                notes.append(.verifyAfterReconnect)
                guard let build = facts.os.build, build >= 26100 else { return rec(.notApplicable(.buildTooOld)) }
                guard hasGPU else { return rec(.notApplicable(.noGPU)) }
                if large { notes.append(.largeDesktop) }
                if hw == .a, large, goal != .sharp { return rec(.recommended) }
                return rec(.optional)
            case .udp:
                return rec(.recommended) // only reached when the policy says "TCP only"
            case .compression:
                if hw == .d { return rec(.notApplicable(.lowSpecHost)) }
                let slow = (observation?.bandwidthKbps.map { $0 > 0 && $0 < Double(LinkPolicy.slowBandwidthKbps) } ?? false) || (observation?.rttMs ?? 0) >= 100
                if slow, goal == .smooth || goal == .lowSpec { return rec(.recommended) }
                return rec(.optional)
            case .imageQuality:
                if hw == .d { return rec(.notApplicable(.lowSpecHost)) }
                if goal == .sharp, !battery { return rec(.recommended) }
                return rec(.optional)
            }
        }
    }
}
