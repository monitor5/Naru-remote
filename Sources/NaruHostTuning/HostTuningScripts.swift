import Foundation
import NaruCore

// Generators for what runs on the remote PC.
//
// Read: `q.ps1` is piped into Windows PowerShell 5.1 through stdin (`type … | powershell -Command -`),
// so no script file is executed and the execution policy is never involved. In that mode PowerShell
// runs each line as it arrives, so every statement of the script is complete on ONE line (checked by
// tests), and the script is pure ASCII (stdin is read in the console code page, e.g. CP949).
// It only reads, and writes `q.json` (UTF-8, no BOM) then an empty `q.done` into the share.
//
// Write: only reg.exe (`reg add` / `reg delete`), in `apply.cmd` run elevated from the share, or typed
// directly (fallback). Markers: `apply.started`, per-value exit codes in `apply.log`, `apply.done`.

extension HostTuning {
    public enum Files {
        public static let readScript = "q.ps1"
        public static let readResult = "q.json"
        public static let readDone = "q.done"
        public static let readOutput = "q.out"
        public static let applyScript = "apply.cmd"
        public static let applyStarted = "apply.started"
        public static let applyLog = "apply.log"
        public static let applyDone = "apply.done"
        /// Every file the flow may leave in the share (cleared before each step).
        public static let all = [readScript, readResult, readDone, readOutput, applyScript, applyStarted, applyLog, applyDone]
            + (1...9).map { "direct\($0).done" }
    }

    static func uncShare(_ share: String) -> String { #"\\tsclient\"# + share }

    // MARK: Read

    public static func readScript(practice: Bool) -> String { readScript(practice: practice, share: shareName) }

    public static func readScript(practice: Bool, share: String) -> String {
        let refs = readRefs(practice: practice)
        let list = refs.map { "'\($0.hive.rawValue)|\(psQuote($0.key))|\(psQuote($0.name))'" }.joined(separator: ",")
        let s = psQuote(uncShare(share))
        let lines: [String] = [
            "# Naru remote PC check (read only). Writes q.json and q.done to the Naru-Setup share.",
            "$ErrorActionPreference = 'SilentlyContinue'",
            "$S = '\(s)'",
            "$R = [ordered]@{ schema = 1; practice = $\(practice ? "true" : "false") }",
            "$E = New-Object System.Collections.ArrayList",
            "function T($n, $b) { try { & $b } catch { [void]$E.Add($n + ': ' + $_.Exception.Message) } }",
            "$HK = @{ HKLM = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', 'Registry64'); HKCU = [Microsoft.Win32.RegistryKey]::OpenBaseKey('CurrentUser', 'Registry64') }",
            "T 'time' { $R.now = (Get-Date).ToUniversalTime().ToString('o') }",
            "T 'os' { $cv = $HK.HKLM.OpenSubKey('SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion'); $R.os = [ordered]@{ edition = $cv.GetValue('EditionID'); product = $cv.GetValue('ProductName'); display = $cv.GetValue('DisplayVersion'); build = $cv.GetValue('CurrentBuild'); ubr = $cv.GetValue('UBR'); installation = $cv.GetValue('InstallationType') } }",
            "T 'boot' { $R.lastBoot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('o') }",
            "T 'computer' { $cs = Get-CimInstance Win32_ComputerSystem; $R.computer = [ordered]@{ name = $env:COMPUTERNAME; partOfDomain = [bool]$cs.PartOfDomain; domain = [string]$cs.Domain; memory = [uint64]$cs.TotalPhysicalMemory; pcSystemType = [int]$cs.PCSystemType } }",
            "T 'join' { $j = [ordered]@{}; dsregcmd /status | ForEach-Object { if ($_ -match '^\\s*(AzureAdJoined|EnterpriseJoined|DomainJoined)\\s*:\\s*(\\w+)') { $j[$matches[1]] = ($matches[2] -eq 'YES') } }; $R.join = $j }",
            "T 'mdm' { $p = @(); $k = $HK.HKLM.OpenSubKey('SOFTWARE\\Microsoft\\Enrollments'); if ($k -ne $null) { foreach ($n in $k.GetSubKeyNames()) { $e = $k.OpenSubKey($n); if ($e -ne $null) { $v = [string]$e.GetValue('ProviderID'); if ($v -ne '') { $p += $v } } } }; $R.mdm = [ordered]@{ providers = @($p) } }",
            "T 'user' { $id = [Security.Principal.WindowsIdentity]::GetCurrent(); $g = @(whoami /groups /fo csv /nh | ForEach-Object { ($_ -split '\",\"')[2] }); $R.user = [ordered]@{ name = $id.Name; elevated = (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator); adminMember = ($g -contains 'S-1-5-32-544') } }",
            "T 'cpu' { $R.cpus = @(Get-CimInstance Win32_Processor | ForEach-Object { [ordered]@{ name = ([string]$_.Name).Trim(); cores = [int]$_.NumberOfCores; threads = [int]$_.NumberOfLogicalProcessors } }) }",
            "T 'gpu' { $R.gpus = @(Get-CimInstance Win32_VideoController | ForEach-Object { [ordered]@{ name = [string]$_.Name; vendor = [string]$_.AdapterCompatibility; driver = [string]$_.DriverVersion; pnp = [string]$_.PNPDeviceID } }) }",
            "T 'battery' { $b = @(Get-CimInstance Win32_Battery); $R.battery = [ordered]@{ present = ($b.Count -gt 0); onBattery = (@($b | Where-Object { $_.BatteryStatus -eq 1 }).Count -gt 0) } }",
            "T 'events' { $R.events = @(@(foreach ($i in 162, 170) { Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-RemoteDesktopServices-RdpCoreTS/Operational'; Id = $i } -MaxEvents 3 -ErrorAction SilentlyContinue }) | ForEach-Object { [ordered]@{ id = $_.Id; time = $_.TimeCreated.ToUniversalTime().ToString('o'); props = @($_.Properties | ForEach-Object { [string]$_.Value }) } }) }",
            "T 'firewall' { $R.firewall = @(Get-NetFirewallRule -Name 'RemoteDesktop-UserMode-In-UDP', 'RemoteDesktop-UserMode-In-TCP' -ErrorAction SilentlyContinue | ForEach-Object { [ordered]@{ name = $_.Name; display = $_.DisplayName; enabled = ([string]$_.Enabled -eq 'True'); action = [string]$_.Action; profile = [string]$_.Profile } }) }",
            "T 'practice' { $R.practiceRoot = ($HK.HKCU.OpenSubKey('\(psQuote(practiceRoot))') -ne $null) }",
            "$Q = @(\(list))",
            "$V = New-Object System.Collections.ArrayList",
            "foreach ($q in $Q) { $p = $q.Split('|'); $o = [ordered]@{ id = ($p[0] + '\\' + $p[1] + '\\' + $p[2]); exists = $false }; try { $k = $HK[$p[0]].OpenSubKey($p[1]); if ($k -ne $null) { if ($k.GetValueNames() -contains $p[2]) { $o.exists = $true; $o.kind = [string]$k.GetValueKind($p[2]); $d = $k.GetValue($p[2], $null, 'DoNotExpandEnvironmentNames'); if ($d -is [array]) { $o.data = ($d -join ' ') } else { $o.data = $d } }; $k.Close() } } catch { $o.error = $_.Exception.Message }; [void]$V.Add($o) }",
            "$R.values = @($V)",
            "$R.errors = @($E)",
            "$U = New-Object System.Text.UTF8Encoding($false)",
            "[IO.File]::WriteAllText($S + '\\\(Files.readResult)', (ConvertTo-Json -InputObject $R -Depth 6 -Compress), $U)",
            "[IO.File]::WriteAllText($S + '\\\(Files.readDone)', '', $U)",
            "exit",
        ]
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// Single quotes inside a PowerShell single-quoted string are doubled.
    static func psQuote(_ s: String) -> String { s.replacingOccurrences(of: "'", with: "''") }

    /// Win+R line that runs the read script (not elevated). Its console output goes to `q.out`.
    public static func readRunLine(share: String) -> RunLine {
        let unc = uncShare(share)
        return RunLine(text: "cmd /c type \(unc)\\\(Files.readScript) | powershell -NoProfile -Command - > \(unc)\\\(Files.readOutput) 2>&1",
                       elevated: false, marker: Files.readDone)
    }

    // MARK: Write

    /// `reg add` / `reg delete` for one change. A ref with an empty name deletes the whole key
    /// (only used for the practice root).
    public static func regCommand(_ change: Change) -> String? {
        let key = "\"\(change.ref.keyPath)\""
        switch change.to {
        case .absent:
            if change.ref.name.isEmpty { return "reg delete \(key) /f" }
            return "reg delete \(key) /v \(change.ref.name) /f"
        case .dword(let v):
            return "reg add \(key) /v \(change.ref.name) /t REG_DWORD /d \(v) /f"
        case .string, .other, .unreadable:
            return nil // never written
        }
    }

    public static func applyPlan(changes: [Change], share: String, practice: Bool) -> ApplyPlan {
        let effective = changes.filter { !$0.isNoOp && regCommand($0) != nil }
        let unc = uncShare(share)
        let elevated = effective.contains { $0.ref.hive == .hklm }

        var cmd: [String] = [
            "@echo off",
            "rem Naru: registry changes you approved. Only reg.exe; exit codes go to apply.log.",
            "set \"S=\(unc)\"",
            ">\"%S%\\\(Files.applyStarted)\" echo started",
            ">\"%S%\\\(Files.applyLog)\" echo naru-apply 1",
        ]
        var regs: [String] = []
        for c in effective {
            let line = regCommand(c)!
            regs.append(line)
            cmd.append(line + " >nul 2>&1")
            let op = c.to == .absent ? "delete" : "add"
            cmd.append(">>\"%S%\\\(Files.applyLog)\" echo \(op) %errorlevel% \(c.ref.id)")
        }
        cmd.append(">\"%S%\\\(Files.applyDone)\" echo done")
        let cmdText = cmd.joined(separator: "\r\n") + "\r\n"

        let primary = RunLine(text: "cmd /c \(unc)\\\(Files.applyScript)", elevated: elevated, marker: Files.applyDone)
        let direct = directLines(regs, share: share, elevated: elevated)

        var human = "\(Files.applyScript) (\(elevated ? "run as administrator" : "run as you")):\n"
        human += cmd.joined(separator: "\n")
        return ApplyPlan(files: [Files.applyScript: Data(cmdText.utf8)],
                         runLines: effective.isEmpty ? [] : [primary],
                         directLines: direct,
                         commandText: human,
                         regCommands: regs,
                         changes: effective)
    }

    /// `cmd /c reg … & reg …` lines of at most 259 characters, each ending with a marker write when
    /// it still fits (the marker may not arrive if an elevated process cannot see the share).
    static func directLines(_ regs: [String], share: String, elevated: Bool) -> [RunLine] {
        guard !regs.isEmpty else { return [] }
        let prefix = "cmd /c "
        var groups: [[String]] = []
        var current: [String] = []
        for r in regs {
            let candidate = current + [r]
            let text = prefix + candidate.joined(separator: " & ")
            if text.count <= runLineLimit || current.isEmpty {
                current = candidate
            } else {
                groups.append(current)
                current = [r]
            }
        }
        if !current.isEmpty { groups.append(current) }
        return groups.enumerated().map { i, g in
            let base = prefix + g.joined(separator: " & ")
            let markerName = "direct\(i + 1).done"
            let withMarker = base + " & echo.>\(uncShare(share))\\\(markerName)"
            if withMarker.count <= runLineLimit {
                return RunLine(text: withMarker, elevated: elevated, marker: markerName)
            }
            return RunLine(text: base, elevated: elevated, marker: nil)
        }
    }

    /// Parses `apply.log`: value id → reg.exe exit code (0 = success).
    public static func parseApplyLog(_ data: Data) -> [String: Int] {
        let text = String(decoding: data, as: UTF8.self)
        var out: [String: Int] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let parts = raw.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 2)
            guard parts.count == 3, parts[0] == "add" || parts[0] == "delete", let code = Int(parts[1]) else { continue }
            out[String(parts[2])] = code
        }
        return out
    }
}
