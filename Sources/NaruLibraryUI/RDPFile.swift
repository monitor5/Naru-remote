import Foundation
import NaruCore

/// Reads and writes Microsoft `.rdp` files (`key:type:value` lines).
enum RDPFile {
    struct Entry: Equatable {
        /// Lower-cased, trimmed.
        var key: String
        /// `s` string, `i` integer, `b` binary.
        var type: Character
        var value: String
    }

    struct ImportResult {
        var profile: ConnectionProfile
        /// Keys we understood (mapped or deliberately neutral).
        var recognizedCount: Int
        /// Keys we dropped because Naru has no equivalent.
        var unknownCount: Int
        /// Things the user should know (e.g. "keyboard hook was requested").
        var remarks: [String]
        /// False when the file names no computer to connect to.
        var hasAddress: Bool
    }

    // MARK: - Text decoding

    /// `.rdp` files are UTF-16LE with a BOM when saved by Windows, UTF-8 from most
    /// other tools, and occasionally a legacy code page.
    static func decodeText(_ data: Data) -> String {
        let bytes = [UInt8](data.prefix(4))
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(decoding: data.dropFirst(3), as: UTF8.self)
        }
        if bytes.starts(with: [0xFF, 0xFE]) {
            return String(data: data.dropFirst(2), encoding: .utf16LittleEndian) ?? ""
        }
        if bytes.starts(with: [0xFE, 0xFF]) {
            return String(data: data.dropFirst(2), encoding: .utf16BigEndian) ?? ""
        }
        // UTF-16 without a BOM: ASCII text shows up as every other byte being zero.
        if data.count >= 4, data.count % 2 == 0 {
            let sample = [UInt8](data.prefix(64))
            let oddZeros = stride(from: 1, to: sample.count, by: 2).filter { sample[$0] == 0 }.count
            let evenZeros = stride(from: 0, to: sample.count, by: 2).filter { sample[$0] == 0 }.count
            if oddZeros > sample.count / 4, evenZeros == 0,
               let text = String(data: data, encoding: .utf16LittleEndian) {
                return text
            }
            if evenZeros > sample.count / 4, oddZeros == 0,
               let text = String(data: data, encoding: .utf16BigEndian) {
                return text
            }
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        // Korean Windows code page, then Western as the last resort (never fails).
        let cp949 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.dosKorean.rawValue)))
        if let text = String(data: data, encoding: cp949) { return text }
        return String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }

    // MARK: - Parsing

    static func parseEntries(_ text: String) -> [Entry] {
        var entries: [Entry] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let pieces = line.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard pieces.count == 3 else { continue }
            let key = pieces[0].trimmingCharacters(in: .whitespaces).lowercased()
            let typeText = pieces[1].trimmingCharacters(in: .whitespaces).lowercased()
            guard !key.isEmpty, typeText.count == 1, let type = typeText.first, "sib".contains(type) else { continue }
            entries.append(Entry(key: key, type: type, value: pieces[2].trimmingCharacters(in: .whitespaces)))
        }
        return entries
    }

    // MARK: - Import

    static func importProfile(contentsOf url: URL, base: ConnectionProfile = ConnectionProfile()) throws -> ImportResult {
        let data = try Data(contentsOf: url)
        return importProfile(data: data, name: url.deletingPathExtension().lastPathComponent, base: base)
    }

    static func importProfile(data: Data, name: String, base: ConnectionProfile = ConnectionProfile()) -> ImportResult {
        importProfile(text: decodeText(data), name: name, base: base)
    }

    static func importProfile(text: String, name: String, base: ConnectionProfile = ConnectionProfile()) -> ImportResult {
        var profile = base
        profile.name = name
        var recognized = 0
        var unknown = 0
        var remarks: [String] = []

        // Values that only make sense in combination are collected first.
        var fullAddress: String?
        var serverPort: Int?
        var username: String?
        var domain: String?
        var width: Int?
        var height: Int?
        var dynamicResolution: Bool?
        var smartSizing: Bool?
        var gatewayHost: String?
        var gatewayUsage: Int?
        var alternateShell: String?
        var shellDirectory: String?
        var remoteAppMode: Bool?
        var remoteAppProgram: String?
        var remoteAppName: String?
        var remoteAppCommand: String?
        var loadBalanceInfo: String?
        var kdcProxy: String?
        var drives: String?

        for entry in parseEntries(text) {
            let value = entry.value
            let number = Int(value)
            let flag = number.map { $0 != 0 }
            var known = true

            switch entry.key {
            case "full address": fullAddress = value
            case "server port": serverPort = number
            case "username": username = value
            case "domain": domain = value

            case "desktopwidth": width = number
            case "desktopheight": height = number
            case "screen mode id":
                if let number { profile.display.startFullScreen = (number == 2) }
            case "dynamic resolution": dynamicResolution = flag
            case "smart sizing": smartSizing = flag
            case "desktopscalefactor":
                if let number, (100...500).contains(number) { profile.display.remoteScalePercent = number }

            case "audiomode":
                switch number {
                case 0: profile.redirection.audioOutput = .local
                case 1: profile.redirection.audioOutput = .remote
                case 2: profile.redirection.audioOutput = .off
                default: break
                }
            case "audiocapturemode":
                if let flag { profile.redirection.microphone = flag }
            case "camerastoredirect":
                profile.redirection.camera = !value.isEmpty
            case "redirectclipboard":
                if let flag { profile.redirection.clipboard = flag }
            case "redirectprinters":
                if let flag { profile.redirection.printers = flag }
            case "redirectsmartcards":
                if let flag { profile.redirection.smartCards = flag }
            case "drivestoredirect": drives = value

            case "gatewayhostname": gatewayHost = value
            case "gatewayusagemethod": gatewayUsage = number
            case "gatewaycredentialssource":
                if number == 1 { remarks.append(L10n.importRemarkGatewaySmartCard) }
            case "gatewayprofileusagemethod":
                break
            case "promptcredentialonce":
                if let flag { profile.gateway.useSessionCredentials = flag }

            case "administrative session":
                if let flag { profile.security.adminSession = flag }
            case "autoreconnection enabled":
                if let flag { profile.security.autoReconnect = flag }
            case "autoreconnect max retries":
                if let number, number > 0 { profile.security.autoReconnectMaxRetries = number }

            case "connection type":
                switch number {
                case 1: profile.performance.network = .modem
                case 2, 3, 4: profile.performance.network = .broadband
                case 5: profile.performance.network = .wan
                case 6: profile.performance.network = .lan
                case 7: profile.performance.network = .auto
                default: break
                }
            case "networkautodetect", "bandwidthautodetect":
                break
            case "disable wallpaper":
                if let flag { profile.performance.wallpaper = !flag }
            case "allow font smoothing":
                if let flag { profile.performance.fontSmoothing = flag }
            case "disable themes":
                if let flag { profile.performance.themes = !flag }
            case "disable menu anims":
                if let flag { profile.performance.menuAnimations = !flag }
            case "disable full window drag":
                if let flag { profile.performance.windowDrag = !flag }
            case "allow desktop composition":
                if let flag { profile.performance.desktopComposition = flag }

            case "keyboardhook":
                // 1 = always send system keys to the remote, 2 = only in full screen.
                // Capturing needs the Accessibility permission, so it stays opt-in.
                if number == 1 || number == 2 { remarks.append(L10n.importRemarkKeyboardHook) }

            case "alternate shell": alternateShell = value
            case "shell working directory": shellDirectory = value
            case "remoteapplicationmode": remoteAppMode = flag
            case "remoteapplicationprogram": remoteAppProgram = value
            case "remoteapplicationname": remoteAppName = value
            case "remoteapplicationcmdline": remoteAppCommand = value
            case "loadbalanceinfo": loadBalanceInfo = value
            case "kdcproxyname": kdcProxy = value

            default:
                known = false
            }

            if known {
                recognized += 1
            } else if entry.key.contains("password") {
                // `password 51:b:` is a DPAPI blob only Windows can decrypt. Dropped silently.
            } else {
                unknown += 1
            }
        }

        // --- address -----------------------------------------------------------------
        var hasAddress = false
        if let fullAddress, let target = QuickConnectParser.parseHostPort(fullAddress) {
            profile.host = target.host
            profile.port = target.port ?? validPort(serverPort) ?? 3389
            hasAddress = true
        } else if let port = validPort(serverPort) {
            profile.port = port
        }

        // --- account -----------------------------------------------------------------
        if let username, !username.isEmpty {
            let account = QuickConnectParser.splitAccount(username)
            profile.username = account.username
            if !account.domain.isEmpty { profile.domain = account.domain }
        }
        if let domain, !domain.isEmpty, profile.domain.isEmpty || username?.contains("\\") != true {
            profile.domain = domain
        }

        // --- display -----------------------------------------------------------------
        let hasSize: Bool
        if let width, let height, (200...8192).contains(width), (200...8192).contains(height) {
            profile.display.fixedWidth = width
            profile.display.fixedHeight = height
            hasSize = true
        } else {
            hasSize = false
        }
        switch dynamicResolution {
        case .some(true): profile.display.sizing = .followWindow
        case .some(false): profile.display.sizing = hasSize ? .fixed : profile.display.sizing
        case .none: if smartSizing == true, hasSize { profile.display.sizing = .fixed }
        }

        // --- gateway -----------------------------------------------------------------
        if let gatewayHost, !gatewayHost.isEmpty {
            if let target = QuickConnectParser.parseHostPort(gatewayHost) {
                profile.gateway.host = target.host
                profile.gateway.port = target.port ?? 443
            } else {
                profile.gateway.host = gatewayHost
            }
        }
        if let gatewayUsage {
            // 1 = always, 2 = only when a direct connection fails; 0, 3, 4 = not used.
            profile.gateway.enabled = (gatewayUsage == 1 || gatewayUsage == 2) && !profile.gateway.host.isEmpty
            profile.gateway.bypassWhenDirect = (gatewayUsage == 2)
        }

        // --- things that become extra FreeRDP options -----------------------------------
        var extras: [String] = []
        if let alternateShell, !alternateShell.isEmpty {
            extras.append(option("/shell:", alternateShell))
            if let shellDirectory, !shellDirectory.isEmpty {
                extras.append(option("/shell-dir:", shellDirectory))
            }
        }
        // `/app:` and `/kerberos:` take comma-separated sub-options: a comma in a value from the
        // file would add sub-options of its own (e.g. `pkcs11-module:<library>`), so such a value
        // is refused.
        if let remoteAppProgram, !remoteAppProgram.isEmpty, remoteAppMode != false, remoteAppProgram.contains(",") {
            remarks.append(L10n.importRemarkUnsafeValue("remoteapplicationprogram"))
        } else if let remoteAppProgram, !remoteAppProgram.isEmpty, remoteAppMode != false {
            var value = "program:" + remoteAppProgram
            if let remoteAppName, !remoteAppName.isEmpty, !remoteAppName.contains(",") {
                value += ",name:" + remoteAppName
            }
            if let remoteAppCommand, !remoteAppCommand.isEmpty, !remoteAppCommand.contains(",") {
                value += ",cmd:" + remoteAppCommand
            }
            extras.append(option("/app:", value))
        }
        if let loadBalanceInfo, !loadBalanceInfo.isEmpty {
            extras.append(option("/load-balance-info:", loadBalanceInfo))
        }
        if let kdcProxy, kdcProxy.contains(",") {
            remarks.append(L10n.importRemarkUnsafeValue("kdcproxyname"))
        } else if let kdcProxy, !kdcProxy.isEmpty {
            extras.append(option("/kerberos:kdc-url:", kdcProxy))
        }
        if !extras.isEmpty {
            let existing = profile.extraArguments.trimmingCharacters(in: .whitespacesAndNewlines)
            profile.extraArguments = ([existing] + extras).filter { !$0.isEmpty }.joined(separator: "\n")
        }

        // --- notes -------------------------------------------------------------------
        if let drives, !drives.isEmpty {
            let note = L10n.importNoteDrives(drives)
            profile.notes = profile.notes.isEmpty ? note : profile.notes + "\n" + note
            remarks.append(L10n.importRemarkDrives)
        }

        return ImportResult(profile: profile, recognizedCount: recognized, unknownCount: unknown,
                            remarks: remarks, hasAddress: hasAddress)
    }

    private static func validPort(_ port: Int?) -> Int? {
        guard let port, QuickConnectParser.portRange.contains(port) else { return nil }
        return port
    }

    /// One extra argument. `ConnectionArguments.splitExtraArguments` has no escape
    /// character, so embedded quotes are removed and the value is quoted when it has spaces.
    private static func option(_ prefix: String, _ value: String) -> String {
        let clean = value.replacingOccurrences(of: "\"", with: "")
        return clean.contains(where: \.isWhitespace) ? "\(prefix)\"\(clean)\"" : prefix + clean
    }

    // MARK: - Export

    /// What Windows writes: UTF-16LE with a BOM (keeps non-ASCII account names intact in mstsc).
    static func exportData(_ profile: ConnectionProfile) -> Data {
        var data = Data([0xFF, 0xFE])
        data.append(exportText(profile).data(using: .utf16LittleEndian) ?? Data())
        return data
    }

    static func exportText(_ profile: ConnectionProfile) -> String {
        var lines: [String] = []
        func s(_ key: String, _ value: String) { lines.append("\(key):s:\(value)") }
        func i(_ key: String, _ value: Int) { lines.append("\(key):i:\(value)") }
        func b(_ key: String, _ value: Bool) { i(key, value ? 1 : 0) }

        // --- address and account ----------------------------------------------------
        let host = profile.host.trimmingCharacters(in: .whitespaces)
        let bracketed = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        s("full address", profile.port == 3389 ? bracketed : "\(bracketed):\(profile.port)")
        i("server port", profile.port)
        if profile.domain.isEmpty || profile.username.contains("@") || profile.username.isEmpty {
            s("username", profile.username)
        } else {
            s("username", profile.domain + "\\" + profile.username)
        }
        s("domain", profile.domain)

        // --- display ----------------------------------------------------------------
        let display = profile.display
        i("screen mode id", display.startFullScreen ? 2 : 1)
        i("desktopwidth", display.fixedWidth)
        i("desktopheight", display.fixedHeight)
        b("dynamic resolution", display.sizing == .followWindow)
        b("smart sizing", display.sizing == .fixed)
        if display.remoteScalePercent != 0 { i("desktopscalefactor", display.remoteScalePercent) }

        // --- devices ----------------------------------------------------------------
        let redirection = profile.redirection
        switch redirection.audioOutput {
        case .local: i("audiomode", 0)
        case .remote: i("audiomode", 1)
        case .off: i("audiomode", 2)
        }
        b("audiocapturemode", redirection.microphone)
        s("camerastoredirect", redirection.camera ? "*" : "")
        b("redirectclipboard", redirection.clipboard)
        b("redirectprinters", redirection.printers)
        b("redirectsmartcards", redirection.smartCards)
        // Mac folders have no Windows drive letter, so shared folders are not exported.
        s("drivestoredirect", "")

        // --- gateway ----------------------------------------------------------------
        let gateway = profile.gateway
        let gatewayHost = gateway.host.trimmingCharacters(in: .whitespaces)
        s("gatewayhostname", gatewayHost.isEmpty || gateway.port == 443 ? gatewayHost : "\(gatewayHost):\(gateway.port)")
        i("gatewayusagemethod", gateway.enabled && !gatewayHost.isEmpty ? (gateway.bypassWhenDirect ? 2 : 1) : 0)
        i("gatewaycredentialssource", 0)
        i("gatewayprofileusagemethod", 1)
        b("promptcredentialonce", gateway.useSessionCredentials)

        // --- session ----------------------------------------------------------------
        let security = profile.security
        b("administrative session", security.adminSession)
        b("autoreconnection enabled", security.autoReconnect)
        i("autoreconnect max retries", max(1, security.autoReconnectMaxRetries))

        // --- experience -------------------------------------------------------------
        let performance = profile.performance
        switch performance.network {
        case .modem: i("connection type", 1)
        case .broadband: i("connection type", 4)
        case .wan: i("connection type", 5)
        case .lan: i("connection type", 6)
        case .auto: i("connection type", 7)
        }
        b("networkautodetect", performance.network == .auto)
        b("bandwidthautodetect", performance.network == .auto)
        b("disable wallpaper", !performance.wallpaper)
        b("allow font smoothing", performance.fontSmoothing)
        b("disable themes", !performance.themes)
        b("disable menu anims", !performance.menuAnimations)
        b("disable full window drag", !performance.windowDrag)
        b("allow desktop composition", performance.desktopComposition)

        if profile.keyboard.captureSystemShortcuts { i("keyboardhook", 1) }

        // --- extra FreeRDP options that have an .rdp spelling --------------------------
        for argument in ConnectionArguments.splitExtraArguments(profile.extraArguments) {
            if let value = strip(argument, "/shell:") {
                s("alternate shell", value)
            } else if let value = strip(argument, "/shell-dir:") {
                s("shell working directory", value)
            } else if let value = strip(argument, "/load-balance-info:") {
                s("loadbalanceinfo", value)
            } else if let value = strip(argument, "/kerberos:kdc-url:"), !value.contains(",") {
                s("kdcproxyname", value)
            } else if let value = strip(argument, "/app:") {
                var program: String?
                var name: String?
                var command: String?
                for part in value.split(separator: ",") {
                    if let v = strip(String(part), "program:") { program = v }
                    else if let v = strip(String(part), "name:") { name = v }
                    else if let v = strip(String(part), "cmd:") { command = v }
                }
                if let program {
                    i("remoteapplicationmode", 1)
                    s("remoteapplicationprogram", program)
                    if let name { s("remoteapplicationname", name) }
                    if let command { s("remoteapplicationcmdline", command) }
                }
            }
        }

        return lines.joined(separator: "\r\n") + "\r\n"
    }

    private static func strip(_ text: String, _ prefix: String) -> String? {
        guard text.count > prefix.count,
              text.range(of: prefix, options: [.caseInsensitive, .anchored]) != nil else { return nil }
        return String(text.dropFirst(prefix.count))
    }
}
