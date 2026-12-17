import Foundation

/// Everything needed to open one remote desktop. Passwords are never stored here —
/// they live in the Keychain, keyed by `id`.
public struct ConnectionProfile: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    /// Display name. Empty means "show the host".
    public var name: String
    public var host: String
    public var port: Int
    public var username: String
    public var domain: String

    /// Folder shown in the library sidebar. Empty means ungrouped.
    public var group: String
    public var tags: [String]
    public var notes: String
    public var isFavorite: Bool
    public var lastConnected: Date?

    public var display: DisplaySettings
    public var gateway: GatewaySettings
    public var redirection: RedirectionSettings
    public var keyboard: KeyboardSettings
    public var performance: PerformanceSettings
    public var security: SecuritySettings
    /// USB device redirection (MS-RDPEUSB). Kept beside `redirection` so older saved
    /// libraries without the key still decode.
    public var usb: USBRedirectionSettings

    /// Extra FreeRDP command line options, one per line or space separated
    /// (e.g. `/timezone:"Korea Standard Time" +fonts`). Applied last.
    public var extraArguments: String

    public init(
        id: UUID = UUID(),
        name: String = "",
        host: String = "",
        port: Int = 3389,
        username: String = "",
        domain: String = ""
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.domain = domain
        self.group = ""
        self.tags = []
        self.notes = ""
        self.isFavorite = false
        self.lastConnected = nil
        self.display = DisplaySettings()
        self.gateway = GatewaySettings()
        self.redirection = RedirectionSettings()
        self.keyboard = KeyboardSettings()
        self.performance = PerformanceSettings()
        self.security = SecuritySettings()
        self.usb = USBRedirectionSettings()
        self.extraArguments = ""
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? host : trimmed
    }

    /// `host` or `host:port` when the port is not the default.
    public var address: String {
        port == 3389 ? host : "\(host):\(port)"
    }

    // Decoding tolerates missing keys so older saved libraries keep loading.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 3389
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        domain = try c.decodeIfPresent(String.self, forKey: .domain) ?? ""
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? ""
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        lastConnected = try c.decodeIfPresent(Date.self, forKey: .lastConnected)
        display = try c.decodeIfPresent(DisplaySettings.self, forKey: .display) ?? .init()
        gateway = try c.decodeIfPresent(GatewaySettings.self, forKey: .gateway) ?? .init()
        redirection = try c.decodeIfPresent(RedirectionSettings.self, forKey: .redirection) ?? .init()
        keyboard = try c.decodeIfPresent(KeyboardSettings.self, forKey: .keyboard) ?? .init()
        performance = try c.decodeIfPresent(PerformanceSettings.self, forKey: .performance) ?? .init()
        security = try c.decodeIfPresent(SecuritySettings.self, forKey: .security) ?? .init()
        usb = (try? c.decodeIfPresent(USBRedirectionSettings.self, forKey: .usb)) ?? .init()
        extraArguments = try c.decodeIfPresent(String.self, forKey: .extraArguments) ?? ""
    }
}

// MARK: - Display

public struct DisplaySettings: Codable, Hashable, Sendable {
    public enum Sizing: String, Codable, CaseIterable, Sendable {
        /// Remote resolution follows the window (Display Control channel).
        case followWindow
        /// Fixed remote resolution; the picture is scaled to fit the window.
        case fixed
    }

    public var sizing: Sizing = .followWindow
    public var fixedWidth: Int = 1920
    public var fixedHeight: Int = 1080
    /// Open the session in full screen.
    public var startFullScreen: Bool = false
    /// Use every physical pixel of a Retina display (remote scale 200 %). When off the
    /// remote desktop is rendered at point resolution and upscaled — a quarter of the
    /// bandwidth.
    public var useRetinaResolution: Bool = true
    /// Adaptive Retina: with Retina on, the session follows the display it is on (2x on a
    /// Retina screen, 1x on a standard one) and steps down to point resolution while the
    /// link or the decoder cannot keep up, then steps back up when it recovers.
    public var adaptiveRetina: Bool = true
    /// Remote UI scale in percent. 0 = automatic (matches the Mac display).
    public var remoteScalePercent: Int = 0
    /// Bilinear filtering when the picture is scaled (off = nearest neighbour).
    public var smoothScaling: Bool = true

    /// One window (today's behaviour) or the per-display layout in `monitors`.
    public enum MonitorMode: String, Codable, CaseIterable, Sendable {
        case single
        case multi
    }
    public var monitorMode: MonitorMode = .single
    /// The multi-monitor layout: which Mac displays the session occupies and how. Displays are
    /// remembered by UUID; absent ones are handled by the session (see MonitorPlan).
    public var monitors: [MonitorEntry] = []
    /// Use the strips beside the camera housing of a notched built-in display (full screen,
    /// single or multi-monitor). Off: the remote monitor on that panel ends below the housing,
    /// like macOS full screen.
    public var useNotchArea: Bool = false

    /// Multi-monitor is in effect: multi mode, follow-window sizing, at least one entry.
    public var usesMultipleMonitors: Bool {
        monitorMode == .multi && sizing == .followWindow && !monitors.isEmpty
    }

    public init() {}

    // Tolerates missing keys so profiles saved by older versions keep loading.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sizing = try c.decodeIfPresent(Sizing.self, forKey: .sizing) ?? .followWindow
        fixedWidth = try c.decodeIfPresent(Int.self, forKey: .fixedWidth) ?? 1920
        fixedHeight = try c.decodeIfPresent(Int.self, forKey: .fixedHeight) ?? 1080
        startFullScreen = try c.decodeIfPresent(Bool.self, forKey: .startFullScreen) ?? false
        useRetinaResolution = try c.decodeIfPresent(Bool.self, forKey: .useRetinaResolution) ?? true
        adaptiveRetina = try c.decodeIfPresent(Bool.self, forKey: .adaptiveRetina) ?? true
        remoteScalePercent = try c.decodeIfPresent(Int.self, forKey: .remoteScalePercent) ?? 0
        smoothScaling = try c.decodeIfPresent(Bool.self, forKey: .smoothScaling) ?? true
        monitorMode = (try? c.decodeIfPresent(MonitorMode.self, forKey: .monitorMode)) ?? .single
        // An entry that cannot be read is dropped, not the whole profile.
        monitors = ((try? c.decodeIfPresent([FailableDecodable<MonitorEntry>].self, forKey: .monitors)) ?? [])
            .compactMap(\.value)
        useNotchArea = try c.decodeIfPresent(Bool.self, forKey: .useNotchArea) ?? false
    }
}

/// One remote monitor of a multi-monitor layout.
public struct MonitorEntry: Codable, Hashable, Identifiable, Sendable {
    public enum Form: String, Codable, CaseIterable, Sendable {
        /// Borderless, covering the whole display (or one column of it, see `columns`).
        case fullScreen
        /// An ordinary titled, resizable window on that display; resizing it resizes the
        /// remote monitor.
        case window
    }

    public var id: UUID
    /// CGDisplayCreateUUIDFromDisplayID of the Mac display.
    public var displayUUID: String
    /// The display's name when the entry was saved (shown while the display is absent).
    public var displayName: String
    public var form: Form
    /// Full screen only: the display is split into this many side-by-side remote monitors
    /// (1...3), e.g. a 4K panel as two 1920-point-wide monitors.
    public var columns: Int
    /// Window only: content size in points; nil = two thirds of the display.
    public var windowWidth: Double?
    public var windowHeight: Double?
    /// The remote primary monitor (taskbar). Exactly one entry should have it; the session
    /// repairs a layout that has none or several.
    public var isPrimary: Bool

    public init(id: UUID = UUID(), displayUUID: String, displayName: String = "", form: Form = .fullScreen,
                columns: Int = 1, windowWidth: Double? = nil, windowHeight: Double? = nil, isPrimary: Bool = false) {
        self.id = id
        self.displayUUID = displayUUID
        self.displayName = displayName
        self.form = form
        self.columns = columns
        self.windowWidth = windowWidth
        self.windowHeight = windowHeight
        self.isPrimary = isPrimary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        displayUUID = try c.decode(String.self, forKey: .displayUUID)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        form = (try? c.decodeIfPresent(Form.self, forKey: .form)) ?? .fullScreen
        columns = min(3, max(1, try c.decodeIfPresent(Int.self, forKey: .columns) ?? 1))
        windowWidth = try c.decodeIfPresent(Double.self, forKey: .windowWidth)
        windowHeight = try c.decodeIfPresent(Double.self, forKey: .windowHeight)
        isPrimary = try c.decodeIfPresent(Bool.self, forKey: .isPrimary) ?? false
    }
}

/// Decodes an element or yields nil, so one bad array element does not fail the array.
struct FailableDecodable<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

// MARK: - Gateway

public struct GatewaySettings: Codable, Hashable, Sendable {
    public enum Transport: String, Codable, CaseIterable, Sendable {
        case auto, http, rpc
    }

    public var enabled: Bool = false
    public var host: String = ""
    public var port: Int = 443
    public var transport: Transport = .auto
    /// Reuse the desktop credentials for the gateway.
    public var useSessionCredentials: Bool = true
    public var username: String = ""
    public var domain: String = ""
    /// Connect directly (skip the gateway) when the desktop is reachable.
    public var bypassWhenDirect: Bool = false

    public init() {}
}

// MARK: - Redirection

public struct SharedFolder: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID = UUID()
    /// Name shown in Windows Explorer.
    public var name: String
    /// Absolute local path.
    public var path: String

    public init(name: String, path: String) {
        self.name = name
        self.path = path
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        path = try c.decode(String.self, forKey: .path)
    }
}

public struct RedirectionSettings: Codable, Hashable, Sendable {
    public enum AudioOutput: String, Codable, CaseIterable, Sendable {
        /// Play remote sound on this Mac.
        case local
        /// Leave sound on the remote computer.
        case remote
        case off
    }

    public var clipboard: Bool = true
    /// Allow copying files through the clipboard.
    public var clipboardFiles: Bool = true
    public var audioOutput: AudioOutput = .local
    public var microphone: Bool = false
    public var camera: Bool = false
    public var printers: Bool = false
    public var smartCards: Bool = false
    public var folders: [SharedFolder] = []
    /// Share external / removable drives (USB disks, SD cards, mounted disk images) that are
    /// connected now and that get connected during the session — Windows' "Drives that I plug
    /// in later". Needs engine patch 0005 (upstream FreeRDP would share the whole start-up disk).
    public var externalDrives: Bool = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clipboard = try c.decodeIfPresent(Bool.self, forKey: .clipboard) ?? true
        clipboardFiles = try c.decodeIfPresent(Bool.self, forKey: .clipboardFiles) ?? true
        audioOutput = (try? c.decodeIfPresent(AudioOutput.self, forKey: .audioOutput)) ?? .local
        microphone = try c.decodeIfPresent(Bool.self, forKey: .microphone) ?? false
        camera = try c.decodeIfPresent(Bool.self, forKey: .camera) ?? false
        printers = try c.decodeIfPresent(Bool.self, forKey: .printers) ?? false
        smartCards = try c.decodeIfPresent(Bool.self, forKey: .smartCards) ?? false
        // An entry that cannot be read is dropped, not the whole profile.
        folders = ((try? c.decodeIfPresent([FailableDecodable<SharedFolder>].self, forKey: .folders)) ?? [])
            .compactMap(\.value)
        externalDrives = try c.decodeIfPresent(Bool.self, forKey: .externalDrives) ?? false
    }
}

// MARK: - USB redirection

/// One USB device the user picked for a profile. urbdrc selects devices by vendor:product,
/// so every attached device with the same pair is redirected; serial and location are kept
/// to recognise the device in the picker and to show it as absent / present.
public struct USBDeviceSelection: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID = UUID()
    public var vendorID: UInt16
    public var productID: UInt16
    /// USB serial number string, empty if the device has none.
    public var serial: String = ""
    /// Name shown in the picker ("Vendor Product" from the device's strings).
    public var name: String = ""

    public init(vendorID: UInt16, productID: UInt16, serial: String = "", name: String = "") {
        self.vendorID = vendorID
        self.productID = productID
        self.serial = serial
        self.name = name
    }

    /// `vvvv:pppp` in lower-case hex, the form `/usb:id:` takes.
    public var idString: String {
        String(format: "%04x:%04x", vendorID, productID)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        vendorID = try c.decode(UInt16.self, forKey: .vendorID)
        productID = try c.decode(UInt16.self, forKey: .productID)
        serial = try c.decodeIfPresent(String.self, forKey: .serial) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
    }
}

public struct USBRedirectionSettings: Codable, Hashable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Sendable {
        case off
        /// The devices in `devices` — at connect time, and when plugged in during the session.
        case selected
    }

    public var mode: Mode = .off
    public var devices: [USBDeviceSelection] = []
    /// Also redirect any other device plugged in while the session runs (urbdrc `auto`;
    /// FreeRDP keeps HID, mass storage, audio, smart-card readers and hubs local).
    public var redirectNewDevices: Bool = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = (try? c.decodeIfPresent(Mode.self, forKey: .mode)) ?? .off
        devices = (try c.decodeIfPresent([FailableDecodable<USBDeviceSelection>].self, forKey: .devices) ?? [])
            .compactMap(\.value)
        redirectNewDevices = try c.decodeIfPresent(Bool.self, forKey: .redirectNewDevices) ?? false
    }

    /// The `/usb:` option for FreeRDP, or nil when nothing is redirected.
    public var commandLineOption: String? {
        guard mode != .off else { return nil }
        var parts: [String] = []
        var seen = Set<String>()
        let ids = devices.map(\.idString).filter { seen.insert($0).inserted }
        if !ids.isEmpty { parts.append("id:" + ids.joined(separator: "#")) }
        if redirectNewDevices { parts.append("auto") }
        return parts.isEmpty ? nil : "/usb:" + parts.joined(separator: ",")
    }
}

// MARK: - Keyboard

public struct KeyboardSettings: Codable, Hashable, Sendable {
    public enum CommandKey: String, Codable, CaseIterable, Sendable {
        /// ⌘C/V/X/A/Z/… become Ctrl shortcuts; other ⌘ combos act as the Windows key.
        case smart
        /// ⌘ is always Ctrl.
        case control
        /// ⌘ is always the Windows key.
        case windows
    }

    /// Which Mac key (if any) is sent to Windows as a dedicated IME key.
    public enum IMEKeySource: String, Codable, CaseIterable, Sendable {
        case none
        case rightCommand
        case rightOption
        case capsLock
        case rightControl
    }

    public var commandKey: CommandKey = .smart
    /// Mac key sent as 한/영 (VK_HANGUL).
    public var hangulKey: IMEKeySource = .none
    /// Mac key sent as 한자 (VK_HANJA).
    public var hanjaKey: IMEKeySource = .none
    /// Announce a Korean 103/106 keyboard to the server so the IME keys work.
    public var koreanKeyboardType: Bool = false
    /// Send text composed by the Mac input method (e.g. Hangul typed with the macOS
    /// IME) as Unicode instead of raw key presses.
    public var useMacInputMethod: Bool = false
    /// Capture ⌘Tab, ⌘Space, Mission Control keys… while the session has focus
    /// (needs the Accessibility permission).
    public var captureSystemShortcuts: Bool = false
    /// Windows keyboard layout id (e.g. 0x412 Korean). 0 = let the server decide.
    public var remoteLayout: UInt32 = 0

    public init() {}
}

// MARK: - Performance

public struct PerformanceSettings: Codable, Hashable, Sendable {
    public enum Codec: String, Codable, CaseIterable, Sendable {
        /// H.264 4:4:4 when the server offers it, with automatic fallback.
        case auto
        /// H.264 4:2:0 only (less bandwidth, softer text).
        case avc420
        /// No H.264: progressive / RemoteFX only.
        case progressive
        /// Legacy bitmap updates (no graphics pipeline).
        case legacy
    }

    public enum Network: String, Codable, CaseIterable, Sendable {
        case auto, lan, wan, broadband, modem
    }

    public var codec: Codec = .auto
    public var network: Network = .auto
    public var wallpaper: Bool = true
    public var fontSmoothing: Bool = true
    public var themes: Bool = true
    public var menuAnimations: Bool = false
    public var windowDrag: Bool = true
    public var desktopComposition: Bool = true
    /// Experimental UDP transport (MS-RDPEUDP). Needs a build with WITH_RDPEUDP.
    public var udpTransport: Bool = false

    /// Client-side frame interpolation: generated in-between frames make a slow server
    /// (15–30 fps) look smoother. Costs at least one source frame of extra latency while
    /// the picture is moving; static content is always shown unmodified.
    public enum FrameInterpolation: String, Codable, CaseIterable, Sendable {
        case off
        /// As many generated frames as the display can show (e.g. 30 → 60, or → 120 on ProMotion).
        case auto
        case x2, x3, x4

        /// Output frames per source frame; nil = decided from the display refresh rate.
        public var multiplier: Int? {
            switch self {
            case .off: return 1
            case .auto: return nil
            case .x2: return 2
            case .x3: return 3
            case .x4: return 4
            }
        }
    }
    public var frameInterpolation: FrameInterpolation = .off

    public init() {}

    // Tolerates missing keys so profiles saved by older versions keep loading.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        codec = try c.decodeIfPresent(Codec.self, forKey: .codec) ?? .auto
        network = try c.decodeIfPresent(Network.self, forKey: .network) ?? .auto
        wallpaper = try c.decodeIfPresent(Bool.self, forKey: .wallpaper) ?? true
        fontSmoothing = try c.decodeIfPresent(Bool.self, forKey: .fontSmoothing) ?? true
        themes = try c.decodeIfPresent(Bool.self, forKey: .themes) ?? true
        menuAnimations = try c.decodeIfPresent(Bool.self, forKey: .menuAnimations) ?? false
        windowDrag = try c.decodeIfPresent(Bool.self, forKey: .windowDrag) ?? true
        desktopComposition = try c.decodeIfPresent(Bool.self, forKey: .desktopComposition) ?? true
        udpTransport = try c.decodeIfPresent(Bool.self, forKey: .udpTransport) ?? false
        frameInterpolation = try c.decodeIfPresent(FrameInterpolation.self, forKey: .frameInterpolation) ?? .off
    }
}

// MARK: - Security

public struct SecuritySettings: Codable, Hashable, Sendable {
    public enum CertificatePolicy: String, Codable, CaseIterable, Sendable {
        /// Ask the first time, remember, warn when it changes.
        case ask
        /// Accept anything silently (lab machines only).
        case ignore
    }

    public var certificatePolicy: CertificatePolicy = .ask
    /// Connect to the console / admin session (`mstsc /admin`).
    public var adminSession: Bool = false
    /// Restricted Admin mode (credentials are not sent to the server).
    public var restrictedAdmin: Bool = false
    public var autoReconnect: Bool = true
    public var autoReconnectMaxRetries: Int = 20

    public init() {}
}
