import Foundation
import NaruCore

// The catalog: every remote-PC setting the optimizer reads, and the few it may write.
// Semantics were checked against primary sources on 2026-12-17 (docs/handoff/optimizer.md §Catalog;
// raw notes: TerminalServer.admx/.adml transcription, Microsoft Learn, KB 2885213, FreeRDP #13833).
// A value whose meaning or effect on a current Windows 10/11 host is not confirmed is in
// `displayOnly`: read and shown with the reason, never written.

extension HostTuning {
    public enum ItemID: String, Codable, CaseIterable, Hashable, Sendable {
        case hwgpu, hwenc, avc444, fps60, hevc, udp, compression, imageQuality
    }

    /// When a write takes effect, as far as a source (or our own measurement) says.
    public enum TakesEffect: String, Codable, Sendable {
        /// The next new connection (measured).
        case newConnection
        /// After Windows restarts (a source says so). Naru never restarts the PC.
        case restart
        /// No source says; shown as "may need a restart".
        case unknown
    }

    /// When the current state of a written value counts as "already done".
    public enum Satisfied: String, Codable, Sendable {
        /// Only the exact data.
        case equals
        /// The exact data, or the value is absent (absent = the default we want).
        case equalsOrAbsent
        /// The exact data, or absent on a client edition of Windows (the ADMX default there is what we want).
        case equalsOrAbsentOnClient
    }

    public struct Write: Hashable, Sendable {
        public var ref: ValueRef
        public var data: UInt32
        public var satisfied: Satisfied

        public init(_ ref: ValueRef, _ data: UInt32, satisfied: Satisfied = .equals) {
            self.ref = ref
            self.data = data
            self.satisfied = satisfied
        }
    }

    public enum Prerequisite: Hashable, Sendable {
        /// Windows build at least this.
        case minBuild(Int)
        /// A real graphics adapter (not the remote display / basic render adapter).
        case hardwareGPU
        /// A hardware H.264 encoder seen in use (RdpCoreTS event 170), or at least a real GPU.
        case hardwareH264Encoder
        /// A hardware HEVC encoder. Cannot be read; judged after reconnecting (caps 11.x + HEVC).
        case hardwareHEVCEncoder
    }

    public struct Source: Hashable, Sendable {
        public var title: String
        public var url: String
        public init(_ title: String, _ url: String) {
            self.title = title
            self.url = url
        }
    }

    /// One item the optimizer can apply. Display strings: `L10n` looks up `<key>` with the English here.
    public struct Item: Identifiable, Sendable {
        public var id: ItemID
        public var titleKey: String { "tuning.item.\(id.rawValue).title" }
        public var summaryKey: String { "tuning.item.\(id.rawValue).summary" }
        public var riskKey: String { "tuning.item.\(id.rawValue).risk" }
        public var title: String
        public var summary: String
        public var risk: String
        public var writes: [Write]
        public var prerequisites: [Prerequisite]
        public var takesEffect: TakesEffect
        /// Not documented by Microsoft; may change with a Windows update.
        public var experimental: Bool
        public var documented: Bool
        /// Group Policy name the value belongs to (empty if none).
        public var policyName: String
        public var sources: [Source]

        public var requiresRestart: Bool { takesEffect == .restart }
        /// Every catalog path, mapped to `HKCU\Software\NaruSetupTest\…` in practice mode.
        public func practicePath(_ practice: Bool) -> [Write] {
            practice ? writes.map { Write($0.ref.practiceMapped(), $0.data, satisfied: $0.satisfied) } : writes
        }
    }

    /// A value that is read and shown, never written.
    public struct DisplayValue: Identifiable, Sendable {
        public var id: String { ref.id }
        public var ref: ValueRef
        public var titleKey: String { "tuning.value.\(ref.name).title" }
        public var reasonKey: String { "tuning.value.\(ref.name).reason" }
        public var title: String
        /// Data → meaning (English; keys `tuning.value.<name>.<data>`).
        public var meanings: [UInt32: String]
        public var absentMeaning: String
        /// Why it is not offered for writing.
        public var reason: String
        public var sources: [Source]

        public func meaningKey(_ data: UInt32) -> String { "tuning.value.\(ref.name).\(data)" }
        public var absentKey: String { "tuning.value.\(ref.name).absent" }
    }

    // MARK: Sources

    enum Src {
        static let admx = Source("Policy CSP – ADMX_TerminalServer (TerminalServer.admx)",
                                 "https://learn.microsoft.com/en-us/windows/client-management/mdm/policy-csp-admx-terminalserver")
        static let avdGPU = Source("Enable GPU acceleration for Azure Virtual Desktop",
                                   "https://learn.microsoft.com/en-us/azure/virtual-desktop/graphics-enable-gpu-acceleration")
        static let avd444 = Source("Increase the chroma value to 4:4:4",
                                   "https://learn.microsoft.com/en-us/azure/virtual-desktop/graphics-chroma-value-increase-4-4-4")
        static let fps = Source("Frame rate is limited to 30 FPS in remote sessions (KB 2885213)",
                                "https://learn.microsoft.com/en-us/troubleshoot/windows-server/remote/frame-rate-limited-to-30-fps")
        static let freerdp13833 = Source("FreeRDP issue #13833 (community findings, not Microsoft)",
                                         "https://github.com/FreeRDP/FreeRDP/issues/13833")
        static let kb4570006 = Source("KB4570006: RemoteFX vGPU disabled and removed",
                                      "https://support.microsoft.com/en-us/topic/kb4570006-update-to-disable-and-remove-the-remotefx-vgpu-component-in-windows-bbdf1531-7188-2bf4-0de6-641de79f09d2")
        static let removed = Source("Windows client: removed features (XDDM, 21H1)",
                                    "https://learn.microsoft.com/en-us/windows/whats-new/removed-features")
        static let ports = Source("Ports used by Remote Desktop Services",
                                  "https://learn.microsoft.com/en-us/troubleshoot/windows-server/remote/ports-used-by-rds")
        static let measured = Source("Measured on the user's Windows 11 26300 host (Tools/winhost/README.md)",
                                     "file:Tools/winhost/README.md")
    }

    static func policy(_ name: String) -> ValueRef { ValueRef(.hklm, Keys.policy, name) }

    // MARK: Catalog

    public static let catalog: [Item] = [
        Item(id: .hwgpu,
             title: "Use the graphics card",
             summary: "Remote sessions are drawn by the graphics card instead of the Microsoft Basic Render Driver.",
             risk: "None known on a PC with a working graphics driver.",
             writes: [Write(policy("bEnumerateHWBeforeSW"), 1, satisfied: .equalsOrAbsentOnClient)],
             prerequisites: [.hardwareGPU],
             takesEffect: .restart, experimental: false, documented: true,
             policyName: "Use hardware graphics adapters for all Remote Desktop Services sessions",
             sources: [Src.admx, Src.avdGPU]),
        Item(id: .hwenc,
             title: "Hardware video encoding",
             summary: "The graphics card encodes the H.264 picture: less CPU on the remote PC, steadier frame rate. Falls back to software encoding on error.",
             risk: "None known. Without a hardware encoder Windows keeps encoding in software.",
             writes: [Write(policy("AVCHardwareEncodePreferred"), 1)],
             prerequisites: [.hardwareGPU],
             takesEffect: .restart, experimental: false, documented: true,
             policyName: "Configure H.264/AVC hardware encoding for Remote Desktop Connections",
             sources: [Src.admx, Src.avdGPU]),
        Item(id: .avc444,
             title: "Sharp text (H.264 4:4:4)",
             summary: "Full colour detail: coloured text and thin lines stay crisp. Uses a little more bandwidth and encoder time.",
             risk: "Without hardware encoding it costs remote CPU.",
             writes: [Write(policy("AVC444ModePreferred"), 1)],
             prerequisites: [],
             takesEffect: .restart, experimental: false, documented: true,
             policyName: "Prioritize H.264/AVC 444 graphics mode for Remote Desktop Connections",
             sources: [Src.admx, Src.avdGPU, Src.avd444]),
        Item(id: .fps60,
             title: "60 frames per second",
             summary: "Raises the remote session's frame cap from 30 to 60 fps (a maximum, not a guarantee).",
             risk: "More encoding work on the remote PC while the picture moves. Takes effect after the remote PC restarts.",
             writes: [Write(ValueRef(.hklm, Keys.winStations, "DWMFRAMEINTERVAL"), 15)],
             prerequisites: [],
             takesEffect: .restart, experimental: false, documented: true,
             policyName: "",
             sources: [Src.fps]),
        Item(id: .hevc,
             title: "H.265 (HEVC) video",
             summary: "Lets Windows send HEVC: a hardware video codec even above 4096×2304, and live resizing to such sizes. Judged after reconnecting.",
             risk: "Experimental, not documented by Microsoft; a Windows update may change it. Needs Windows 11 24H2 (build 26100) or later and a hardware HEVC encoder: on older builds Windows was reported to drop the session at the first frame. May affect other RDP clients of this PC. At 1080p it used ~40% more bandwidth than H.264 4:4:4 here.",
             writes: [Write(ValueRef(.hklm, Keys.terminalServer, "AllowReverseConnectGraphicsCaps"), 1),
                      Write(policy("HEVCModePreferred"), 1)],
             prerequisites: [.minBuild(26100), .hardwareHEVCEncoder],
             takesEffect: .newConnection, experimental: true, documented: false,
             policyName: "",
             sources: [Src.freerdp13833, Src.measured]),
        Item(id: .udp,
             title: "Allow UDP transport",
             summary: "Removes a \"TCP only\" transport policy so Windows may use UDP next to TCP (its default).",
             risk: "If the PC's Group Policy sets \"TCP only\", a policy refresh puts it back. Naru's own UDP setting is separate (off by default).",
             writes: [Write(policy("SelectTransport"), 2, satisfied: .equalsOrAbsent)],
             prerequisites: [],
             takesEffect: .unknown, experimental: false, documented: true,
             policyName: "Select RDP transport protocols",
             sources: [Src.admx, Src.ports]),
        Item(id: .compression,
             title: "Compress for slow networks",
             summary: "RDP data compression \"optimized to use less network bandwidth\" (XCRUSH). Helps on slow links; the H.264 picture itself is already compressed.",
             risk: "More memory and CPU on the remote PC. Effect on H.264 sessions not measured.",
             writes: [Write(policy("MaxCompressionLevel"), 3)],
             prerequisites: [],
             takesEffect: .unknown, experimental: false, documented: true,
             policyName: "Configure compression for RemoteFX data",
             sources: [Src.admx]),
        Item(id: .imageQuality,
             title: "High image quality",
             summary: "\"High\" image quality for adaptive graphics; with 4:4:4 this is Microsoft's recipe for full colour detail.",
             risk: "More bandwidth than Medium (the default).",
             writes: [Write(policy("ImageQuality"), 2)],
             prerequisites: [],
             takesEffect: .restart, experimental: false, documented: true,
             policyName: "Configure image quality for RemoteFX Adaptive Graphics",
             sources: [Src.admx, Src.avd444]),
    ]

    public static func item(_ id: ItemID) -> Item {
        catalog.first { $0.id == id }!
    }

    // MARK: Display-only values

    public static let displayOnly: [DisplayValue] = [
        DisplayValue(ref: policy("GraphicsProfile"), title: "RemoteFX adaptive graphics",
                     meanings: [1: "Optimize for server scalability", 2: "Let the system choose for the network",
                                3: "Optimize for minimum bandwidth"],
                     absentMeaning: "Adjusts to the network",
                     reason: "Meaning confirmed, but Microsoft does not say how it affects H.264 sessions; the default already adapts.",
                     sources: [Src.admx]),
        DisplayValue(ref: policy("VisualExperiencePolicy"), title: "Visual experience (Windows 7 era)",
                     meanings: [1: "Rich multimedia", 2: "Text"], absentMeaning: "Rich multimedia",
                     reason: "Policy for Windows 7 / Server 2008 R2 only; not used by current Windows.",
                     sources: [Src.admx]),
        DisplayValue(ref: policy("VGOptimization_CaptureFrameRate"), title: "RemoteFX capture rate (Windows 7 era)",
                     meanings: [1: "Highest", 2: "Medium", 3: "Lowest"], absentMeaning: "Medium",
                     reason: "Policy for Windows 7 / Server 2008 R2 only; not used by current Windows.",
                     sources: [Src.admx]),
        DisplayValue(ref: policy("VGOptimization_CompressionRatio"), title: "RemoteFX image quality (Windows 7 era)",
                     meanings: [1: "Highest", 2: "Medium", 3: "Lowest"], absentMeaning: "Medium",
                     reason: "Policy for Windows 7 / Server 2008 R2 only; not used by current Windows.",
                     sources: [Src.admx]),
        DisplayValue(ref: policy("fEnableVirtualizedGraphics"), title: "Legacy RemoteFX codec",
                     meanings: [0: "Off", 1: "On (for Windows Server 2008 R2 SP1 era clients)"], absentMeaning: "Off",
                     reason: "Compatibility switch for RDP 7.1 clients; RemoteFX vGPU was removed in 2021. Naru does not use it.",
                     sources: [Src.admx, Src.kb4570006]),
        DisplayValue(ref: policy("fEnableWddmDriver"), title: "WDDM remote display driver",
                     meanings: [0: "Off (legacy XDDM driver)", 1: "On"], absentMeaning: "On",
                     reason: "Applies to Windows 10 1903–2004 only; the XDDM fallback was removed in 21H1. Never written.",
                     sources: [Src.admx, Src.removed]),
        DisplayValue(ref: policy("HEVCHardwareEncodePreferred"), title: "HEVC hardware encoding (Azure Virtual Desktop)",
                     meanings: [0: "Off", 1: "On"], absentMeaning: "Not set",
                     reason: "Azure Virtual Desktop policy; reported to have no effect on a plain Windows 11 PC.",
                     sources: [Src.avdGPU, Src.freerdp13833]),
        DisplayValue(ref: ValueRef(.hklm, Keys.policyClient, "fClientDisableUDP"), title: "UDP off for Windows' own client",
                     meanings: [0: "UDP allowed", 1: "TCP only"], absentMeaning: "UDP allowed",
                     reason: "Affects only the Remote Desktop client on that PC, not connections to it.",
                     sources: [Src.admx]),
    ]

    /// Values read for facts (never written, not shown as policies).
    public static let extraReads: [ValueRef] = [
        ValueRef(.hklm, Keys.terminalServer, "fDenyTSConnections"),
        ValueRef(.hklm, Keys.rdpTcp, "PortNumber"),
        ValueRef(.hklm, Keys.uacPolicy, "EnableLUA"),
        ValueRef(.hklm, Keys.uacPolicy, "ConsentPromptBehaviorAdmin"),
        ValueRef(.hklm, Keys.uacPolicy, "PromptOnSecureDesktop"),
    ]

    /// Everything the read script reads: catalog values (practice-mapped in practice mode),
    /// display-only values and extra facts (always the real ones).
    public static func readRefs(practice: Bool) -> [ValueRef] {
        var seen = Set<ValueRef>()
        var out: [ValueRef] = []
        func add(_ r: ValueRef) { if seen.insert(r).inserted { out.append(r) } }
        for item in catalog { for w in item.practicePath(practice) { add(w.ref) } }
        for d in displayOnly { add(d.ref) }
        for r in extraReads { add(r) }
        return out
    }
}
