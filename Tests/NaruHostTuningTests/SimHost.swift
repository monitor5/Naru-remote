import Foundation
@testable import NaruCore
@testable import NaruHostTuning

/// A simulated Windows PC: a registry, the `\\tsclient\Naru-Setup` share, and a semantic executor for
/// exactly the commands our generators produce (it parses them; anything it does not understand fails
/// the test through `unknown`).
final class SimHost {
    typealias VS = HostTuning.ValueState

    /// lower-cased "HIVE\key" → lower-cased value name → (original name, state)
    var registry: [String: [String: (String, VS)]] = [:]
    var base: [String: Any]
    var share: [String: Data] = [:]

    // behaviour switches
    var runsReads = true            // the read line does something at all
    var acceptsUAC = true           // user presses Yes
    var elevatedSeesShare = true    // an elevated cmd can reach \\tsclient
    var manualUserRuns = true       // on the manual path, the user runs the line
    var failing: Set<String> = []   // value ids (lower-cased) whose reg add/delete fails
    var corruptRead = false         // q.json is garbage

    var ranLines: [HostTuning.RunLine] = []
    var unknown: [String] = []
    var uacPrompts = 0

    init(fixture: [String: Any]) {
        base = fixture
        registry["hkcu"] = [:]
        registry["hkcu\\software"] = [:]
        for v in (fixture["values"] as? [[String: Any]]) ?? [] {
            guard let id = v["id"] as? String, (v["exists"] as? Bool) == true else { continue }
            let (key, name) = SimHost.split(id)
            let state = HostTuning.valueState(v)
            set(key, name, state)
        }
    }

    static func split(_ id: String) -> (String, String) {
        let i = id.lastIndex(of: "\\")!
        return (String(id[..<i]), String(id[id.index(after: i)...]))
    }

    func set(_ key: String, _ name: String, _ v: VS) {
        // creating a key creates its parents (as reg add does)
        var path = ""
        for part in key.split(separator: "\\") {
            path = path.isEmpty ? String(part) : path + "\\" + part
            if registry[path.lowercased()] == nil { registry[path.lowercased()] = [:] }
        }
        registry[key.lowercased(), default: [:]][name.lowercased()] = (name, v)
    }

    func get(_ key: String, _ name: String) -> VS {
        registry[key.lowercased()]?[name.lowercased()]?.1 ?? .absent
    }

    func get(_ ref: HostTuning.ValueRef) -> VS { get(ref.keyPath, ref.name) }

    func keyExists(_ key: String) -> Bool { registry[key.lowercased()] != nil }

    // MARK: running lines

    func run(_ line: HostTuning.RunLine, share shareName: String = HostTuning.shareName) {
        ranLines.append(line)
        let unc = #"\\tsclient\"# + shareName
        let elevated = line.elevated
        if elevated { uacPrompts += 1 }
        if elevated && !acceptsUAC { return }
        let t = line.text
        if t == HostTuning.readRunLine(share: shareName).text {
            guard runsReads, let script = share[HostTuning.Files.readScript] else { return }
            runReadScript(String(decoding: script, as: UTF8.self))
            return
        }
        if t == "cmd /c \(unc)\\\(HostTuning.Files.applyScript)" {
            if elevated && !elevatedSeesShare { return } // the .cmd cannot even be found
            guard let cmd = share[HostTuning.Files.applyScript] else { return }
            runCmd(String(decoding: cmd, as: UTF8.self), elevated: elevated, unc: unc)
            return
        }
        if t.hasPrefix("cmd /c reg ") {
            for part in t.dropFirst("cmd /c ".count).components(separatedBy: " & ") {
                if part.hasPrefix("reg ") {
                    _ = reg(part, elevated: elevated)
                } else if part.hasPrefix("echo.>") {
                    let path = String(part.dropFirst("echo.>".count))
                    if (!elevated || elevatedSeesShare), path.hasPrefix(unc + "\\") {
                        share[String(path.dropFirst(unc.count + 1))] = Data("\r\n".utf8)
                    }
                } else {
                    unknown.append(part)
                }
            }
            return
        }
        unknown.append(t)
    }

    /// Executes apply.cmd line by line.
    func runCmd(_ text: String, elevated: Bool, unc: String) {
        var vars: [String: String] = [:]
        var errorlevel = 0
        func expand(_ s: String) -> String {
            var out = s
            for (k, v) in vars { out = out.replacingOccurrences(of: "%\(k)%", with: v) }
            return out.replacingOccurrences(of: "%errorlevel%", with: "\(errorlevel)")
        }
        for raw in text.components(separatedBy: "\r\n") where !raw.isEmpty {
            if raw == "@echo off" || raw.hasPrefix("rem ") { continue }
            if raw.hasPrefix("set \""), raw.hasSuffix("\"") {
                let body = raw.dropFirst(5).dropLast()
                let eq = body.firstIndex(of: "=")!
                vars[String(body[..<eq])] = String(body[body.index(after: eq)...])
                continue
            }
            if raw.hasPrefix(">") {
                // >"file" echo text   or   >>"file" echo text
                let append = raw.hasPrefix(">>")
                let rest = raw.dropFirst(append ? 2 : 1)
                guard rest.first == "\"", let close = rest.dropFirst().firstIndex(of: "\"") else { unknown.append(raw); continue }
                let path = expand(String(rest[rest.index(after: rest.startIndex)..<close]))
                let after = rest[rest.index(after: close)...]
                guard after.hasPrefix(" echo ") else { unknown.append(raw); continue }
                let content = expand(String(after.dropFirst(" echo ".count))) + "\r\n"
                guard path.hasPrefix(unc + "\\") else { unknown.append(raw); continue }
                if elevated && !elevatedSeesShare { continue }
                let name = String(path.dropFirst(unc.count + 1))
                if append { share[name, default: Data()].append(Data(content.utf8)) } else { share[name] = Data(content.utf8) }
                continue
            }
            if raw.hasPrefix("reg "), raw.hasSuffix(" >nul 2>&1") {
                errorlevel = reg(String(raw.dropLast(" >nul 2>&1".count)), elevated: elevated)
                continue
            }
            unknown.append(raw)
        }
    }

    static func tokens(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var q = false
        for ch in s {
            if ch == "\"" { q.toggle(); continue }
            if ch == " " && !q { if !cur.isEmpty { out.append(cur); cur = "" }; continue }
            cur.append(ch)
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    /// reg add/delete → exit code.
    func reg(_ cmd: String, elevated: Bool) -> Int {
        let t = SimHost.tokens(cmd)
        guard t.count >= 3, t[0] == "reg" else { unknown.append(cmd); return 1 }
        let key = t[2]
        if key.uppercased().hasPrefix("HKLM\\") && !elevated { return 1 } // access denied
        var name: String?
        var type: String?
        var data: String?
        var i = 3
        while i < t.count {
            switch t[i] {
            case "/v": name = t[i + 1]; i += 2
            case "/t": type = t[i + 1]; i += 2
            case "/d": data = t[i + 1]; i += 2
            case "/f": i += 1
            default: unknown.append(cmd); return 1
            }
        }
        let id = (key + "\\" + (name ?? "")).lowercased()
        if failing.contains(id) { return 1 }
        switch t[1] {
        case "add":
            guard let name, type == "REG_DWORD", let d = data.flatMap(UInt32.init) else { unknown.append(cmd); return 1 }
            set(key, name, .dword(d))
            return 0
        case "delete":
            if let name {
                guard registry[key.lowercased()]?[name.lowercased()] != nil else { return 1 }
                registry[key.lowercased()]?[name.lowercased()] = nil
            } else {
                guard keyExists(key) else { return 1 }
                let prefix = key.lowercased()
                registry = registry.filter { $0.key != prefix && !$0.key.hasPrefix(prefix + "\\") }
            }
            return 0
        default:
            unknown.append(cmd)
            return 1
        }
    }

    /// What `q.ps1` would produce: the facts from the fixture plus the registry values the script lists.
    func runReadScript(_ script: String) {
        if corruptRead {
            share[HostTuning.Files.readResult] = Data("{not json".utf8)
            share[HostTuning.Files.readDone] = Data()
            return
        }
        guard let qLine = script.components(separatedBy: "\r\n").first(where: { $0.hasPrefix("$Q = @(") }) else {
            unknown.append("no $Q in script"); return
        }
        let list = qLine.dropFirst("$Q = @(".count).dropLast()
        var values: [[String: Any]] = []
        for entry in list.components(separatedBy: "','") {
            let e = entry.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            let p = e.components(separatedBy: "|")
            guard p.count == 3 else { unknown.append(e); continue }
            let key = p[0] + "\\" + p[1].replacingOccurrences(of: "''", with: "'")
            let name = p[2]
            var o: [String: Any] = ["id": key + "\\" + name, "exists": false]
            switch get(key, name) {
            case .absent: break
            case .dword(let v): o["exists"] = true; o["kind"] = "DWord"; o["data"] = Int(Int32(bitPattern: v))
            case .string(let s): o["exists"] = true; o["kind"] = "String"; o["data"] = s
            case .other(let ty, let s): o["exists"] = true; o["kind"] = ty; o["data"] = s
            case .unreadable(let why): o["error"] = why
            }
            values.append(o)
        }
        var root = base
        root["values"] = values
        root["practice"] = script.contains("practice = $true")
        root["practiceRoot"] = keyExists(#"HKCU\Software\NaruSetupTest"#)
        let data = try! JSONSerialization.data(withJSONObject: root)
        share[HostTuning.Files.readResult] = data
        share[HostTuning.Files.readDone] = Data()
    }
}

/// Runs a flow against a SimHost: executes effects, delivers markers/timeouts, collects saved records.
final class Driver {
    let host: SimHost
    var flow: HostTuning.Flow
    var saved: [UUID: HostTuning.Record] = [:]
    var savedOrder: [HostTuning.Record] = []
    var facts: [HostTuning.Facts] = []
    var effects: [HostTuning.Flow.Effect] = []
    var reconnectRequested = false
    var finished = false
    /// Observation delivered when the flow requests a reconnect (nil: none).
    var reconnectObservation: HostTuning.SessionObservation?
    /// Called before each saveRecord (to check that the record is saved before the write runs).
    var registryAtSave: [[String: [String: (String, SimHost.VS)]]] = []

    init(host: SimHost, flow: HostTuning.Flow) {
        self.host = host
        self.flow = flow
    }

    func send(_ e: HostTuning.Flow.Event) {
        process(flow.handle(e))
    }

    func process(_ fx: [HostTuning.Flow.Effect]) {
        effects += fx
        var wait: (String, String?)?
        for f in fx {
            switch f {
            case .removeFiles(let names): for n in names { host.share[n] = nil }
            case .placeFiles(let files): for (k, v) in files { host.share[k] = v }
            case .run(let line): host.run(line, share: flow.share)
            case .showManual(let line): if host.manualUserRuns { host.run(line, share: flow.share) }
            case .waitForMarker(let name, _, let payload): wait = (name, payload)
            case .stopWaiting: wait = nil
            case .askUserToConfirmUAC: break
            case .requestReconnect: reconnectRequested = true
            case .saveRecord(let r):
                registryAtSave.append(host.registry)
                saved[r.id] = r
                savedOrder.append(r)
            case .saveFacts(let f): facts.append(f)
            case .showResult: break
            case .finished: finished = true
            }
        }
        if let (name, payload) = wait {
            if host.share[name] != nil {
                send(.markerSeen(name, payload: payload.flatMap { host.share[$0] }))
            } else {
                send(.timeout(name))
            }
        }
        if reconnectRequested, flow.step == .awaitingReconnect, let o = reconnectObservation {
            reconnectRequested = false
            send(.reconnected(o))
        }
    }
}
