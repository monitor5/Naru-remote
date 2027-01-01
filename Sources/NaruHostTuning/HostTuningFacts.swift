import Foundation
import NaruCore

extension HostTuning {
    /// What the read script found on the remote PC (`q.json`). Every field is optional: a part the
    /// script could not read is missing, and the rest still counts.
    public struct Facts: Codable, Hashable, Sendable {
        public struct OS: Codable, Hashable, Sendable {
            /// `EditionID`: Professional, Enterprise, Core (= Home), ServerStandard …
            public var edition: String?
            public var productName: String?
            /// `DisplayVersion`, e.g. 25H2.
            public var displayVersion: String?
            public var build: Int?
            public var ubr: Int?
            /// `InstallationType`: Client, Server, Server Core.
            public var installationType: String?
            public init() {}
        }

        public struct CPU: Codable, Hashable, Sendable {
            public var name: String
            public var cores: Int?
            public var threads: Int?
        }

        public struct GPU: Codable, Hashable, Sendable {
            public var name: String
            public var vendor: String?
            public var driverVersion: String?
            public var pnpID: String?
        }

        public struct Event: Codable, Hashable, Sendable {
            public var id: Int
            public var time: String?
            /// Event properties (locale independent), as text.
            public var props: [String]
        }

        public struct FirewallRule: Codable, Hashable, Sendable {
            public var name: String
            public var displayName: String?
            public var enabled: Bool?
            public var action: String?
            public var profile: String?
        }

        public var schema: Int = 0
        public var practice: Bool = false
        /// When the script ran (host clock, ISO 8601 UTC).
        public var readAt: String?
        public var lastBoot: String?
        public var computerName: String?
        public var os = OS()
        public var partOfDomain: Bool?
        public var domain: String?
        public var azureADJoined: Bool?
        public var enterpriseJoined: Bool?
        /// MDM enrolment provider IDs (`HKLM\SOFTWARE\Microsoft\Enrollments\*\ProviderID`).
        public var mdmProviders: [String]?
        public var userName: String?
        /// The script ran with an elevated token (normally false).
        public var elevated: Bool?
        /// The account is a member of BUILTIN\Administrators (S-1-5-32-544), split token or not.
        public var adminMember: Bool?
        public var memoryBytes: UInt64?
        /// Win32_ComputerSystem.PCSystemType (2 = mobile).
        public var pcSystemType: Int?
        public var cpus: [CPU] = []
        public var gpus: [GPU] = []
        public var hasBattery: Bool?
        public var onBattery: Bool?
        /// Registry values by `ValueRef.id`.
        public var values: [String: ValueState] = [:]
        /// `HKCU\Software\NaruSetupTest` existed (practice mode cleanup).
        public var practiceRootExists: Bool?
        public var events: [Event] = []
        public var firewall: [FirewallRule] = []
        /// Parts the script could not read (shown under "details").
        public var errors: [String] = []

        public init() {}

        // MARK: Derived

        public func value(_ ref: ValueRef) -> ValueState? {
            if let v = values[ref.id] { return v }
            // tolerate case differences in key paths
            let lower = ref.id.lowercased()
            return values.first { $0.key.lowercased() == lower }?.value
        }

        static let virtualAdapterMarkers = [
            "microsoft remote display", "microsoft basic display", "microsoft basic render", "hyper-v",
            "vmware svga", "virtualbox", "parallels display", "qxl", "red hat", "citrix indirect", "idd",
            "virtual display", "spacedesk", "parsec virtual", "displaylink",
        ]

        /// Real graphics adapters (not remote-display, basic or virtual ones).
        public var realGPUs: [GPU] {
            gpus.filter { gpu in
                let n = gpu.name.lowercased()
                return !Self.virtualAdapterMarkers.contains { n.contains($0) }
            }
        }

        /// Encoder name from the latest RdpCoreTS event 170 ("AVC hardware encoder enabled"), if any.
        public var hardwareEncoderName: String? {
            guard let e = events.first(where: { $0.id == 170 }) else { return nil }
            let host = (computerName ?? "").lowercased()
            return e.props.first { p in
                let t = p.trimmingCharacters(in: .whitespaces)
                return !t.isEmpty && Int(t) == nil && t.lowercased() != host && !t.lowercased().hasPrefix("0x")
            } ?? "?"
        }

        /// Event 170 was logged: Windows used a hardware H.264 encoder for a recent session.
        public var hardwareEncoderSeen: Bool { events.contains { $0.id == 170 } }

        /// The graphics version from the latest event 162 (e.g. 0xA0701), as text.
        public var lastGraphicsVersion: String? {
            guard let e = events.first(where: { $0.id == 162 }), let first = e.props.first else { return nil }
            if let v = UInt32(first) { return String(format: "0x%X", v) }
            return first
        }

        public var totalCores: Int? {
            let c = cpus.compactMap(\.cores)
            return c.isEmpty ? nil : c.reduce(0, +)
        }

        public var memoryGiB: Double? { memoryBytes.map { Double($0) / 1_073_741_824 } }

        /// Home editions have no Remote Desktop host.
        public var isHome: Bool {
            guard let e = os.edition?.lowercased() else { return false }
            return e.hasPrefix("core")
        }

        public var isClientEdition: Bool {
            if let t = os.installationType?.lowercased() { return t == "client" }
            if let e = os.edition?.lowercased() { return !e.contains("server") }
            return true
        }

        /// MDM providers that mean "managed by an organisation" (local bridges excluded).
        public var mdmManaged: Bool {
            (mdmProviders ?? []).contains { p in
                let l = p.lowercased()
                // "Deploy/Cloud/Local Authority" are placeholder enrollments present on an unmanaged
                // Windows 11 Pro PC (seen on the real test host, workgroup, not Entra-joined).
                return !l.isEmpty && l != "wmi_bridge_server" && !l.hasPrefix("local")
                    && l != "deploy authority" && l != "cloud authority"
            }
        }

        public var windowsLabel: String {
            var parts: [String] = []
            if let p = os.productName, !p.isEmpty {
                // ProductName still says "Windows 10" on Windows 11.
                var name = p
                if let b = os.build, b >= 22000, name.contains("Windows 10") {
                    name = name.replacingOccurrences(of: "Windows 10", with: "Windows 11")
                }
                parts.append(name)
            }
            if let b = os.build { parts.append(os.ubr.map { "\(b).\($0)" } ?? "\(b)") }
            return parts.joined(separator: " ")
        }
    }

    public enum ParseError: Error, Equatable {
        case notJSON
        case notAnObject
    }

    /// Parses `q.json`. Tolerant: a BOM is skipped, unknown fields are ignored, missing or
    /// oddly typed fields are left empty (numbers given as text are accepted).
    public static func parseFacts(_ json: Data) throws -> Facts {
        var data = json
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { data = data.dropFirst(3) }
        // UTF-16 (a script variant that used Out-File): convert.
        if data.count >= 2, data[data.startIndex] == 0xFF, data[data.startIndex + 1] == 0xFE,
           let s = String(data: data, encoding: .utf16LittleEndian) {
            data = Data(s.utf8)
        }
        let any: Any
        do {
            any = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw ParseError.notJSON
        }
        guard let root = any as? [String: Any] else { throw ParseError.notAnObject }

        var f = Facts()
        f.schema = J.int(root["schema"]) ?? 0
        f.practice = J.bool(root["practice"]) ?? false
        f.readAt = J.string(root["now"])
        f.lastBoot = J.string(root["lastBoot"])
        f.practiceRootExists = J.bool(root["practiceRoot"])

        if let os = root["os"] as? [String: Any] {
            f.os.edition = J.string(os["edition"])
            f.os.productName = J.string(os["product"])
            f.os.displayVersion = J.string(os["display"])
            f.os.build = J.int(os["build"])
            f.os.ubr = J.int(os["ubr"])
            f.os.installationType = J.string(os["installation"])
        }
        if let cs = root["computer"] as? [String: Any] {
            f.computerName = J.string(cs["name"])
            f.partOfDomain = J.bool(cs["partOfDomain"])
            f.domain = J.string(cs["domain"])
            f.memoryBytes = J.uint64(cs["memory"])
            f.pcSystemType = J.int(cs["pcSystemType"])
        }
        if let j = root["join"] as? [String: Any] {
            f.azureADJoined = J.bool(j["AzureAdJoined"])
            f.enterpriseJoined = J.bool(j["EnterpriseJoined"])
            if f.partOfDomain == nil { f.partOfDomain = J.bool(j["DomainJoined"]) }
        }
        if let m = root["mdm"] as? [String: Any] {
            f.mdmProviders = J.array(m["providers"]).compactMap(J.string)
        }
        if let u = root["user"] as? [String: Any] {
            f.userName = J.string(u["name"])
            f.elevated = J.bool(u["elevated"])
            f.adminMember = J.bool(u["adminMember"])
        }
        f.cpus = J.array(root["cpus"]).compactMap { item in
            guard let d = item as? [String: Any], let name = J.string(d["name"]) else { return nil }
            return Facts.CPU(name: name, cores: J.int(d["cores"]), threads: J.int(d["threads"]))
        }
        f.gpus = J.array(root["gpus"]).compactMap { item in
            guard let d = item as? [String: Any], let name = J.string(d["name"]) else { return nil }
            return Facts.GPU(name: name, vendor: J.string(d["vendor"]), driverVersion: J.string(d["driver"]),
                             pnpID: J.string(d["pnp"]))
        }
        if let b = root["battery"] as? [String: Any] {
            f.hasBattery = J.bool(b["present"])
            f.onBattery = J.bool(b["onBattery"])
        }
        for item in J.array(root["values"]) {
            guard let d = item as? [String: Any], let id = J.string(d["id"]) else { continue }
            f.values[id] = valueState(d)
        }
        f.events = J.array(root["events"]).compactMap { item in
            guard let d = item as? [String: Any], let id = J.int(d["id"]) else { return nil }
            return Facts.Event(id: id, time: J.string(d["time"]), props: J.array(d["props"]).compactMap(J.string))
        }
        f.firewall = J.array(root["firewall"]).compactMap { item in
            guard let d = item as? [String: Any], let name = J.string(d["name"]) else { return nil }
            return Facts.FirewallRule(name: name, displayName: J.string(d["display"]), enabled: J.bool(d["enabled"]),
                                      action: J.string(d["action"]), profile: J.string(d["profile"]))
        }
        f.errors = J.array(root["errors"]).compactMap(J.string)
        return f
    }

    /// One `values[]` entry: `{id, exists, kind, data}` or `{id, error}`.
    static func valueState(_ d: [String: Any]) -> ValueState {
        if let err = J.string(d["error"]), !err.isEmpty { return .unreadable(err) }
        guard J.bool(d["exists"]) == true else { return .absent }
        let kind = (J.string(d["kind"]) ?? "").lowercased()
        let raw = d["data"]
        switch kind {
        case "dword":
            if let n = J.int64(raw) {
                // PowerShell returns REG_DWORD as a signed Int32.
                if n < 0, n >= Int64(Int32.min) { return .dword(UInt32(bitPattern: Int32(n))) }
                if n >= 0, n <= Int64(UInt32.max) { return .dword(UInt32(n)) }
            }
            return .other(type: "DWord", text: J.string(raw) ?? "?")
        case "string", "expandstring":
            return .string(J.string(raw) ?? "")
        default:
            return .other(type: J.string(d["kind"]) ?? "?", text: J.string(raw) ?? "")
        }
    }

    /// Loose JSON accessors.
    enum J {
        static func string(_ v: Any?) -> String? {
            switch v {
            case let s as String: return s
            case let n as NSNumber: return n.stringValue
            default: return nil
            }
        }
        static func int64(_ v: Any?) -> Int64? {
            switch v {
            case let n as NSNumber:
                if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
                return n.int64Value
            case let s as String:
                let t = s.trimmingCharacters(in: .whitespaces)
                if t.lowercased().hasPrefix("0x") { return Int64(t.dropFirst(2), radix: 16) }
                return Int64(t)
            default: return nil
            }
        }
        static func int(_ v: Any?) -> Int? { int64(v).map { Int(clamping: $0) } }
        static func uint64(_ v: Any?) -> UInt64? {
            if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.uint64Value }
            if let s = v as? String { return UInt64(s.trimmingCharacters(in: .whitespaces)) }
            return nil
        }
        static func bool(_ v: Any?) -> Bool? {
            switch v {
            case let n as NSNumber: return n.boolValue
            case let s as String:
                switch s.trimmingCharacters(in: .whitespaces).lowercased() {
                case "true", "yes", "1": return true
                case "false", "no", "0": return false
                default: return nil
                }
            default: return nil
            }
        }
        static func array(_ v: Any?) -> [Any] {
            if let a = v as? [Any] { return a }
            if let v, !(v is NSNull) { return [v] } // PowerShell 5.1 unwraps one-element arrays
            return []
        }
    }

    // MARK: Classification (design-rdp-optimizer §5.3)

    public enum HostClass: String, Codable, CaseIterable, Sendable {
        /// Hardware encoder confirmed (event 170).
        case a
        /// Real GPU, encoder not confirmed.
        case b
        /// No GPU, enough CPU (≥ 8 cores, > 8 GB).
        case c
        /// No GPU, ≤ 4 cores or ≤ 8 GB.
        case d
        /// Managed by an organisation or not an administrator: read only.
        case e
        /// Windows Home: not a Remote Desktop host.
        case f
    }

    /// Why writing is not offered.
    public enum BlockReason: String, Codable, Hashable, Sendable {
        case domainJoined, azureADJoined, mdmManaged, notAdmin, homeEdition
    }

    public static func blockReasons(_ facts: Facts) -> [BlockReason] {
        var r: [BlockReason] = []
        if facts.isHome { r.append(.homeEdition) }
        if facts.partOfDomain == true { r.append(.domainJoined) }
        if facts.azureADJoined == true || facts.enterpriseJoined == true { r.append(.azureADJoined) }
        if facts.mdmManaged { r.append(.mdmManaged) }
        if facts.adminMember == false && facts.elevated != true { r.append(.notAdmin) }
        return r
    }

    /// The hardware class alone (A–D), also for PCs where writing is blocked.
    public static func hardwareClass(_ facts: Facts) -> HostClass {
        if facts.hardwareEncoderSeen { return .a }
        if !facts.realGPUs.isEmpty { return .b }
        let cores = facts.totalCores ?? 0
        let mem = facts.memoryGiB ?? 0
        if (facts.totalCores != nil && cores <= 4) || (facts.memoryGiB != nil && mem <= 8.05) { return .d }
        if cores >= 8 { return .c }
        // 5–7 cores with more than 8 GB, or unknown: the cautious software case.
        return .d
    }

    public static func classify(_ facts: Facts) -> HostClass {
        if facts.isHome { return .f }
        if !blockReasons(facts).isEmpty { return .e }
        return hardwareClass(facts)
    }
}
