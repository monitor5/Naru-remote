import Foundation

/// Turns a profile into FreeRDP command line options (the syntax of `xfreerdp`).
/// Passwords are deliberately not part of the result; they are handed to the engine
/// through a separate call so they never need escaping.
public enum ConnectionArguments {
    public static func build(for profile: ConnectionProfile) -> [String] {
        var args: [String] = []

        // --- target ------------------------------------------------------------------
        let host = profile.host.trimmingCharacters(in: .whitespaces)
        // Bracket bare IPv6 literals so the port separator stays unambiguous.
        let needsBrackets = host.contains(":") && !host.hasPrefix("[")
        args.append("/v:\(needsBrackets ? "[\(host)]" : host)")
        args.append("/port:\(profile.port)")

        // --- security ----------------------------------------------------------------
        let security = profile.security
        if security.certificatePolicy == .ignore {
            args.append("/cert:ignore")
        }
        if security.adminSession { args.append("/admin") }
        if security.restrictedAdmin { args.append("/restricted-admin") }
        args.append(security.autoReconnect ? "+auto-reconnect" : "-auto-reconnect")
        if security.autoReconnect {
            args.append("/auto-reconnect-max-retries:\(max(1, security.autoReconnectMaxRetries))")
        }

        // --- graphics ----------------------------------------------------------------
        let perf = profile.performance
        args.append("/bpp:32")
        switch perf.codec {
        // codec → what the server is offered (measured per value: codec-verification.md)
        case .auto, .av1:
            args.append("/gfx:AVC444:on,AVC420:on,HEVC:on,progressive:on,RFX:on")
        case .hevc:
            // HEVC 4:2:0 only (no HEVC 4:4:4 flag), AVC444 not asked for. RDPGFX 10.x cannot
            // refuse AVC444, so a server without HEVC may still send AVC444v2.
            args.append("/gfx:AVC444:off,AVC420:on,HEVC:i420,progressive:on,RFX:on")
        case .avc444:
            args.append("/gfx:AVC444:on,AVC420:on,HEVC:off,progressive:on,RFX:on")
        case .avc420:
            // the facade turns this into RDPGFX 8.1 (naru_codec_apply_policy): a true 4:2:0 session
            args.append("/gfx:AVC444:off,AVC420:on,HEVC:off,progressive:on,RFX:on")
        case .progressive:
            // HEVC:off is needed: FreeRDP offers HEVC by default (measured: without it a
            // server that has HEVC sends HEVC 4:2:0 in this mode)
            args.append("/gfx:AVC444:off,AVC420:off,HEVC:off,progressive:on,RFX:on")
        case .legacy:
            args.append("-gfx")
        }
        // AV1 (Naru's own option, taken by the facade, naru_codec.c): auto = offered only when
        // it will not stutter (hardware decoder, or software at desktops up to 2560×1600);
        // never for a host whose AV1 failed before (HostCodecMemory).
        let av1Failed = HostCodecMemory.shared.avoidsAV1(host: profile.host, port: profile.port)
        switch perf.codec {
        case .av1: args.append(av1Failed ? "/naru-av1:auto" : "/naru-av1:on")
        case .auto: args.append(av1Failed ? "/naru-av1:off" : "/naru-av1:auto")
        default: args.append("/naru-av1:off")
        }
        args.append("/network:\(perf.network.rawValue)")
        // /network:auto resets the experience flags, so these must follow it.
        args.append(flag("wallpaper", perf.wallpaper))
        args.append(flag("fonts", perf.fontSmoothing))
        args.append(flag("themes", perf.themes))
        args.append(flag("menu-anims", perf.menuAnimations))
        args.append(flag("window-drag", perf.windowDrag))
        args.append(flag("aero", perf.desktopComposition))
        // Always explicit: with the option absent FreeRDP still advertises UDP but without
        // soft-sync, which can stall the connection for the 3 s UDP handshake timeout.
        args.append(perf.udpTransport ? "/multitransport:udp" : "/multitransport:tcp-only")

        // --- display -----------------------------------------------------------------
        if profile.display.sizing == .followWindow {
            args.append("+dynamic-resolution")
        }

        // --- gateway -----------------------------------------------------------------
        let gw = profile.gateway
        if gw.enabled, !gw.host.trimmingCharacters(in: .whitespaces).isEmpty {
            // `/gateway:` is a comma-separated list: a comma or quote in the host (an imported
            // file) must not add sub-options. The gateway is kept, not skipped: a bad name fails
            // to connect, while skipping it would silently connect directly.
            let gwHost = gw.host.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: ",", with: "_").replacingOccurrences(of: "\"", with: "_")
            var parts = ["g:\(gwHost):\(gw.port)"]
            switch gw.transport {
            case .auto: parts.append("type:auto")
            case .http: parts.append("type:http")
            case .rpc: parts.append("type:rpc")
            }
            parts.append("usage-method:\(gw.bypassWhenDirect ? "detect" : "direct")")
            args.append("/gateway:" + parts.joined(separator: ","))
        }

        // --- redirection -------------------------------------------------------------
        let redir = profile.redirection
        if redir.clipboard {
            args.append(redir.clipboardFiles ? "+clipboard" : "/clipboard:files-to:off")
        } else {
            args.append("-clipboard")
        }
        switch redir.audioOutput {
        case .local:
            // format:1 = WAVE_FORMAT_PCM only (audio.md: verified against the local server and
            // the real Windows host); without it AAC is negotiated when both sides have it.
            args.append(redir.uncompressedAudio ? "/sound:sys:mac,format:1" : "/sound:sys:mac")
            args.append("/audio-mode:redirect")
        case .remote:
            args.append("/audio-mode:server")
        case .off:
            args.append("/audio-mode:none")
        }
        if redir.microphone { args.append(redir.uncompressedAudio ? "/microphone:sys:mac,format:1" : "/microphone:sys:mac") }
        if redir.camera { args.append("/dvc:rdpecam") }
        if redir.printers { args.append("/printer") }
        if redir.smartCards { args.append("/smartcard") }
        args.append(contentsOf: driveArguments(for: redir))

        // --- USB devices (urbdrc; needs libusb-1.0.0.dylib in the bundle, else a no-op) ---
        if let usb = profile.usb.commandLineOption { args.append(usb) }

        // --- keyboard ----------------------------------------------------------------
        let kb = profile.keyboard
        var kbdParts: [String] = []
        if kb.remoteLayout != 0 {
            kbdParts.append("layout:0x" + String(kb.remoteLayout, radix: 16))
        }
        if kb.koreanKeyboardType {
            // Korean 103/106-key keyboard: the server then honours the Hangul / Hanja keys.
            kbdParts.append("type:8")
            kbdParts.append("subtype:6")
            if kb.remoteLayout == 0 { kbdParts.append("layout:0x412") }
        }
        if kb.useMacInputMethod { kbdParts.append("unicode:on") }
        for part in kbdParts {
            args.append("/kbd:\(part)")
        }

        // --- user supplied extras (last, so they win) ---------------------------------
        args.append(contentsOf: splitExtraArguments(profile.extraArguments))
        return args
    }

    static func flag(_ name: String, _ on: Bool) -> String {
        (on ? "+" : "-") + name
    }

    /// Drive name as sent to the server, which shows it as "<name> on <Mac name>".
    /// MS-RDPEFS leaves the encoding of the name ambiguous (FreeRDP sends UTF-8, the spec says
    /// "Unicode") and FreeRDP turns spaces and `: < > " / \\ |` into `_`, so only ASCII
    /// letters, digits, `-` and `_` are kept (other runs become one `_`), at most 32 characters.
    /// Empty when nothing usable is left (e.g. an all-Korean name).
    public static func sanitizedDriveName(_ name: String) -> String {
        var out = ""
        for scalar in name.unicodeScalars {
            let v = scalar.value
            let keep = (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
                || scalar == "-" || scalar == "_"
            if keep {
                out.unicodeScalars.append(scalar)
            } else if !out.isEmpty, !out.hasSuffix("_") {
                out.append("_")
            }
        }
        while out.hasSuffix("_") { out.removeLast() }
        return String(out.prefix(32))
    }

    /// The name Windows will show for each shared folder (in order): the sanitized name, else
    /// the sanitized folder name, else "Mac"; duplicates get "_2", "_3", ...
    public static func driveNames(for folders: [SharedFolder]) -> [String] {
        var used = Set<String>()
        return folders.map { folder in
            var base = sanitizedDriveName(folder.name)
            if base.isEmpty { base = sanitizedDriveName(((folder.path as NSString).expandingTildeInPath as NSString).lastPathComponent) }
            if base.isEmpty { base = "Mac" }
            var name = base
            var n = 2
            while used.contains(name.lowercased()) {
                name = String(base.prefix(29)) + "_\(n)"
                n += 1
            }
            used.insert(name.lowercased())
            return name
        }
    }

    /// Why a shared folder cannot be shared right now.
    public enum SharedFolderProblem: Sendable, Equatable {
        /// The path does not exist (deleted, renamed, or its disk is not connected).
        case missing
        /// The path is a file, not a folder.
        case notAFolder
        /// The path contains a `"`, which FreeRDP's option parser cannot carry.
        case unsupportedPath
    }

    /// Checks a shared folder on this Mac (no access to its contents, so no privacy prompt).
    public static func problem(with folder: SharedFolder) -> SharedFolderProblem? {
        let path = (folder.path as NSString).expandingTildeInPath
        if path.isEmpty { return .missing }
        if path.contains("\"") { return .unsupportedPath }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return .missing }
        return isDir.boolValue ? nil : .notAFolder
    }

    /// Shared folders that will not be shared if the profile connects now, with the reason.
    /// The session layer shows these instead of skipping them silently.
    public static func unavailableSharedFolders(in redir: RedirectionSettings) -> [(SharedFolder, SharedFolderProblem)] {
        redir.folders.compactMap { folder in problem(with: folder).map { (folder, $0) } }
    }

    /// `/drive:` options. Folders with a problem are left out: FreeRDP would skip them anyway,
    /// and when the path is missing it may swap name and path (a drive name that happens to be a
    /// folder of the working directory would then be shared instead).
    static func driveArguments(for redir: RedirectionSettings) -> [String] {
        var args: [String] = []
        let names = driveNames(for: redir.folders)
        for (folder, name) in zip(redir.folders, names) {
            guard problem(with: folder) == nil else { continue }
            var path = (folder.path as NSString).expandingTildeInPath
            if path.count > 1, path.hasSuffix("/") { path.removeLast() }
            // FreeRDP splits option values at commas; a quoted value keeps them.
            if path.contains(",") { path = "\"" + path + "\"" }
            args.append("/drive:\(name),\(path)")
        }
        if redir.externalDrives {
            // Engine patch 0005: local, browsable volumes under /Volumes, now and when mounted
            // later (never the start-up disk or network shares).
            args.append("/drive:hotplug,*")
        }
        return args
    }

    /// Splits on whitespace and newlines, honouring double quotes:
    /// `/timezone:"Korea Standard Time" +fonts` → 2 arguments.
    public static func splitExtraArguments(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        for ch in text {
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch.isWhitespace && !inQuotes {
                if !current.isEmpty {
                    result.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
