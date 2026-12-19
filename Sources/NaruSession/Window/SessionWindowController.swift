import AppKit
import AVFoundation
import NaruCore
import NaruHostTuning
import NaruRender
import NaruEngine
import SwiftUI

/// Escape-hatch shortcuts (⌃⌥⌘ + key) work whatever has focus.
/// Escape hatches run here, on the main thread, before anything reaches the engine (whose input
/// is queued), so they work even while the protocol thread is stuck.
final class SessionWindow: NSWindow {
    var localShortcutHandler: ((NSEvent) -> Bool)?
    /// Green button / Window ▸ Enter Full Screen: the controller's borderless full screen
    /// instead of a native full-screen Space (⌥-click on the green button still zooms).
    var fullScreenToggleHandler: (() -> Void)?

    // A borderless window refuses key/main status by default.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, let handler = localShortcutHandler, handler(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func toggleFullScreen(_ sender: Any?) {
        if let handler = fullScreenToggleHandler { handler() } else { super.toggleFullScreen(sender) }
    }
}

/// One session window: the desktop view, overlays, prompts, and the session lifecycle
/// (connect → auto-reconnect → disconnected → Reconnect creates a fresh engine session).
@MainActor
final class SessionWindowController: NSWindowController, NSWindowDelegate, RDPSessionDelegate, DesktopViewHost {
    /// The session id (`ActiveSession.id`).
    let id = UUID()
    private(set) var profile: ConnectionProfile
    private(set) var phase: SessionPhase = .connecting

    var onPhaseChange: ((SessionWindowController) -> Void)?
    var onClose: ((SessionWindowController) -> Void)?

    // Credentials for this window (in memory only).
    private var username: String
    private var domain: String
    private var password: String?
    private var gatewayPassword: String?
    private var pendingSaves: [CredentialsToSave] = []

    let renderer: MetalRenderer
    let desktopView: MetalDesktopView
    private let overlayModel = OverlayModel()
    private let overlayHost: OverlayHostingView
    private let hudModel = HUDModel()
    private let hudHost: NSHostingView<HUDView>
    private var hintHost: NSView?
    private var hintShown = false
    /// The escape UI: connection bar, hint, ⌃⌥⌘ actions (SessionChrome/).
    let chrome = SessionChromeController()
    private let noticeModel = NoticeModel()
    /// Remote PC optimization / HEVC setup inside this session (HostSetup/, hostsetup-runtime.md).
    lazy var hostSetup = HostSetupController(owner: self)
    /// Settings the optimizer changed for this connection (connection info).
    private let optimizerAdjusted: [String]
    private let noticeHost: NSHostingView<NoticeView>

    // Borderless full screen (single monitor; chrome.md §5).
    private struct SavedWindowState {
        var frame: NSRect
        var styleMask: NSWindow.StyleMask
        var collectionBehavior: NSWindow.CollectionBehavior
        var tabbingMode: NSWindow.TabbingMode
        var autosaveName: String
        weak var tabSibling: NSWindow?
    }
    private var savedWindow: SavedWindowState?
    private var fullScreenDisplayUUID: String?
    private var screenObserver: NSObjectProtocol?
    /// App deactivation stops the clipboard poll (perf2.md: idle wake-ups).
    private var appInactiveObserver: NSObjectProtocol?
    /// Session-only overrides from the bar's menu (the profile is not changed).
    private var notchOverride: Bool?
    private var captureOverride: Bool?
    /// ⌃⌥⌘⎋: system shortcuts stay on the Mac until the session view is clicked again.
    private var captureSuspended = false
    private var mouseDownMonitor: Any?
    private var gradeTimer: Timer?
    private var preflightTask: Task<Void, Never>?
    private var reenterFullScreenOnDeminiaturize = false

    // Steady presentation while the link flaps (no dim on/off, no title/bar flicker).
    /// Times auto-reconnects started (last 30 s).
    private var reconnectStarts: [CFTimeInterval] = []
    /// The engine says connected but the overlay is kept until the first new frame is on
    /// screen, and (unstable link) until the connection has lasted `stableAfter` seconds.
    private var revealTimer: Timer?
    private static let unstableWindow: CFTimeInterval = 30
    private static let stableAfter: CFTimeInterval = 10
    private static let reconnectHold: CFTimeInterval = 2.5
    private static let firstFrameTimeout: CFTimeInterval = 3
    private var isUnstable: Bool {
        let now = CACurrentMediaTime()
        return reconnectStarts.filter { now - $0 < Self.unstableWindow }.count >= 2
    }

    private var session: RDPSession?
    private var state: SessionState = .idle
    private var hasConnectedOnce = false
    private var lastStatus = ""
    private var isClosing = false
    /// liveness: automatic fresh-session retries after a network failure (reset on connect)
    private var networkRetries = 0
    private var networkRetryTimer: Timer?
    private var capturingShortcuts = false
    private var keyUpMonitor: Any?
    private var activeSheet: NSWindow?

    // Dynamic resolution.
    private var remoteSize: (width: Int, height: Int) = (0, 0)
    private var requestedDisplay: RemoteDisplay?
    private var lastRequested: RemoteDisplay?
    private var resizeReadyAt: CFTimeInterval?
    private var resizeTimer: Timer?
    private var canResizeTimer: Timer?
    // Adaptive Retina (see `adaptiveRetinaTick`).
    private var adaptiveTimer: Timer?
    private var retinaDemoted = false
    private var adaptiveBadTicks = 0
    private var adaptiveGoodTicks = 0
    private var adaptiveLastSwitch: CFTimeInterval = 0
    private static let resizeDebounce: TimeInterval = 0.6
    private static let resizeAfterCaps: CFTimeInterval = 0.6

    // Large desktops vs H.264 (chrome.md "H.264 envelope"): Windows picks H.264 per connection
    // from the connect-time size; a live resize of an H.264 connection beyond the envelope
    // ends the session. So such changes reconnect quietly with the new size instead.
    /// The current connection's connect-time desktop (every monitor) was inside the H.264
    /// envelope and the profile allows H.264: it may be an H.264 session.
    private var h264Session = false
    /// When the wanted size last changed (window resized, display changed).
    private var lastSizeChange: CFTimeInterval = 0
    private var lastModeSwitch: CFTimeInterval = -100
    /// Codec failure fallback (noteVideoCodec, codec-verification.md): failures seen at the last
    /// 2 s tick, graphics-channel closes seen, time of the last recovery reconnect.
    var codecFailuresSeen: UInt64 = 0
    var gfxClosedSeen: UInt32 = 0
    var lastCodecRecovery: CFTimeInterval = -1000
    /// The next connect is a deliberate display-mode reconnect: no overlay, no phase change,
    /// the last frame stays on screen.
    private var quietConnect = false
    private static let modeSwitchSettle: CFTimeInterval = 1.0
    private static let modeSwitchMinInterval: CFTimeInterval = 3.0

    // Multi-monitor (multimon.md §8 B5): this window shows the remote primary monitor, one
    // MonitorWindowController per other monitor.
    /// The profile's layout is wanted (⌃⌥⌘D turns it off / on for this session).
    private var multiWanted = false
    /// Windows are laid out per remote monitor.
    private(set) var multiActive = false
    private(set) var monitorPlan: MonitorPlan?
    private(set) var plannedLayout: RemoteLayout?
    private(set) var serverLayout: ServerMonitorLayout?
    private(set) var monitorWindows: [Int: MonitorWindowController] = [:]
    /// Stable view keys per slot ("entry#column").
    private var slotKeys: [String: Int] = [:]
    private var keyForSlot: [UInt32: Int] = [:]
    private(set) var primaryKey: Int?
    private var displayObserver: DisplayArrangementObserver?
    private var layoutTimeout: Timer?
    private var collapseTimer: Timer?
    private var relayoutTimer: Timer?
    private var revealWindowsTimer: Timer?
    /// ⌃⌥⌘F in multi mode: every monitor as a window (or back to the profile's forms).
    private var formOverride: MonitorEntry.Form?
    /// Windowed monitors: current content sizes and displays the user moved them to.
    private var windowSizes: [UUID: (width: Double, height: Double)] = [:]
    private var windowDisplay: [UUID: String] = [:]
    /// The server showed it keeps one desktop: stay in one window for this connection.
    private var serverIsSingle = false
    /// "All displays": the display that gets the remote primary monitor (the one the session
    /// window was on when the layout was entered; nil → the built-in panel).
    private var allPrimaryUUID: String?
    /// The session has keyboard focus in one of its windows (focus moving between them is not
    /// a focus loss for the remote).
    private var sessionFocused = false
    private var hudLastViewCounts: [Int: UInt64] = [:]
    /// Multi-monitor: the frame of this window's monitor when it is full screen (a display, its
    /// part below the camera housing, or one column of a split display).
    private var multiFullScreenFrame: NSRect?
    /// The window's frame autosave name, suspended while it is a windowed monitor.
    private var multiAutosaveName: String?
    private var lastCursor: RemoteCursorState = .systemDefault
    private var hudLastViewTime: CFTimeInterval = 0
    private var sendRetryTimer: Timer?
    /// Windows are being placed by the session (their screen changes are not user moves).
    private var placingWindows = false

    // Colour / HDR presentation (hdr.md §3.3).
    /// The stream can be presented as HDR (engine colour path ≥ SDR_GAMUT), with hysteresis:
    /// on at once, off only after it stayed off for `hdrOffDelay` (a stream restart must not flip
    /// the layers).
    private(set) var hdrStream = false
    private var hdrOffTimer: Timer?
    private static let hdrOffDelay: TimeInterval = 1.0

    // Clipboard and HUD.
    private var clipboardTimer: Timer?
    private var lastChangeCount = NSPasteboard.general.changeCount
    private var hudTimer: Timer?
    private var hudLast: (time: CFTimeInterval, stats: FrameStats.Snapshot)?
    private var occluded = false

    // MARK: - init

    init?(request: SessionRequest) {
        guard let renderer = MetalRenderer() else { return nil }
        self.renderer = renderer
        // Optimizer (optimizer.md §9): with "adjust automatically" on, connect with the goal's
        // effective settings (performance + large-desktop policy); the stored profile is unchanged.
        let optimized = HostSetupController.effective(for: request.profile)
        profile = NaruOptimizer.applying(optimized, to: request.profile)
        optimizerAdjusted = optimized.adjusted
        username = request.profile.username
        domain = request.profile.domain
        password = request.password
        gatewayPassword = request.gatewayPassword
        renderer.setSmoothScaling(request.profile.display.smoothScaling)
        // Renderer track: client-side frame interpolation from the profile (off by default).
        renderer.setFrameInterpolation(InterpolationMode(multiplier: NaruOptimizer.applying(optimized, to: request.profile).performance.frameInterpolation.multiplier))
        desktopView = MetalDesktopView(renderer: renderer, keyboard: request.profile.keyboard)
        overlayHost = OverlayHostingView(rootView: OverlayView(model: overlayModel))
        overlayHost.isShowingCard = { [weak overlayModel] in overlayModel.map { $0.phase != .hidden } ?? false }
        hudHost = NSHostingView(rootView: HUDView(model: hudModel))
        noticeHost = NSHostingView(rootView: NoticeView(model: noticeModel))

        let window = SessionWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .preferred
        window.tabbingIdentifier = "naru.session"
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.contentMinSize = NSSize(width: 480, height: 320)
        window.backgroundColor = .black
        window.title = request.profile.displayName
        super.init(window: window)
        window.delegate = self
        window.localShortcutHandler = { [weak self] event in self?.handleLocalShortcutEvent(event) ?? false }
        window.fullScreenToggleHandler = { [weak self] in self?.perform(.toggleFullScreen) }

        buildContent(in: window)
        installTitlebarMenu(in: window)
        placeWindow(window)

        desktopView.host = self
        overlayModel.onCancel = { [weak self] in self?.closeSession() }
        overlayModel.onClose = { [weak self] in self?.closeSession() }
        overlayModel.onReconnect = { [weak self] in self?.reconnect() }
        overlayModel.onLeaveFullScreen = { [weak self] in
            guard let self else { return }
            if self.multiActive { self.toggleMultiFullScreen() } else { self.setBorderlessFullScreen(false) }
        }

        chrome.model.host = request.profile.displayName
        chrome.model.captureOn = request.profile.keyboard.captureSystemShortcuts
        chrome.model.multiMonitorAvailable = request.profile.display.usesMultipleMonitors
        renderer.onDesktopShown = { [weak self] keys in self?.desktopShown(keys) }
        chrome.onAction = { [weak self] action in self?.perform(action) }
        chrome.attach(window: window, topInset: 0, fullScreen: false)
        updateChromeModel()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.screensChanged() } }
        // While another app is in front nothing here can be pasted into the session: no poll.
        // Becoming key again (app activation included) checks changeCount once and restarts it.
        appInactiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.clipboardTimer?.invalidate()
                self?.clipboardTimer = nil
            }
        }
        // ⌃⌥⌘⎋ lasts until the session is clicked (a click on the bar does not count).
        mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.captureSuspended, let w = event.window, self.isSessionWindow(w),
                  !self.chrome.isPointerOverChrome(window: w, pointInWindow: event.locationInWindow)
            else { return event }
            self.captureSuspended = false
            self.desktopViewFocusChanged(true)
            return event
        }

        // macOS does not deliver keyUp to the first responder while ⌘ is held: route it.
        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            guard let self, let w = event.window, event.modifierFlags.contains(.command),
                  let view = self.view(in: w), w.firstResponder === view else { return event }
            view.keyUp(with: event)
            return nil
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func buildContent(in window: NSWindow) {
        let content = NSView(frame: window.contentRect(forFrameRect: window.frame))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.cgColor

        desktopView.frame = content.bounds
        desktopView.autoresizingMask = [.width, .height]
        content.addSubview(desktopView)

        overlayHost.frame = content.bounds
        overlayHost.autoresizingMask = [.width, .height]
        content.addSubview(overlayHost)

        hudHost.translatesAutoresizingMaskIntoConstraints = false
        hudHost.isHidden = true
        content.addSubview(hudHost)
        noticeHost.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(noticeHost)
        NSLayoutConstraint.activate([
            hudHost.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            hudHost.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor, constant: 10),
            // below the connection bar (34 pt + margins)
            noticeHost.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            noticeHost.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor, constant: 52),
            noticeHost.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -40),
        ])
        window.contentView = content
        window.initialFirstResponder = desktopView
    }

    private func placeWindow(_ window: NSWindow) {
        let d = profile.display
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var size = NSSize(width: min(1280, visible.width * 0.85), height: min(800, visible.height * 0.85))
        if d.sizing == .fixed {
            let scale = d.useRetinaResolution ? (screen?.backingScaleFactor ?? 2) : 1
            size = NSSize(width: CGFloat(d.fixedWidth) / scale, height: CGFloat(d.fixedHeight) / scale)
            size.width = min(size.width, visible.width)
            size.height = min(size.height, visible.height - 28)
        }
        window.setContentSize(size)
        window.center()
        // Per-profile autosave (only the first window of a profile gets the name).
        _ = window.setFrameAutosaveName("NaruSession-\(profile.id.uuidString)")
    }

    // MARK: - title bar menu

    private var actionsMenu = NSMenu()

    /// The title-bar "⋯" menu: the bar's buttons plus its "…" menu, built from the same
    /// ChromeAction lists every time it opens (titles, availability and check marks included).
    private func installTitlebarMenu(in window: NSWindow) {
        actionsMenu = NSMenu()

        let image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: L10n.actionsMenu)
            ?? NSImage()
        let button = NSButton(image: image, target: self, action: #selector(showActionsMenu(_:)))
        button.isBordered = false
        button.bezelStyle = .accessoryBarAction
        button.toolTip = L10n.actionsMenu
        button.setAccessibilityLabel(L10n.actionsMenu)

        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 36, height: 28))
        button.frame = NSRect(x: 6, y: 3, width: 24, height: 22)
        holder.addSubview(button)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = holder
        accessory.layoutAttribute = .trailing
        window.addTitlebarAccessoryViewController(accessory)
    }

    @objc private func showActionsMenu(_ sender: NSButton) {
        rebuildActionsMenu()
        actionsMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    func rebuildActionsMenu() {
        let menu = actionsMenu
        menu.removeAllItems()
        let model = chrome.model
        let sections = [ChromeAction.barButtons] + ChromeAction.moreMenuSections
        for (index, section) in sections.enumerated() {
            let actions = section.filter(model.isAvailable)
            guard !actions.isEmpty else { continue }
            if index > 0, !menu.items.isEmpty { menu.addItem(.separator()) }
            for action in actions {
                let title = ChromeL10n.title(action, fullScreen: isFullScreen, multi: model.multiMonitorActive)
                let item = NSMenuItem(title: title, action: #selector(menuPerform(_:)), keyEquivalent: action.keyEquivalent ?? "")
                if action.keyEquivalent != nil { item.keyEquivalentModifierMask = [.control, .option, .command] }
                item.representedObject = action.rawValue
                item.target = self
                if action.isToggle || action == .hideBar { item.state = model.isOn(action) ? .on : .off }
                menu.addItem(item)
            }
        }
    }

    /// Titles of the title-bar menu as it would open now (tests).
    func actionsMenuTitlesForTest() -> [String] {
        rebuildActionsMenu()
        return actionsMenu.items.map { $0.isSeparatorItem ? "—" : ($0.state == .on ? "✓ " : "") + $0.title }
    }

    @objc private func menuPerform(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let action = ChromeAction(rawValue: raw) else { return }
        // pin / bar visibility live in the chrome controller; it forwards the rest to perform(_:)
        if action == .hideBar || action == .togglePin { chrome.model.perform(action) } else { perform(action) }
    }

    // MARK: - local shortcuts

    func handleLocalShortcutEvent(_ event: NSEvent) -> Bool {
        guard desktopView.translator.isLocalShortcut(keyCode: event.keyCode,
                                                     modifierFlags: event.modifierFlags.rawValue)
        else { return false }
        return performLocalShortcut(keyCode: event.keyCode)
    }

    func performLocalShortcut(keyCode: UInt16) -> Bool {
        guard let action = ChromeAction.forShortcut(keyCode: keyCode) else { return false }
        perform(action)
        return true
    }

    /// Every action of the bar, its menu, the title-bar menu and the ⌃⌥⌘ shortcuts. Never
    /// waits for the engine (input is queued; resize goes through the debounced path).
    func perform(_ action: ChromeAction) {
        guard !isClosing else { return }
        lastActionForTest = action
        switch action {
        case .toggleFullScreen:
            if multiActive { toggleMultiFullScreen() } else { setBorderlessFullScreen(!isFullScreen) }
        case .minimize:
            if multiActive {
                // Several borderless windows cannot be miniaturised (measured no-op): hide the
                // app instead (Dock icon / ⌘Tab brings every window back, Dock and menu bar
                // return at once).
                NSApp.hide(nil)
                return
            }
            // A borderless window cannot be miniaturised (measured: miniaturize(_:) is a no-op).
            // Leave full screen first and come back to it when the window is restored.
            if isFullScreen {
                setBorderlessFullScreen(false)
                reenterFullScreenOnDeminiaturize = true
            }
            window?.miniaturize(nil)
        case .toggleDisplays:
            guard profile.display.usesMultipleMonitors else {
                NSSound.beep()
                noticeModel.post(L10n.monitorLayoutUnavailable, symbol: "rectangle.split.2x1", duration: 6)
                return
            }
            if multiActive { leaveMulti(userInitiated: true) } else { enterMultiFromSingle() }
        case .showLibrary: SessionHub.shared.showLibrary?()
        case .toggleHUD: toggleHUD()
        case .disconnect: closeSession()
        case .reconnect: reconnect()
        case .releaseKeyboard:
            captureSuspended = true
            stopShortcutCapture()
            noticeModel.post(L10n.keyboardReleased, symbol: "keyboard", duration: 4)
        case .sendCtrlAltDel:
            guard let s = inputSession else { NSSound.beep(); return }
            let codes: [UInt32] = [0x1D, 0x38, 0x153] // LCtrl, LAlt, Delete (E0 53)
            s.send(codes.map { .scancode($0, down: true, isRepeat: false) }
                + codes.reversed().map { .scancode($0, down: false, isRepeat: false) })
        case .toggleNotchArea:
            notchOverride = !useNotchArea
            if multiActive {
                relayout(reason: "notch")
            } else if isFullScreen, let screen = window?.screen {
                applyFullScreenFrame(on: screen)
            }
            updateChromeModel()
        case .toggleShortcutCapture:
            captureOverride = !captureShortcuts
            captureSuspended = false
            if captureShortcuts, sessionFocused { desktopViewFocusChanged(true) } else { stopShortcutCapture() }
            updateChromeModel()
        case .remotePCOptimization: hostSetup.start(kind: .applyRecommended)
        case .hevcSetup: hostSetup.start(kind: .hevc)
        case .togglePin, .hideBar:
            break // the chrome controller handled it
        }
    }

    private(set) var lastActionForTest: ChromeAction?
    /// Display-mode reconnects done (tests).
    var modeSwitchCountForTest = 0

    private var useNotchArea: Bool { notchOverride ?? profile.display.useNotchArea }
    private var captureShortcuts: Bool { captureOverride ?? profile.keyboard.captureSystemShortcuts }

    private func updateChromeModel() {
        let m = chrome.model
        let full = anyFullScreen
        let notched = sessionWindows.contains { w in
            (w.screen?.safeAreaInsets.top ?? 0) > 0 && (w === window ? isFullScreen : !w.styleMask.contains(.titled))
        } || (!multiActive && (window?.screen?.safeAreaInsets.top ?? 0) > 0 && isFullScreen)
        if m.isFullScreen != full { m.isFullScreen = full }
        if m.notchAvailable != (full && notched) { m.notchAvailable = full && notched }
        if m.multiMonitorActive != multiActive { m.multiMonitorActive = multiActive }
        if m.notchOn != useNotchArea { m.notchOn = useNotchArea }
        if m.captureOn != captureShortcuts { m.captureOn = captureShortcuts }
        if overlayModel.isFullScreen != full { overlayModel.isFullScreen = full }
    }

    // MARK: - borderless full screen

    /// True while the window is the borderless full-screen window of its display.
    var isFullScreen: Bool { savedWindow != nil }

    /// Enters or leaves borderless full screen on the display the window is on (or `screen`).
    /// Leaving restores the titled window, its frame and its tab group; `screen` then names the
    /// display to put the window on when its own display is gone.
    func setBorderlessFullScreen(_ on: Bool, screen target: NSScreen? = nil) {
        guard let window, on != isFullScreen else { return }
        if on {
            guard let screen = target ?? window.screen ?? NSScreen.main else { return }
            if window.isMiniaturized { window.deminiaturize(nil) }
            // A borderless window cannot be a tab: leave the group, rejoin it afterwards.
            var sibling: NSWindow?
            if let tabs = window.tabbedWindows, tabs.count > 1 {
                sibling = tabs.first { $0 !== window }
                window.moveTabToNewWindow(nil)
            }
            savedWindow = SavedWindowState(frame: window.frame, styleMask: window.styleMask,
                                           collectionBehavior: window.collectionBehavior,
                                           tabbingMode: window.tabbingMode,
                                           autosaveName: window.frameAutosaveName, tabSibling: sibling)
            // The full-screen frame must never become the saved window frame.
            window.setFrameAutosaveName("")
            window.tabbingMode = .disallowed
            window.styleMask = [.borderless, .miniaturizable]
            // An ordinary window on the current Space (no own Space, normal level: the Force
            // Quit panel, system dialogs and Mission Control stay above it).
            window.collectionBehavior = [.managed, .fullScreenNone]
            window.level = .normal
            window.hasShadow = false
            window.isMovable = false
            fullScreenDisplayUUID = Self.uuid(of: screen)
            applyFullScreenFrame(on: screen)
            window.makeKeyAndOrderFront(nil)
            if window.firstResponder !== desktopView { window.makeFirstResponder(desktopView) }
            applyPresentationOptions()
            updateChromeModel()
            if phase != .connected { chrome.reveal() }
            chrome.showHintIfNeeded(on: screen)
        } else {
            guard let saved = savedWindow else { return }
            savedWindow = nil
            fullScreenDisplayUUID = nil
            chrome.hideHint()
            if NSApp.keyWindow === window || NSApp.keyWindow == nil { NSApp.presentationOptions = [] }
            window.styleMask = saved.styleMask
            window.collectionBehavior = saved.collectionBehavior
            window.hasShadow = true
            window.isMovable = true
            if !saved.autosaveName.isEmpty { window.setFrameAutosaveName(saved.autosaveName) }
            var frame = saved.frame
            if let target, !target.visibleFrame.intersects(frame) {
                // its display is gone: same size, centred on the remaining display
                let v = target.visibleFrame
                frame.size.width = min(frame.width, v.width)
                frame.size.height = min(frame.height, v.height)
                frame.origin = NSPoint(x: v.midX - frame.width / 2, y: v.midY - frame.height / 2)
            }
            window.setFrame(frame, display: true)
            window.tabbingMode = saved.tabbingMode
            if let sibling = saved.tabSibling, sibling.isVisible, sibling !== window {
                sibling.addTabbedWindow(window, ordered: .above)
            }
            window.makeKeyAndOrderFront(nil)
            chrome.attach(window: window, topInset: 0, fullScreen: false)
            updateChromeModel()
        }
        // The remote desktop follows through the debounced Display Control path
        // (setFrameSize -> desktopViewSizeChanged); no engine call here.
    }

    /// Frame of the borderless window: the whole display, or (notch area off) the part below
    /// the camera housing. Attaches the bar below the housing when the band is covered.
    private func applyFullScreenFrame(on screen: NSScreen) {
        guard let window else { return }
        let inset = screen.safeAreaInsets.top
        var frame = screen.frame
        if inset > 0, !useNotchArea { frame.size.height -= inset }
        if let f = multiFullScreenFrame { frame = f }
        if window.frame != frame { window.setFrame(frame, display: true) }
        chrome.attach(window: window, topInset: inset > 0 && frame.maxY > screen.frame.maxY - inset ? inset : 0,
                      fullScreen: true)
        updateChromeModel()
    }

    /// Hide the Dock and menu bar while a full-screen session window is key (normal level:
    /// app switching and Mission Control bring them back — chrome.md §4).
    private func applyPresentationOptions() {
        guard sessionWindows.contains(where: \.isKeyWindow) || NSApp.keyWindow == nil else { return }
        let want: NSApplication.PresentationOptions = anyFullScreen ? [.hideDock, .hideMenuBar] : []
        if NSApp.presentationOptions != want { NSApp.presentationOptions = want }
    }

    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    private static func uuid(of screen: NSScreen) -> String? {
        guard let id = displayID(of: screen), let cf = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
        else { return nil }
        return CFUUIDCreateString(nil, cf) as String
    }

    /// Display arrangement changed: refit the full-screen window, or (its display is gone)
    /// fall back to a window on a remaining display.
    private func screensChanged() {
        if multiActive { return } // the arrangement observer handles the monitor windows
        let connected: [(uuid: String, id: UInt32, isMain: Bool)] = NSScreen.screens.compactMap { s in
            guard let id = Self.displayID(of: s), let u = Self.uuid(of: s) else { return nil }
            return (u, id, CGDisplayIsMain(id) != 0)
        }
        applyDisplays(connected)
    }

    /// Test hook / screensChanged: what to do with the full-screen window for these displays.
    func applyDisplays(_ connected: [(uuid: String, id: UInt32, isMain: Bool)]) {
        guard isFullScreen, let uuid = fullScreenDisplayUUID else { return }
        switch FullScreenRecovery.decide(windowDisplayUUID: uuid, connected: connected) {
        case .stay:
            if let screen = NSScreen.screens.first(where: { Self.uuid(of: $0) == uuid }) { applyFullScreenFrame(on: screen) }
        case .leaveFullScreen(let id):
            setBorderlessFullScreen(false, screen: NSScreen.screens.first { Self.displayID(of: $0) == id })
        case .wait:
            break
        }
    }

    /// The full-screen display's UUID (tests).
    var fullScreenDisplayUUIDForTest: String? { fullScreenDisplayUUID }

    // MARK: - lifecycle

    /// Shows the window and starts connecting.
    func start() {
        guard let window else { return }
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        // Borderless full screen is immediate, so the first desktop size is already right.
        if profile.display.usesMultipleMonitors {
            startMulti()
        } else if profile.display.startFullScreen {
            setBorderlessFullScreen(true)
        }
        setOverlay(.connecting(host: profile.address))
        chrome.reveal()
        preflightTask = Task { @MainActor [weak self] in
            await self?.preflight()
            guard let self, !Task.isCancelled else { return }
            self.connect()
        }
    }

    // MARK: - before connecting (redirection.md "Requests" 2-3)

    /// Non-blocking checks before the first connect: folders that will not be shared are
    /// named in a notice; shared folders are read once off the main thread, and microphone /
    /// camera access is requested, so privacy prompts come now rather than mid-session. The
    /// connection is made whatever the answers.
    private func preflight() async {
        let redir = profile.redirection
        for (folder, problem) in ConnectionArguments.unavailableSharedFolders(in: redir) {
            let reason: String
            switch problem {
            case .missing: reason = L10n.folderMissing
            case .notAFolder: reason = L10n.folderNotAFolder
            case .unsupportedPath: reason = L10n.folderUnsupportedPath
            }
            let name = folder.name.isEmpty ? (folder.path as NSString).lastPathComponent : folder.name
            noticeModel.post(L10n.folderNotShared(name, reason), symbol: "folder.badge.minus", duration: 15)
        }
        let paths = redir.folders.filter { ConnectionArguments.problem(with: $0) == nil }
            .map { ($0.path as NSString).expandingTildeInPath }
        if !paths.isEmpty {
            // at most 10 s: a privacy prompt left unanswered must not hold the connection
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await Task.detached { for p in paths { _ = try? FileManager.default.contentsOfDirectory(atPath: p) } }.value
                }
                group.addTask { try? await Task.sleep(nanoseconds: 10_000_000_000) }
                await group.next()
                group.cancelAll()
            }
        }
        if redir.microphone, await !requestCaptureAccess(.audio, usageKey: "NSMicrophoneUsageDescription") {
            noticeModel.post(L10n.microphoneDenied, symbol: "mic.slash", duration: 15)
        }
        if redir.camera, await !requestCaptureAccess(.video, usageKey: "NSCameraUsageDescription") {
            noticeModel.post(L10n.cameraDenied, symbol: "video.slash", duration: 15)
        }
    }

    /// True when access is (or becomes) granted. Without a usage string in the bundle
    /// (development binaries) asking would terminate the process: then it is not asked.
    private func requestCaptureAccess(_ type: AVMediaType, usageKey: String) async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: type)
        preflightLog.append("\(type.rawValue)=\(status.rawValue)")
        switch status {
        case .authorized: return true
        case .notDetermined:
            guard Bundle.main.object(forInfoDictionaryKey: usageKey) != nil else {
                NSLog("Naru: no %@ in the bundle; not requesting %@ access", usageKey, type.rawValue)
                return true
            }
            return await AVCaptureDevice.requestAccess(for: type)
        default: return false
        }
    }

    private(set) var preflightLog: [String] = []

    /// Notices on screen (tests).
    var noticesForTest: [String] { noticeModel.notices.map(\.text) }
    /// Repeating main-thread timers running now, by name → interval (tests: idle wake-ups).
    var idleTimersForTest: [String: TimeInterval] {
        var t: [String: TimeInterval] = [:]
        for (name, timer) in [("clipboard", clipboardTimer), ("grade", gradeTimer), ("adaptive", adaptiveTimer), ("hud", hudTimer)] {
            if let timer, timer.isValid { t[name] = timer.timeInterval }
        }
        return t
    }

    private func connect() {
        guard !isClosing, session == nil else { return }
        window?.contentView?.layoutSubtreeIfNeeded()
        let s = RDPSession(profile: profile, renderer: renderer)
        s.delegate = self
        session = s
        // a new engine session reports an HDR stream afresh: unless it does within the hysteresis
        // delay, the views go back to SDR (the server may send SDR now)
        if hdrStream { rdpSession(s, hdrStream: false) }
        state = .connecting
        lastStatus = ""
        lastRequested = nil
        resizeReadyAt = nil
        revealTimer?.invalidate()
        serverIsSingle = false
        layoutTimeout?.invalidate()
        collapseTimer?.invalidate()
        if !quietConnect {
            setPhase(.connecting)
            setOverlay(.connecting(host: profile.address))
        }

        var layout: RemoteLayout?
        var display = desiredDisplay()
        if multiActive, let l = plannedLayout, l.monitors.count > 1, let p = l.primary {
            layout = l
            display = RemoteDisplay(width: p.rect.width, height: p.rect.height,
                                    desktopScale: p.desktopScale, deviceScale: p.deviceScale)
            renderer.planMonitors(keyedRects(l), primaryKey: primaryKey)
        }
        requestedDisplay = display
        h264Session = codecAllowsH264 && (layout.map { Self.fitsCodec($0) } ?? Self.fitsCodec(display))
        if let error = s.start(display: display, layout: layout, username: username, domain: domain, password: password,
                               gatewayPassword: gatewayPassword) {
            hdrSessionStartFailed()
            quietConnect = false
            s.close()
            session = nil
            state = .disconnected
            setPhase(.disconnected)
            setOverlay(.disconnected(title: L10n.genericTitle, message: L10n.startFailed, detail: error))
        } else {
            // a reconnect keeps the views' HDR state: the new engine session produces the plane too
            s.setHDROutput(renderer.hdrPresentationActive)
        }
    }

    /// Drops the current engine session (if any) and starts a fresh one in this window.
    func reconnect() {
        guard !isClosing else { return }
        NetworkMonitor.shared.remove(self) // liveness: a pending auto-reconnect is this one
        networkRetryTimer?.invalidate()
        dismissSheet()
        if let s = session {
            desktopView.focusLost()
            s.close()
            session = nil
        }
        desktopView.resetInputState()
        connect()
    }

    /// User-initiated disconnect: closes the window (which disconnects).
    func closeSession() {
        window?.performClose(nil)
        // performClose is refused while a sheet is attached; close directly then.
        if window?.isVisible == true, !isClosing { window?.close() }
    }

    /// Disconnects without UI (app termination).
    func shutdown() {
        teardown()
        window?.orderOut(nil)
    }

    private func teardown() {
        guard !isClosing else { return }
        isClosing = true
        NetworkMonitor.shared.remove(self) // liveness
        networkRetryTimer?.invalidate()
        preflightTask?.cancel()
        revealTimer?.invalidate()
        if anyFullScreen, NSApp.keyWindow.map(isSessionWindow) ?? true { NSApp.presentationOptions = [] }
        chrome.detachAll()
        displayObserver?.stop()
        displayObserver = nil
        [layoutTimeout, collapseTimer, relayoutTimer, revealWindowsTimer, sendRetryTimer].forEach { $0?.invalidate() }
        renderer.onDesktopShown = nil
        monitorWindows.values.forEach { $0.shutdown() }
        monitorWindows.removeAll()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        if let appInactiveObserver { NotificationCenter.default.removeObserver(appInactiveObserver) }
        appInactiveObserver = nil
        if let mouseDownMonitor { NSEvent.removeMonitor(mouseDownMonitor) }
        mouseDownMonitor = nil
        gradeTimer?.invalidate()
        desktopView.focusLost()
        dismissSheet()
        hostSetup.sessionEnded()
        session?.close()
        session = nil
        desktopView.teardown()
        [resizeTimer, canResizeTimer, adaptiveTimer, clipboardTimer, hudTimer, hdrOffTimer].forEach { $0?.invalidate() }
        if let keyUpMonitor { NSEvent.removeMonitor(keyUpMonitor) }
        keyUpMonitor = nil
        stopShortcutCapture()
        (window as? SessionWindow)?.localShortcutHandler = nil
        (window as? SessionWindow)?.fullScreenToggleHandler = nil
        onClose?(self)
    }

    // MARK: - phases / overlay

    private func setPhase(_ p: SessionPhase) {
        phase = p
        updateTitle()
        switch p {
        case .connecting: chrome.model.phase = .connecting
        case .connected: chrome.model.phase = .connected
        case .reconnecting: chrome.model.phase = .reconnecting
        case .disconnected: chrome.model.phase = .disconnected
        }
        // Every failure state keeps a one-click way out on screen (held open while not connected).
        if p != .connected { chrome.reveal() }
        onPhaseChange?(self)
    }

    var title: String {
        let name = profile.displayName
        switch phase {
        case .connected: return name
        case .connecting: return L10n.titleWithState(name, L10n.connecting)
        case .reconnecting: return L10n.titleWithState(name, L10n.reconnecting)
        case .disconnected: return L10n.titleWithState(name, L10n.disconnected)
        }
    }

    private func updateTitle() {
        window?.title = title
        window?.tab.title = title
    }

    private func updateOverlayVisibility() {
        setOverlay(overlayModel.phase)
    }

    /// Shows / updates / hides the connection overlay without flashing: a card that is already
    /// up changes its content in place (no re-animation, the dim stays), appearing and
    /// disappearing cross-fade over 0.18 s, and the card content is removed only after the
    /// fade-out (so it never pops).
    private func setOverlay(_ phase: OverlayModel.Phase) {
        overlayTarget = phase
        // The same card on every window of the session (one model).
        let hosts = [overlayHost] + monitorWindows.values.map(\.overlayHost)
        if phase == .hidden {
            guard hosts.contains(where: { !$0.isHidden }) else { overlayModel.phase = .hidden; return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                hosts.forEach { $0.animator().alphaValue = 0 }
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.overlayTarget == .hidden else { return }
                    ([self.overlayHost] + self.monitorWindows.values.map(\.overlayHost)).forEach { $0.isHidden = true }
                    self.overlayModel.phase = .hidden
                }
            }
            // The completion handler is not guaranteed to run (seen on the real host: the overlay
            // stayed un-hidden at alpha 0 after connecting); settle the end state ourselves too.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, self.overlayTarget == .hidden else { return }
                ([self.overlayHost] + self.monitorWindows.values.map(\.overlayHost)).forEach { $0.alphaValue = 0; $0.isHidden = true }
                self.overlayModel.phase = .hidden
            }
            return
        }
        if overlayModel.phase != phase { overlayModel.phase = phase }
        let fading = hosts.filter { $0.isHidden || $0.alphaValue < 1 }
        if !fading.isEmpty {
            for h in fading where h.isHidden { h.alphaValue = 0; h.isHidden = false }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                fading.forEach { $0.animator().alphaValue = 1 }
            }
        }
    }

    /// A window that joins the session while the overlay is up gets it at once (no fade).
    private func syncOverlay(on host: NSHostingView<OverlayView>) {
        let up = overlayTarget != .hidden
        host.isHidden = !up
        host.alphaValue = up ? 1 : 0
    }
    private var overlayTarget: OverlayModel.Phase = .hidden

    /// Overlay state (tests): the target and the on-screen alpha.
    var overlayStateForTest: (phase: String, alpha: CGFloat, hidden: Bool) {
        (String(describing: overlayTarget), overlayHost.alphaValue, overlayHost.isHidden)
    }

    // MARK: - RDPSessionDelegate

    func rdpSession(_ s: RDPSession, stateChanged newState: SessionState, reason: DisconnectReason?) {
        guard s === session else { return }
        state = newState
        hostSetup.sessionStateChanged(newState)
        switch newState {
        case .idle, .connecting:
            if !quietConnect { setPhase(.connecting) }
        case .connected:
            if phase == .reconnecting {
                // An auto-reconnect announces the current size / layout (engine): that decides
                // whether the new connection can be an H.264 session.
                h264Session = codecAllowsH264 && (multiActive ? plannedLayout.map { Self.fitsCodec($0) } ?? false
                                                              : requestedDisplay.map { Self.fitsCodec($0) } ?? false)
            }
            didConnect()
        case .reconnecting:
            quietConnect = false
            desktopView.focusLost()
            sessionFocused = false
            resizeReadyAt = nil
            canResizeTimer?.invalidate()
            revealTimer?.invalidate()
            reconnectStarts.append(CACurrentMediaTime())
            reconnectStarts.removeAll { CACurrentMediaTime() - $0 > Self.unstableWindow }
            // Same card, content updated in place; the last frame stays visible underneath.
            setOverlay(.reconnecting(status: reconnectStatusText()))
            if phase != .reconnecting { setPhase(.reconnecting) }
        case .disconnected:
            didDisconnect(reason)
        }
    }

    private func didConnect() {
        networkRetries = 0 // liveness
        // The overlay (and the phase shown in the title, tab and bar) changes only once the new
        // connection's first frame is on screen — and, while the link keeps dropping right after
        // reconnecting, only once it has lasted `stableAfter` s. So a flapping link shows one
        // steady "reconnecting" card instead of the dim switching on and off.
        // After an automatic reconnect the card also stays `reconnectHold` s, so a link that
        // drops again right away (the engine backs off 2/4/8 s) never toggles the dim at all.
        let unstable = isUnstable
        let afterReconnect = phase == .reconnecting
        let quiet = quietConnect
        quietConnect = false
        if unstable, !quiet { setOverlay(.reconnecting(status: L10n.unstableReconnecting)) }
        // A display-mode reconnect is a new connection by choice: no hold, no "unstable".
        waitThenPresentConnected(holdFor: quiet ? 0 : unstable ? Self.stableAfter : (afterReconnect ? Self.reconnectHold : 0))
        if !hasConnectedOnce {
            hasConnectedOnce = true
            SessionHub.shared.sessionDidConnect?(profile.id)
        }
        let saves = pendingSaves
        pendingSaves.removeAll()
        for item in saves { SessionHub.shared.saveCredentials?(item) }

        // After (re)connect the layout must be re-sent if the window differs from the desktop.
        lastRequested = nil
        resizeReadyAt = nil
        startCanResizePoll()
        startAdaptiveRetina()
        startGradeTimer()

        if let key = sessionWindows.first(where: \.isKeyWindow), let view = view(in: key) {
            if key.firstResponder !== view { key.makeFirstResponder(view) }
            view.focusGained()
            sessionFocused = true
            notifyClipboard()
        }
        if occluded { session?.setOutputSuppressed(true) }
        if multiActive { armLayoutTimeout() }
    }

    /// Polls (30 Hz) for the first remote update presented after this connect, then hides the
    /// overlay and shows "connected" — after `holdFor` seconds at the earliest.
    private func waitThenPresentConnected(holdFor: CFTimeInterval) {
        revealTimer?.invalidate()
        let start = CACurrentMediaTime()
        let base = renderer.stats.snapshot()
        var updateSeenAtPresented: UInt64?
        let present = { [weak self] in
            guard let self else { return }
            self.revealTimer?.invalidate()
            self.revealTimer = nil
            self.setOverlay(.hidden)
            if self.phase != .connected { self.setPhase(.connected) }
        }
        revealTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.state == .connected else { self?.revealTimer?.invalidate(); return }
                let snap = self.renderer.stats.snapshot()
                let elapsed = CACurrentMediaTime() - start
                if updateSeenAtPresented == nil, snap.remoteUpdates > base.remoteUpdates {
                    updateSeenAtPresented = snap.presentedFrames
                }
                let framePresented = updateSeenAtPresented.map { snap.presentedFrames > $0 } ?? false
                if (framePresented || elapsed >= Self.firstFrameTimeout) && elapsed >= holdFor { present() }
            }
        }
        revealTimer?.tolerance = 0.01
    }

    /// The reconnecting card's text: the engine's status, translated where it is known.
    private func reconnectStatusText() -> String {
        if let seconds = Self.stormRetrySeconds(lastStatus) { return L10n.unstableRetry(seconds) }
        if isUnstable { return L10n.unstableReconnecting }
        return Self.livenessStatusText(lastStatus) ?? lastStatus
    }

    /// "… retrying in N s" from the engine's reconnect-storm guard.
    static func stormRetrySeconds(_ status: String) -> Int? {
        guard status.hasPrefix("The connection was closed again right after reconnecting"),
              let r = status.range(of: "retrying in ") else { return nil }
        return Int(status[r.upperBound...].prefix { $0.isNumber })
    }

    private func didDisconnect(_ reason: DisconnectReason?) {
        revealTimer?.invalidate()
        quietConnect = false
        desktopView.focusLost()
        sessionFocused = false
        allViews.forEach { $0.resetInputState() }
        layoutTimeout?.invalidate()
        canResizeTimer?.invalidate()
        resizeTimer?.invalidate()
        gradeTimer?.invalidate()
        // Free the engine now; Reconnect starts a new one.
        session?.close()
        session = nil

        if reason?.byUser == true || Self.isRemoteSignOut(reason) {
            // The user ended it (here, or by signing out on the remote computer): no overlay.
            closeSession()
            return
        }
        let text = describe(reason)
        if text.isAuthFailure { password = nil }
        setOverlay(.disconnected(title: text.title, message: text.message, detail: text.detail))
        setPhase(.disconnected)
        // liveness: a session that ended because the server could not be reached comes back by
        // itself once the network changes (Wi-Fi → hotspot, wake, VPN up)
        if reason?.networkFailure == true {
            reconnectWhenNetworkChanges()
            scheduleNetworkRetry()
        }
    }

    /// liveness.md: a connect that died of the network (or a session whose reconnects gave up)
    /// is retried with a fresh engine session after 2, 4, 8, 16, 30 s; then only a network
    /// change / wake retries (reconnectWhenNetworkChanges).
    private func scheduleNetworkRetry() {
        let delays: [TimeInterval] = [2, 4, 8, 16, 30]
        guard networkRetries < delays.count else { return }
        let delay = delays[networkRetries]
        networkRetries += 1
        networkRetryTimer?.invalidate()
        networkRetryTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isClosing, self.state == .disconnected, self.session == nil else { return }
                NSLog("Naru: network failure: automatic retry %d", self.networkRetries)
                self.reconnect()
            }
        }
    }

    /// liveness.md WP3: one-shot — the next "path up / changed / wake" reconnects this window.
    private func reconnectWhenNetworkChanges() {
        NetworkMonitor.shared.observe(self) { [weak self] event in
            guard let self, event.mayHeal else { return }
            NetworkMonitor.shared.remove(self)
            guard !self.isClosing, self.state == .disconnected, self.session == nil else { return }
            NSLog("Naru: network %@: reconnecting the session that lost its server", event.description)
            self.reconnect()
        }
    }

    func rdpSession(_ s: RDPSession, desktopResizedTo width: Int, _ height: Int) {
        guard s === session else { return }
        remoteSize = (width, height)
        allViews.forEach { $0.remoteDesktopResized(width: width, height: height) }
        if profile.display.sizing == .followWindow, !multiActive { scheduleResize(after: Self.resizeDebounce) }
    }

    func rdpSession(_ s: RDPSession, cursorChanged cursor: RemoteCursorState) {
        guard s === session else { return }
        // The remote pointer shape applies to every window of the session.
        lastCursor = cursor
        allViews.forEach { $0.setRemoteCursor(cursor) }
    }

    func rdpSession(_ s: RDPSession, status: String) {
        guard s === session else { return }
        lastStatus = status
        if case .reconnecting = overlayTarget {
            setOverlay(.reconnecting(status: reconnectStatusText()))
        }
    }

    func rdpSession(_ s: RDPSession, keyboardIndicators leds: UInt32) {
        // Lock key state is pushed to the server on focus-in; nothing to show locally.
    }

    func rdpSession(_ s: RDPSession, verifyCertificate cert: CertificatePrompt,
                    reply: @escaping @Sendable (naru_cert_decision) -> Void) {
        guard s === session, !isClosing, let window, activeSheet == nil else { return reply(NARU_CERT_REJECT) }
        // "Trust once" covers this window: an automatic reconnect presenting the very same
        // certificate must not raise the sheet again mid-session (seen on real Windows).
        if !cert.fingerprint.isEmpty, cert.fingerprint == trustedOnceFingerprint {
            return reply(NARU_CERT_TRUST_ONCE)
        }
        var sheet: NSWindow?
        let view = CertificateSheet(cert: cert) { [weak self] decision in
            if let sheet { self?.endSheet(sheet) }
            switch decision {
            case .reject: reply(NARU_CERT_REJECT)
            case .trustOnce:
                self?.trustedOnceFingerprint = cert.fingerprint
                reply(NARU_CERT_TRUST_ONCE)
            case .trustAlways: reply(NARU_CERT_TRUST_ALWAYS)
            }
        }
        sheet = presentSheet(view, on: window) { reply(NARU_CERT_REJECT) }
        if let decide = Self.testCertificateAnswer {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, let sheet, self.activeSheet === sheet else { return }
                Self.testSheetShown?(self, "certificate")
                self.endSheet(sheet)
                switch decide(cert) {
                case .reject: reply(NARU_CERT_REJECT)
                case .trustOnce:
                    self.trustedOnceFingerprint = cert.fingerprint
                    reply(NARU_CERT_TRUST_ONCE)
                case .trustAlways: reply(NARU_CERT_TRUST_ALWAYS)
                }
            }
        }
    }

    /// Certificate the user trusted once in this window (fingerprint).
    private var trustedOnceFingerprint: String?

    // Test hooks (harness only): answer the sheets programmatically after they were shown.
    static var testCertificateAnswer: ((CertificatePrompt) -> CertDecision)?
    static var testCredentialAnswer: ((CredentialPrompt) -> CredentialAnswer?)?
    static var testSheetShown: ((SessionWindowController, String) -> Void)?

    func rdpSession(_ s: RDPSession, needsCredentials prompt: CredentialPrompt,
                    reply: @escaping @Sendable (CredentialAnswer?) -> Void) {
        guard s === session, !isClosing, let window, activeSheet == nil else { return reply(nil) }
        var filled = prompt
        if prompt.kind == .gateway {
            if filled.username.isEmpty { filled.username = profile.gateway.username }
            if filled.domain.isEmpty { filled.domain = profile.gateway.domain }
        } else {
            if filled.username.isEmpty { filled.username = username }
            if filled.domain.isEmpty { filled.domain = domain }
        }
        var sheet: NSWindow?
        let host = prompt.kind == .gateway ? profile.gateway.host : profile.address
        let view = CredentialSheet(prompt: filled, host: host) { [weak self] answer in
            if let sheet { self?.endSheet(sheet) }
            if let answer, let self { self.accept(answer, kind: prompt.kind) }
            reply(answer)
        }
        sheet = presentSheet(view, on: window) { reply(nil) }
        if let answer = Self.testCredentialAnswer {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, let sheet, self.activeSheet === sheet else { return }
                Self.testSheetShown?(self, "credentials")
                self.endSheet(sheet)
                let a = answer(filled)
                if let a { self.accept(a, kind: prompt.kind) }
                reply(a)
            }
        }
    }

    private func accept(_ answer: CredentialAnswer, kind: CredentialKind) {
        switch kind {
        case .gateway:
            gatewayPassword = answer.password
        case .smartcardPIN:
            return
        default:
            username = answer.username
            domain = answer.domain
            password = answer.password
        }
        if answer.remember {
            pendingSaves.append(CredentialsToSave(profileID: profile.id, username: answer.username,
                                                  domain: answer.domain, password: answer.password,
                                                  isGateway: kind == .gateway))
        }
    }

    /// Presents a SwiftUI sheet. `onAbort` runs if the sheet is torn down without an answer.
    private func presentSheet<V: View>(_ view: V, on window: NSWindow, onAbort: @escaping () -> Void) -> NSWindow {
        let controller = NSHostingController(rootView: view)
        let sheet = NSWindow(contentViewController: controller)
        sheet.styleMask = [.titled]
        activeSheet = sheet
        sheetAbort = onAbort
        window.makeKeyAndOrderFront(nil)
        window.beginSheet(sheet)
        return sheet
    }

    private var sheetAbort: (() -> Void)?

    private func endSheet(_ sheet: NSWindow) {
        guard activeSheet === sheet else { return }
        activeSheet = nil
        sheetAbort = nil
        window?.endSheet(sheet)
        sheet.orderOut(nil)
    }

    private func dismissSheet() {
        guard let sheet = activeSheet else { return }
        let abort = sheetAbort
        endSheet(sheet)
        abort?()
    }

    // MARK: - reasons

    /// The server ended the session because the user signed out / was logged off
    /// (ERRINFO_RPC_INITIATED_LOGOFF 0x2, ERRINFO_LOGOFF_BY_USER 0xC). Errors and "another user
    /// connected" (0x5) keep the Reconnect overlay.
    static func isRemoteSignOut(_ reason: DisconnectReason?) -> Bool {
        guard let r = reason else { return false }
        return r.errorInfo == 0x2 || r.errorInfo == 0xC
    }

    /// Test hook: delivers a disconnect as if the engine had reported it.
    func simulateDisconnectForTest(errorInfo: UInt32) {
        guard let s = session else { return }
        rdpSession(s, stateChanged: .disconnected,
                   reason: DisconnectReason(errorCode: 0, errorName: "", errorText: "", errorInfo: errorInfo,
                                            infoText: "", byUser: false))
    }

    private struct ReasonText {
        var title: String
        var message: String
        var detail: String
        var isAuthFailure = false
    }

    private func describe(_ reason: DisconnectReason?) -> ReasonText {
        guard let r = reason else {
            return ReasonText(title: L10n.connectionLostTitle, message: L10n.connectionLostMessage, detail: "")
        }
        var detailParts: [String] = []
        if !r.errorText.isEmpty { detailParts.append(r.errorText) }
        if !r.infoText.isEmpty, r.infoText != r.errorText { detailParts.append(r.infoText) }
        if !r.errorName.isEmpty { detailParts.append(r.errorName) }
        let detail = detailParts.isEmpty ? "" : L10n.technicalDetail(detailParts.joined(separator: " — "))
        let name = r.errorName.uppercased()

        if r.unstable {
            return ReasonText(title: L10n.unstableTitle, message: L10n.unstableMessage, detail: detail)
        }
        // Server-side reasons (ERRINFO_*) first: they are the most specific.
        switch r.errorInfo {
        case 0x5: return ReasonText(title: L10n.otherUserTitle, message: L10n.otherUserMessage, detail: detail)
        case 0x2, 0xC: return ReasonText(title: L10n.loggedOffTitle, message: L10n.loggedOffMessage, detail: detail)
        case 0x1, 0xB: return ReasonText(title: L10n.adminDisconnectTitle, message: L10n.adminDisconnectMessage, detail: detail)
        case 0x3, 0x4: return ReasonText(title: L10n.idleTitle, message: L10n.idleMessage, detail: detail)
        case 0x7, 0x9: return ReasonText(title: L10n.serverDeniedTitle, message: L10n.serverDeniedMessage, detail: detail)
        default: break
        }
        if name.contains("AUTHENTICATION_FAILED") || name.contains("LOGON_FAILURE")
            || name.contains("WRONG_PASSWORD") || name.contains("NO_SUCH_USER") || name.contains("LOGON_TYPE") {
            return ReasonText(title: L10n.authFailedTitle, message: L10n.authFailedMessage, detail: detail,
                              isAuthFailure: true)
        }
        if name.contains("PASSWORD_EXPIRED") || name.contains("PASSWORD_MUST_CHANGE")
            || name.contains("PASSWORD_CERTAINLY_EXPIRED") {
            return ReasonText(title: L10n.authFailedTitle, message: L10n.passwordExpiredMessage, detail: detail,
                              isAuthFailure: true)
        }
        if name.contains("ACCESS_DENIED") || name.contains("ACCOUNT_") || name.contains("INSUFFICIENT_PRIVILEGES") {
            return ReasonText(title: L10n.authFailedTitle, message: L10n.accessDeniedMessage, detail: detail,
                              isAuthFailure: name.contains("ACCOUNT_"))
        }
        if name.contains("DNS") {
            return ReasonText(title: L10n.networkTitle, message: L10n.dnsMessage, detail: detail)
        }
        if name.contains("TLS") || name.contains("SECURITY_NEGO") {
            return ReasonText(title: L10n.networkTitle, message: L10n.tlsMessage, detail: detail)
        }
        if name.contains("TARGET_BOOTING") {
            return ReasonText(title: L10n.networkTitle, message: L10n.bootingMessage, detail: detail)
        }
        if name.contains("CONNECT_FAILED") || name.contains("TRANSPORT") || name.contains("CONNECT_UNDEFINED")
            || name.contains("CONNECT") {
            return ReasonText(title: L10n.networkTitle, message: L10n.networkMessage(profile.address), detail: detail)
        }
        if hasConnectedOnce {
            return ReasonText(title: L10n.connectionLostTitle, message: L10n.connectionLostMessage, detail: detail)
        }
        return ReasonText(title: L10n.genericTitle, message: L10n.connectionLostMessage, detail: detail)
    }

    // MARK: - colour / HDR presentation (hdr.md §3.3)

    func rdpSession(_ s: RDPSession, hdrStream on: Bool) {
        guard s === session else { return }
        hdrOffTimer?.invalidate()
        hdrOffTimer = nil
        if on {
            setHDRStream(true)
        } else if hdrStream {
            hdrOffTimer = Timer.scheduledTimer(withTimeInterval: Self.hdrOffDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.setHDRStream(false) }
            }
        }
    }

    /// HDR is allowed for every view of the session (each then decides on its own screen).
    private var hdrAllowed: Bool { hdrStream && profile.display.hdr == .auto }

    private func setHDRStream(_ on: Bool) {
        hdrStream = on
        let allowed = hdrAllowed
        for v in allViews { v.hdrAllowed = allowed }
    }

    /// A new view (monitor window) takes the session's HDR decision.
    func applyHDRAllowed(to view: MetalDesktopView) { view.hdrAllowed = hdrAllowed }

    func desktopViewHDRChanged(_ view: MetalDesktopView) {
        session?.setHDROutput(renderer.hdrPresentationActive)
    }

    private func hdrSessionStartFailed() {
        hdrOffTimer?.invalidate()
        hdrOffTimer = nil
    }

    /// HUD: the engine's description of the stream, and whether the view(s) present HDR.
    func colourHUDRows() -> [(String, String)] {
        guard let s = session, let info = s.colourInfo(), info.known else { return [] }
        var summary = withUnsafeBytes(of: info.summary) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        if summary.isEmpty { summary = "—" }
        let views = allViews
        let state: String
        if profile.display.hdr == .off {
            state = "off (profile: always SDR)"
        } else if !hdrStream {
            state = "off (SDR stream)"
        } else if views.count == 1 {
            state = views[0].hdrStateDescription
        } else {
            state = views.map(\.hdrStateDescription).joined(separator: " · ")
        }
        return [(L10n.hudColour, summary), (L10n.hudHDRDisplay, state)]
    }

    // MARK: - DesktopViewHost

    var inputSession: RDPSession? {
        state == .connected ? session : nil
    }
    var inputSink: SessionInput? { inputSession }

    func desktopViewSizeChanged() {
        guard profile.display.sizing == .followWindow else { return }
        lastSizeChange = CACurrentMediaTime()
        if multiActive {
            scheduleRelayout(after: Self.resizeDebounce, reason: "window size")
        } else {
            scheduleResize(after: Self.resizeDebounce)
        }
    }

    func isPointerOverChrome(_ event: NSEvent) -> Bool {
        guard let w = event.window, isSessionWindow(w) else { return false }
        return chrome.isPointerOverChrome(window: w, pointInWindow: event.locationInWindow)
    }

    func desktopViewFocusChanged(_ focused: Bool) {
        if focused, captureShortcuts, !captureSuspended, sessionWindows.contains(where: \.isKeyWindow) {
            startShortcutCapture()
        } else if !focused {
            stopShortcutCapture()
        }
    }

    private func startShortcutCapture() {
        let ok = SystemShortcutCapture.shared.start { [weak self] keyCode, flags, kind in
            guard let self else { return }
            // the view of whichever session window is key (all share the session's keyboard)
            let view = self.sessionWindows.first(where: \.isKeyWindow).flatMap(self.view(in:)) ?? self.desktopView
            view.handleCaptured(keyCode: keyCode, modifierFlags: flags, kind: kind)
        }
        capturingShortcuts = ok
        if !ok, !hintShown { showAccessibilityHint() }
    }

    private func stopShortcutCapture() {
        guard capturingShortcuts else { return }
        capturingShortcuts = false
        SystemShortcutCapture.shared.stop()
    }

    private func showAccessibilityHint() {
        guard let content = window?.contentView, hintHost == nil else { return }
        hintShown = true
        let view = AccessibilityHintView(
            onOpenSettings: { [weak self] in
                SystemShortcutCapture.shared.requestTrust()
                self?.hideAccessibilityHint()
            },
            onDismiss: { [weak self] in self?.hideAccessibilityHint() })
        let host = NSHostingView(rootView: view)
        host.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(host)
        NSLayoutConstraint.activate([
            host.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            host.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor, constant: 12),
        ])
        hintHost = host
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in self?.hideAccessibilityHint() }
    }

    private func hideAccessibilityHint() {
        hintHost?.removeFromSuperview()
        hintHost = nil
    }

    // MARK: - dynamic resolution

    /// The remote display that matches the window right now.
    private func desiredDisplay() -> RemoteDisplay {
        let d = profile.display
        let backing = desktopView.backingScale
        let retina = d.useRetinaResolution && backing >= 2 && !retinaDemoted
        let desktopScale = d.remoteScalePercent > 0 ? min(500, max(100, d.remoteScalePercent)) : (retina ? 200 : 100)
        let deviceScale = desktopScale >= 200 ? 180 : 100
        var w: Int, h: Int
        if d.sizing == .fixed {
            w = d.fixedWidth
            h = d.fixedHeight
        } else {
            let size = desktopView.bounds.size
            let factor = d.useRetinaResolution && !retinaDemoted ? backing : 1
            w = Int((size.width * factor).rounded())
            h = Int((size.height * factor).rounded())
        }
        // Real Windows ended the session (ERRINFO_GRAPHICS_SUBSYSTEM_FAILED) when the desktop was
        // resized to 4112×2582 (the built-in panel at 2x) mid-session: larger than an H.264
        // frame can be (4096 wide, 36 864 macroblocks ≈ 4096×2304). Keep the requested desktop
        // inside that, same aspect; the view scales the rest.
        // `.nativeResolution` (default) keeps every pixel instead: the size is never capped, and
        // crossing the limit reconnects (applyResize) rather than resizing an H.264 session live.
        if d.sizing == .followWindow, d.largeDesktopPolicy == .preferH264, !hevcSession { (w, h) = Self.fitCodecLimits(width: w, height: h) }
        w = min(8192, max(200, w)) & ~1
        h = min(8192, max(200, h))
        return RemoteDisplay(width: w, height: h, desktopScale: desktopScale, deviceScale: deviceScale)
    }

    static let maxCodecWidth = 4096
    /// H.264 level 5.1/5.2 MaxFS, in 16×16 macroblocks (≈ 4096×2304).
    static let maxCodecMacroblocks = 36_864

    /// Largest size with (about) the same aspect whose H.264 frame fits: width ≤ 4096 and
    /// ⌈w/16⌉·⌈h/16⌉ ≤ 36 864 macroblocks.
    static func fitCodecLimits(width w: Int, height h: Int) -> (Int, Int) {
        func fits(_ w: Int, _ h: Int) -> Bool {
            w <= maxCodecWidth && ((w + 15) / 16) * ((h + 15) / 16) <= maxCodecMacroblocks
        }
        guard w > 0, h > 0, !fits(w, h) else { return (w, h) }
        var f = min(Double(maxCodecWidth) / Double(w),
                    (Double(maxCodecMacroblocks * 256) / Double(w * h)).squareRoot())
        var (cw, ch) = (Int(Double(w) * f) & ~1, Int(Double(h) * f))
        while !fits(cw, ch) {
            f *= 0.995
            (cw, ch) = (Int(Double(w) * f) & ~1, Int(Double(h) * f))
        }
        return (cw, ch)
    }

    // MARK: - adaptive Retina

    /// Which display the window is on is handled by `desiredDisplay()` (backing scale).
    /// This part watches the link: on a Retina display the session runs at 2x while the
    /// connection and decoder keep up, falls back to point resolution (a quarter of the
    /// pixels, upscaled locally) when they do not, and returns to 2x once things have been
    /// good for a while. Hysteresis keeps it from flapping, since every switch makes Windows
    /// re-lay-out the desktop.
    private static let adaptiveInterval: TimeInterval = 2
    private static let adaptiveDemoteTicks = 3      // 6 s of trouble
    private static let adaptivePromoteTicks = 15    // 30 s of calm
    private static let adaptiveMinDwell: CFTimeInterval = 60

    private func startAdaptiveRetina() {
        adaptiveTimer?.invalidate()
        adaptiveTimer = nil
        adaptiveBadTicks = 0
        adaptiveGoodTicks = 0
        let d = profile.display
        guard d.sizing == .followWindow, d.useRetinaResolution, d.adaptiveRetina else {
            retinaDemoted = false
            return
        }
        // nothing to judge while no window of the session is visible; occlusion changes restart it
        guard !occluded else { return }
        adaptiveTimer = Timer.scheduledTimer(withTimeInterval: Self.adaptiveInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.adaptiveRetinaTick() }
        }
        adaptiveTimer?.tolerance = 0.5
    }

    private func adaptiveRetinaTick() {
        guard state == .connected, let s = session, s.canResize, let q = s.linkQuality() else { return }
        // Nothing to decide on a 1x display; keep the current decision for when it returns.
        guard desktopView.backingScale >= 2, !occluded, window?.isMiniaturized == false else { return }

        let slowLink = LinkPolicy.isSlowLink(bandwidthKbps: q.bandwidthKbps, rttMs: q.rttMs)
        let slowDecode = LinkPolicy.isSlowDecode(fps: q.fps, decodeMs: q.decodeMs)
        let fastLink = LinkPolicy.isFastLink(bandwidthKbps: q.bandwidthKbps, rttMs: q.rttMs)
        let now = CACurrentMediaTime()

        if !retinaDemoted {
            adaptiveBadTicks = (slowLink || slowDecode) ? adaptiveBadTicks + 1 : 0
            if adaptiveBadTicks >= Self.adaptiveDemoteTicks {
                setRetinaDemoted(true, at: now)
            }
        } else {
            adaptiveGoodTicks = (fastLink && q.decodeMs < LinkPolicy.fastDecodeMs) ? adaptiveGoodTicks + 1 : 0
            if adaptiveGoodTicks >= Self.adaptivePromoteTicks, now - adaptiveLastSwitch >= Self.adaptiveMinDwell {
                setRetinaDemoted(false, at: now)
            }
        }
    }

    private func setRetinaDemoted(_ demoted: Bool, at now: CFTimeInterval) {
        retinaDemoted = demoted
        adaptiveBadTicks = 0
        adaptiveGoodTicks = 0
        adaptiveLastSwitch = now
        if multiActive { scheduleRelayout(after: 0.1, reason: "adaptive Retina") } else { scheduleResize(after: 0.1) }
    }

    private func startCanResizePoll() {
        canResizeTimer?.invalidate()
        guard profile.display.sizing == .followWindow else { return }
        canResizeTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, let s = self.session, self.state == .connected else { timer.invalidate(); return }
                if s.canResize {
                    timer.invalidate()
                    // Windows ignores a layout sent right after the caps; give it a moment.
                    self.resizeReadyAt = CACurrentMediaTime() + Self.resizeAfterCaps
                    self.scheduleResize(after: Self.resizeAfterCaps)
                }
            }
        }
    }

    private func scheduleResize(after delay: TimeInterval) {
        resizeTimer?.invalidate()
        resizeTimer = Timer.scheduledTimer(withTimeInterval: max(0.05, delay), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyResize() }
        }
    }

    private func applyResize() {
        guard profile.display.sizing == .followWindow, !multiActive, state == .connected, let s = session,
              let readyAt = resizeReadyAt, window?.isMiniaturized == false else { return }
        let now = CACurrentMediaTime()
        if now < readyAt { return scheduleResize(after: readyAt - now) }
        if desktopView.inLiveResize { return } // viewDidEndLiveResize reschedules
        let want = desiredDisplay()
        let current = requestedDisplay
        if remoteSize.width == want.width, remoteSize.height == want.height,
           current?.desktopScale == want.desktopScale {
            lastRequested = want
            return
        }
        if want == lastRequested { return }
        NSLog("Naru: resize %d×%d @%d%% (remote %d×%d)", want.width, want.height, want.desktopScale, remoteSize.width, remoteSize.height)
        if let wait = modeSwitchNeeded(inside: Self.fitsCodec(want)) {
            if wait > 0 { return scheduleResize(after: wait) }
            lastRequested = want
            return switchDisplayMode()
        }
        if s.resize(want) {
            lastRequested = want
            requestedDisplay = want
        }
    }

    // MARK: - clipboard

    private func notifyClipboard() {
        lastChangeCount = NSPasteboard.general.changeCount
        session?.clipboardChanged()
    }

    private func startClipboardPoll() {
        clipboardTimer?.invalidate()
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let count = NSPasteboard.general.changeCount
                if count != self.lastChangeCount {
                    self.lastChangeCount = count
                    self.session?.clipboardChanged()
                }
            }
        }
        clipboardTimer?.tolerance = 0.1
    }

    // MARK: - HUD

    var isHUDVisible: Bool { !hudHost.isHidden }

    func toggleHUD() {
        hudHost.isHidden.toggle()
        hudTimer?.invalidate()
        hudTimer = nil
        hudLast = nil
        guard !hudHost.isHidden else { return }
        updateHUD()
        hudTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateHUD() }
        }
    }

    /// Key/value rows from the engine (transport, codec, RTT …).
    func setEngineStats(_ rows: [(String, String)]) {
        let mapped = rows.map { HUDModel.Row(key: $0.0, value: $0.1) }
        if hudModel.engineRows != mapped { hudModel.engineRows = mapped }
    }

    /// Link grade for the bar's status dot (same thresholds as adaptive Retina).
    private func startGradeTimer() {
        gradeTimer?.invalidate()
        gradeTimer = nil
        updateGrade()
        guard !occluded else { return } // restarted when a window of the session is visible again
        gradeTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateGrade() }
        }
        gradeTimer?.tolerance = 0.5
    }

    private func updateGrade() {
        noteVideoCodec() // HEVC size policy
        guard state == .connected, let q = session?.linkQuality() else { return }
        let grade = LinkGrade.grade(rttMs: q.rttMs > 0 ? q.rttMs : nil,
                                    bandwidthKbps: q.bandwidthKbps > 0 ? q.bandwidthKbps : nil,
                                    fps: q.fps, decodeMs: q.decodeMs)
        if chrome.model.grade != grade { chrome.model.grade = grade }
        let detail = q.rttMs > 0 ? ChromeL10n.qualityDetail(rtt: q.rttMs, kbps: q.bandwidthKbps) : ""
        if chrome.model.qualityDetail != detail { chrome.model.qualityDetail = detail }
    }

    private func updateHUD() {
        let now = CACurrentMediaTime()
        let snap = renderer.stats.snapshot()
        var presentedFPS = 0.0, remoteFPS = 0.0, mpps = 0.0
        if let last = hudLast, now > last.time {
            let dt = now - last.time
            presentedFPS = Double(snap.presentedFrames &- last.stats.presentedFrames) / dt
            remoteFPS = Double(snap.remoteUpdates &- last.stats.remoteUpdates) / dt
            mpps = Double(snap.uploadedPixels &- last.stats.uploadedPixels) / dt / 1_000_000
        }
        hudLast = (now, snap)
        let since = snap.lastUpdateTime > 0 ? String(format: "%.0f ms", (now - snap.lastUpdateTime) * 1000) : L10n.hudNever
        let scale = requestedDisplay.map { "\($0.desktopScale)%" } ?? "—"
        let drawable = desktopView.layer.map { _ in
            "\(Int(desktopView.bounds.width * desktopView.backingScale))×\(Int(desktopView.bounds.height * desktopView.backingScale))"
        } ?? "—"
        let maxFPS = window?.screen?.maximumFramesPerSecond ?? 0
        let stateText: String
        switch phase {
        case .connected: stateText = "connected"
        case .connecting: stateText = "connecting"
        case .reconnecting: stateText = "reconnecting"
        case .disconnected: stateText = "disconnected"
        }
        hudModel.rows = [
            .init(key: L10n.hudPresented, value: String(format: "%.0f fps", presentedFPS)),
            .init(key: L10n.hudRemoteUpdates, value: String(format: "%.0f /s", remoteFPS)),
            .init(key: L10n.hudResolution, value: "\(snap.remoteWidth)×\(snap.remoteHeight) @ \(scale)"),
            .init(key: L10n.hudDrawable, value: drawable),
            .init(key: L10n.hudLastFrame, value: since),
            .init(key: L10n.hudUpload, value: String(format: "%.1f Mpx/s", mpps)),
            .init(key: L10n.hudDisplay, value: "\(maxFPS) Hz max"),
            .init(key: L10n.hudState, value: stateText),
        ]
        if !optimizerAdjusted.isEmpty {
            hudModel.rows.append(.init(key: HostSetupL10n.hudAdjusted, value: optimizerAdjusted.joined(separator: ", ")))
        }
        // Renderer track: frame interpolation rows (source / output fps, generated / dropped …).
        hudModel.rows += renderer.interpolationHUDRows(now: now).map { .init(key: $0.0, value: $0.1) }
        hudModel.rows += multiHUDRows(now: now).map { .init(key: $0.0, value: $0.1) }
        hudModel.rows += colourHUDRows().map { .init(key: $0.0, value: $0.1) }
        if let s = session {
            var rows = s.engineStats()
            if codecAllowsH264, !h264Session, !hevcSession, let i = rows.firstIndex(where: { $0.0 == L10n.hudCodec }) {
                rows[i].1 += " — " + L10n.hudNoH264AtThisSize
            }
            setEngineStats(rows)
        }
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        guard let window else { return }
        if activeSheet == nil, window.firstResponder !== desktopView { window.makeFirstResponder(desktopView) }
        sessionWindowDidBecomeKey(desktopView)
    }

    func windowDidResignKey(_ notification: Notification) {
        sessionWindowDidResignKey(desktopView)
    }

    /// Any window of the session became key. Focus that only moves between the session's own
    /// windows keeps held keys held and sends no focus-in (multimon.md §5).
    func sessionWindowDidBecomeKey(_ view: MetalDesktopView) {
        if let w = view.window, activeSheet == nil || w !== window, w.firstResponder !== view { w.makeFirstResponder(view) }
        captureSuspended = false
        let sibling = sessionFocused
        view.focusGained(sync: !sibling)
        sessionFocused = true
        if !sibling {
            notifyClipboard()
            startClipboardPoll()
        }
        applyPresentationOptions()
    }

    func sessionWindowDidResignKey(_ view: MetalDesktopView) {
        // The new key window is known only after this notification.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isClosing else { return }
            let key = NSApp.keyWindow
            if let key, self.isSessionWindow(key) { return }       // moved to a sibling
            if let key, let parent = key.sheetParent, self.isSessionWindow(parent) {
                view.focusLost(); self.sessionFocused = false; self.stopShortcutCapture(); return
            }
            view.focusLost()
            self.sessionFocused = false
            self.stopShortcutCapture()
            self.clipboardTimer?.invalidate()
            self.clipboardTimer = nil
            guard self.anyFullScreen else { return }
            // Give the Dock and menu bar back unless the new key window is another full-screen
            // session (it sets them itself). App deactivation restores them anyway.
            if let other = key.flatMap(SessionManager.shared.controller(owning:)), other.anyFullScreen { return }
            if key == nil, !NSApp.isActive { return }
            NSApp.presentationOptions = []
        }
    }

    /// Output is suppressed only when every window of the session is hidden.
    func sessionWindowOcclusionChanged() {
        let visible = sessionWindows.contains { $0.occlusionState.contains(.visible) && !$0.isMiniaturized }
        guard occluded == visible else { return }
        occluded = !visible
        session?.setOutputSuppressed(!visible)
        // Idle wake-ups (perf2.md): link grade and adaptive Retina only while something is visible.
        if occluded {
            gradeTimer?.invalidate()
            gradeTimer = nil
            adaptiveTimer?.invalidate()
            adaptiveTimer = nil
        } else if state == .connected {
            startGradeTimer()
            if adaptiveTimer == nil { startAdaptiveRetina() }
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if let window, window.occlusionState.contains(.visible), !window.isMiniaturized {
            desktopView.windowVisibilityChanged()
        }
        sessionWindowOcclusionChanged()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        if isFullScreen { NSApp.presentationOptions = [] }
        sessionWindowOcclusionChanged()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        if reenterFullScreenOnDeminiaturize {
            reenterFullScreenOnDeminiaturize = false
            setBorderlessFullScreen(true)
        }
        desktopView.windowVisibilityChanged()
        sessionWindowOcclusionChanged()
    }

    func windowDidChangeScreen(_ notification: Notification) {
        desktopView.updateFrameRateRange()
        desktopViewSizeChanged()
        updateChromeModel()
        if multiActive, let slot = primarySlot, slot.form == .window { windowMovedDisplay(entry: slot.entryID, window: window) }
    }

    func windowWillClose(_ notification: Notification) {
        teardown()
    }
}

// MARK: - diagnostics (tests)

extension SessionWindowController {
    func hudModelRowsForTest() -> [String] {
        (hudModel.rows + hudModel.engineRows).map { "\($0.key)=\($0.value)" }
    }

    func overlayDescriptionForTest() -> String {
        String(describing: overlayModel.phase)
    }
}

// MARK: - multi-monitor (multimon.md §8 B5) and display-mode reconnects (H.264 envelope)
//
// Session model: this controller's window shows the remote primary monitor; every other remote
// monitor gets a MonitorWindowController. All views share the renderer (one desktop), the
// keyboard translator and the pointer coalescer. Layout changes go over Display Control when
// Windows takes them live, else (and when Windows ignored one for 2.5 s, or the H.264 envelope
// is crossed) the session reconnects quietly with the layout as the connect-time layout.

extension SessionWindowController {
    // MARK: session windows

    var sessionWindows: [NSWindow] { ([window] + monitorWindows.values.map(\.window)).compactMap { $0 } }
    var allViews: [MetalDesktopView] { [desktopView] + monitorWindows.values.map(\.view) }

    func isSessionWindow(_ w: NSWindow) -> Bool {
        w === window || monitorWindows.values.contains { $0.window === w }
    }

    func view(in w: NSWindow) -> MetalDesktopView? {
        w === window ? desktopView : monitorWindows.values.first { $0.window === w }?.view
    }

    /// Some window of the session is borderless full screen.
    var anyFullScreen: Bool {
        isFullScreen || monitorWindows.values.contains { $0.isFullScreen && $0.isShown }
    }

    // MARK: H.264 envelope

    /// The profile lets the server use H.264 at all.
    var codecAllowsH264: Bool { profile.performance.codec.allowsVideoCodec }

    /// codec-verification.md, "HEVC size policy": the H.264 size wall does not apply while the
    /// server runs this session in HEVC (now, or remembered for this host before connecting).
    var hevcSession: Bool {
        if let v = session?.videoCodecState(), !v.codec.isEmpty { return v.isHEVC }
        return profile.performance.codec.offersHEVC
            && HostCodecMemory.shared.sendsHEVC(host: profile.host, port: profile.port)
    }

    /// Every 2 s while connected (updateGrade): remember whether this host sends HEVC, and
    /// recover from a frozen picture. Measured on the real Windows 11 host: after one lost HEVC
    /// picture every following frame failed for as long as we watched (> 7 s); neither the
    /// facade's Refresh Rect nor a Suppress Output toggle brought a key frame. Only a new
    /// connection does: so a failure run that outlives one tick (2–4 s), or a graphics channel
    /// that closed under a live session, gets a quiet reconnect (same path as a display-mode
    /// switch: last frame stays, no overlay), at most once a minute. An AV1 failure also takes
    /// AV1 off for this host (HostCodecMemory, a week).
    private func noteVideoCodec() {
        guard state == .connected, let v = session?.videoCodecState() else { return }
        if v.capsVersion != 0, !v.codec.isEmpty {
            HostCodecMemory.shared.note(host: profile.host, port: profile.port, hevc: v.isHEVC,
                                        offeredHEVC: profile.performance.codec.offersHEVC)
        }
        // a run still open at two ticks in a row: no good video frame for 2 s or more
        let stuck = v.failureRun > 0 && codecFailuresSeen > 0
        let closed = v.gfxChannelClosed > gfxClosedSeen
        codecFailuresSeen = v.failureRun > 0 ? v.codecFailures : 0
        gfxClosedSeen = v.gfxChannelClosed
        guard stuck || closed else { return }
        let now = CACurrentMediaTime()
        guard now - lastCodecRecovery > 60 else { return }
        lastCodecRecovery = now
        if v.lastFailedCodec == 0x01 { // AV1
            HostCodecMemory.shared.noteAV1Failure(host: profile.host, port: profile.port)
        }
        NSLog("Naru: codec recovery reconnect (failures %llu, run %u, codec 0x%x, gfx closed %u)",
              v.codecFailures, v.failureRun, v.lastFailedCodec, v.gfxChannelClosed)
        codecFailuresSeen = 0
        gfxClosedSeen = 0
        switchDisplayMode(notice: L10n.pictureStalledReconnecting, symbol: "arrow.clockwise")
    }

    static func fitsCodec(_ d: RemoteDisplay) -> Bool {
        MultiMonitorLayout.fitCodecLimits(width: d.width, height: d.height) == (d.width, d.height)
    }

    /// Per monitor: Windows encodes one GFX surface per monitor. Evidence (real Windows 11):
    /// live layouts with desktops of 4800×1080, 4160×1600 and 7680×2160 (every monitor inside
    /// the envelope) in a session that connected at 1920×1080 were honoured and kept running,
    /// while one monitor of 4112×2582 ended the session (multimon.md §14).
    static func fitsCodec(_ l: RemoteLayout) -> Bool {
        l.monitors.allSatisfy { MultiMonitorLayout.fitCodecLimits(width: $0.rect.width, height: $0.rect.height) == ($0.rect.width, $0.rect.height) }
    }

    /// `.nativeResolution`: nil = a live resize / layout is fine; else a display-mode reconnect
    /// is needed after the returned delay (0 = now). Into the envelope only once the size has
    /// settled for `modeSwitchSettle`; never more than one switch per `modeSwitchMinInterval`.
    func modeSwitchNeeded(inside: Bool) -> TimeInterval? {
        guard profile.display.largeDesktopPolicy == .nativeResolution, codecAllowsH264 else { return nil }
        // HEVC: no size wall, live resize works (real host, single monitor 4112×2582). Multi-monitor
        // HEVC is not measured yet: keep the H.264 rule there.
        if hevcSession, !multiActive { return nil }
        let now = CACurrentMediaTime()
        let interval = lastModeSwitch + Self.modeSwitchMinInterval - now
        if h264Session, !inside { return max(0, interval) }
        if !h264Session, inside { return max(0, max(interval, lastSizeChange + Self.modeSwitchSettle - now)) }
        return nil
    }

    /// Reconnects with the wanted size / layout as the connect-time one: a fresh engine session
    /// in the same window(s) and the same Windows session. The last frame stays on screen (the
    /// renderer keeps it until the new desktop is painted), no overlay, no "reconnecting" state;
    /// a small notice says what happens. Not counted by the engine's storm guard (a new engine
    /// session) nor by the window's unstable-link logic (not an automatic reconnect).
    func switchDisplayMode(notice: String = L10n.switchingDisplayMode, symbol: String = "display") {
        guard !isClosing, state == .connected, let s = session else { return }
        lastModeSwitch = CACurrentMediaTime()
        NSLog("Naru: display-mode reconnect (H.264 session now: %@)", h264Session ? "yes" : "no")
        noticeModel.post(notice, symbol: symbol, duration: 3)
        desktopView.focusLost()
        sessionFocused = false
        quietConnect = true
        s.close()
        session = nil
        connect()
        modeSwitchCountForTest += 1
    }

    /// Host setup: "applies on the next connection" — the same quiet reconnect as a display-mode
    /// switch (fresh engine session, same Windows session, last frame stays), with its own notice.
    func hostSetupReconnect() {
        guard !isClosing, let s = session else { return }
        desktopView.focusLost()
        sessionFocused = false
        quietConnect = true
        s.close()
        session = nil
        connect()
    }

    /// Host setup notices (non-blocking banner).
    func postHostSetupNotice(_ text: String, symbol: String, duration: TimeInterval = 12) {
        noticeModel.post(text, symbol: symbol, duration: duration)
    }

    // MARK: plan

    private func slotKey(_ slot: MonitorPlan.Slot) -> Int {
        let name = "\(slot.entryID.uuidString)#\(slot.column)"
        if let k = slotKeys[name] { return k }
        let k = (slotKeys.values.max() ?? 0) + 1
        slotKeys[name] = k
        return k
    }

    /// The profile's display settings with this session's overrides (⌃⌥⌘F form, notch, the
    /// display a window was moved to).
    private func effectiveSettings() -> DisplaySettings {
        var d = profile.display
        d.useNotchArea = useNotchArea
        d.monitors = d.monitors.map { e in
            var e = e
            if let f = formOverride { e.form = f }
            if e.form == .window, let u = windowDisplay[e.id] { e.displayUUID = u }
            return e
        }
        return d
    }

    private func computePlan() -> MonitorPlan {
        var maxMonitors = 16
        var maxArea: Int?
        if let caps = session?.displayCaps, caps.available, caps.max_monitors > 0 {
            maxMonitors = Int(caps.max_monitors)
            if caps.max_area_factor_a > 0, caps.max_area_factor_b > 0 {
                maxArea = Int(caps.max_monitors) * Int(caps.max_area_factor_a) * Int(caps.max_area_factor_b)
            }
        }
        return MonitorPlan.make(settings: effectiveSettings(), displays: DisplayArrangement.current(),
                                windowSizes: windowSizes, retinaDemoted: retinaDemoted, maxMonitors: maxMonitors,
                                maxTotalArea: maxArea,
                                codecLimits: profile.display.largeDesktopPolicy == .preferH264,
                                primaryDisplayUUID: allPrimaryUUID, allDisplaysForm: formOverride ?? .fullScreen)
    }

    /// "All displays": remember the display the session window is on as the primary's.
    private func noteAllDisplaysPrimary() {
        guard profile.display.monitorMode == .all else { return }
        allPrimaryUUID = window?.screen.flatMap(DisplayArrangement.localDisplay(for:))?.uuid
    }

    func keyedRects(_ l: RemoteLayout) -> [Int: PixelRect] {
        var out: [Int: PixelRect] = [:]
        for m in l.monitors { if let k = keyForSlot[m.displayID] { out[k] = m.rect } }
        return out
    }

    var primarySlot: MonitorPlan.Slot? {
        monitorPlan?.slots.first { keyForSlot[$0.display.id] == primaryKey }
    }

    private static func nsRect(_ r: MMRect) -> NSRect { NSRect(x: r.x, y: r.y, width: r.width, height: r.height) }

    // MARK: entering / leaving

    /// start(): the profile's layout from the first connect.
    func startMulti() {
        multiWanted = true
        noteAllDisplaysPrimary()
        startDisplayObserver()
        let plan = computePlan()
        postPlanNotes(plan)
        if plan.slots.count >= 2 {
            applyPlan(plan, initial: true)
        } else if let slot = plan.slots.first {
            // one usable display: one window in that display's form, the ordinary path
            let screen = DisplayArrangement.screen(for: slot.display.displayID) ?? NSScreen.main
            if slot.form == .fullScreen {
                setBorderlessFullScreen(true, screen: screen)
            } else if let window, let screen, let w = slot.display.contentWidth, let h = slot.display.contentHeight {
                var f = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: w, height: h))
                f.origin = NSPoint(x: screen.visibleFrame.midX - f.width / 2, y: screen.visibleFrame.midY - f.height / 2)
                window.setFrame(f, display: true)
            }
        }
    }

    private func startDisplayObserver() {
        guard displayObserver == nil else { return }
        let o = DisplayArrangementObserver()
        o.onChange = { [weak self] _ in self?.displaysChanged() }
        o.start()
        displayObserver = o
    }

    /// ⌃⌥⌘D from one window: the profile's monitor layout, live or by reconnecting.
    func enterMultiFromSingle() {
        multiWanted = true
        serverIsSingle = false
        noteAllDisplaysPrimary()
        startDisplayObserver()
        let plan = computePlan()
        guard plan.slots.count >= 2 else {
            NSSound.beep()
            noticeModel.post(L10n.multiNeedsDisplays, symbol: "rectangle.split.2x1", duration: 6)
            return
        }
        applyPlan(plan, initial: state != .connected)
        sendOrReconnect()
    }

    /// Back to one window (⌃⌥⌘D, a single-monitor server, or fewer than two usable displays).
    /// The window keeps showing its monitor until the one-monitor desktop is on screen.
    func leaveMulti(userInitiated: Bool, notice: String? = nil) {
        guard multiActive else { return }
        if userInitiated { multiWanted = false }
        multiActive = false
        [layoutTimeout, collapseTimer, relayoutTimer, revealWindowsTimer, sendRetryTimer].forEach { $0?.invalidate() }
        for mw in monitorWindows.values {
            if let w = mw.window { chrome.detach(window: w) }
            mw.shutdown()
        }
        monitorWindows.removeAll()
        renderer.setMultiMonitor(false)
        desktopView.multiMonitorInput = false
        multiFullScreenFrame = nil
        if isFullScreen, let screen = window?.screen { applyFullScreenFrame(on: screen) }
        if let name = multiAutosaveName, let window, !isFullScreen {
            window.setFrameAutosaveName(name)
            multiAutosaveName = nil
        }
        plannedLayout = nil
        monitorPlan = nil
        if let notice { noticeModel.post(notice, symbol: "rectangle", duration: 10) }
        updateChromeModel()
        applyPresentationOptions()
        screensChanged()
        // one monitor again: the ordinary resize path (Display Control; mode switch if needed)
        lastRequested = nil
        if state == .connected, let s = session {
            if s.canResize {
                if resizeReadyAt == nil { resizeReadyAt = CACurrentMediaTime() }
                scheduleResize(after: 0.1)
            } else {
                // Display Control not (yet) there — right after a connect its caps follow within
                // a second and the can-resize poll sends the size; a server without it gets the
                // one-monitor size by reconnecting.
                Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, !self.multiActive, self.state == .connected, self.session?.canResize == false else { return }
                        self.switchDisplayMode()
                    }
                }
            }
        }
    }

    /// Lays the session's windows out for `plan` (creates / closes / moves windows). `initial`:
    /// show new windows at once (connecting); otherwise a new window waits until the desktop
    /// with its monitor is on screen (no black window, no old layout in it).
    private func applyPlan(_ plan: MonitorPlan, initial: Bool) {
        placingWindows = true
        defer { DispatchQueue.main.async { [weak self] in self?.placingWindows = false } }
        monitorPlan = plan
        let layout = plan.layout()
        plannedLayout = layout
        keyForSlot = [:]
        for slot in plan.slots { keyForSlot[slot.display.id] = slotKey(slot) }
        let primarySlotID = layout.primary?.displayID ?? plan.slots[0].display.id
        primaryKey = keyForSlot[primarySlotID]
        multiActive = true
        renderer.setMultiMonitor(true)
        renderer.planMonitors(keyedRects(layout), primaryKey: primaryKey)
        desktopView.monitorKey = primaryKey
        desktopView.wholeIfMissing = true
        desktopView.multiMonitorInput = true

        var keep = Set<Int>()
        for m in layout.monitors {
            guard let slot = plan.slot(for: m.displayID), let key = keyForSlot[m.displayID] else { continue }
            if key == primaryKey { placeOwnWindow(slot, m); continue }
            keep.insert(key)
            let mw = monitorWindows[key] ?? makeMonitorWindow(key: key, slot: slot, number: keep.count + 1)
            mw.entryID = slot.entryID
            placeMonitorWindow(mw, slot, m)
            if initial || renderer.shownMonitorKeys().contains(key) { mw.show() }
        }
        for (key, mw) in monitorWindows where !keep.contains(key) {
            if let w = mw.window { chrome.detach(window: w) }
            mw.shutdown()
            monitorWindows.removeValue(forKey: key)
        }
        if monitorWindows.values.contains(where: { !$0.isShown }) {
            revealWindowsTimer?.invalidate()
            revealWindowsTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.monitorWindows.values.forEach { $0.show() } }
            }
        }
        updateChromeModel()
        applyPresentationOptions()
    }

    private func makeMonitorWindow(key: Int, slot: MonitorPlan.Slot, number: Int) -> MonitorWindowController {
        let mw = MonitorWindowController(owner: self, key: key, renderer: renderer, keyboard: profile.keyboard,
                                         translator: desktopView.translator, pointer: desktopView.pointer,
                                         overlayModel: overlayModel,
                                         title: L10n.titleWithState(profile.displayName, L10n.monitorNumber(number)))
        syncOverlay(on: mw.overlayHost)
        mw.view.remoteDesktopResized(width: remoteSize.width, height: remoteSize.height)
        mw.view.setRemoteCursor(lastCursor)
        applyHDRAllowed(to: mw.view)
        monitorWindows[key] = mw
        return mw
    }

    private func placeMonitorWindow(_ mw: MonitorWindowController, _ slot: MonitorPlan.Slot, _ m: RemoteMonitor) {
        guard let w = mw.window else { return }
        let screen = DisplayArrangement.screen(for: slot.display.displayID) ?? NSScreen.main ?? NSScreen.screens[0]
        if slot.form == .fullScreen {
            let frame = Self.nsRect(m.source)
            mw.placeFullScreen(frame: frame)
            let inset = screen.safeAreaInsets.top
            chrome.attach(window: w, topInset: inset > 0 && frame.maxY > screen.frame.maxY - inset ? inset : 0, fullScreen: true)
        } else {
            mw.placeWindow(contentSize: NSSize(width: m.source.width, height: m.source.height), on: screen)
            chrome.attach(window: w, topInset: 0, fullScreen: false)
        }
    }

    /// This window becomes the remote primary monitor's window.
    private func placeOwnWindow(_ slot: MonitorPlan.Slot, _ m: RemoteMonitor) {
        guard let window else { return }
        let screen = DisplayArrangement.screen(for: slot.display.displayID) ?? window.screen ?? NSScreen.main
        if slot.form == .fullScreen {
            multiFullScreenFrame = Self.nsRect(m.source)
            if isFullScreen, let screen { applyFullScreenFrame(on: screen) } else { setBorderlessFullScreen(true, screen: screen) }
        } else {
            multiFullScreenFrame = nil
            if isFullScreen { setBorderlessFullScreen(false, screen: screen) }
            // the session's windowed monitor frames are not the profile's saved window frame
            if !window.frameAutosaveName.isEmpty {
                multiAutosaveName = window.frameAutosaveName
                window.setFrameAutosaveName("")
            }
            let size = NSSize(width: m.source.width, height: m.source.height)
            var f = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
            if let screen {
                let v = screen.visibleFrame
                if window.screen == screen, v.intersects(window.frame) {
                    f.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - f.height)
                } else {
                    f.origin = NSPoint(x: v.midX - f.width / 2, y: v.midY - f.height / 2)
                }
            }
            if desktopView.bounds.size != size || window.frame != f { window.setFrame(f, display: true) }
        }
    }

    private func postPlanNotes(_ plan: MonitorPlan) {
        for note in plan.notes {
            switch note {
            case .displayAbsentSkipped(_, let name): noticeModel.post(L10n.monitorDisplayAbsent(name), symbol: "display.trianglebadge.exclamationmark", duration: 10)
            case .displayAbsentMovedToMain(_, let name): noticeModel.post(L10n.monitorWindowMovedToMain(name), symbol: "macwindow", duration: 10)
            default: break
            }
        }
    }

    // MARK: changes

    func scheduleRelayout(after delay: TimeInterval, reason: String) {
        relayoutTimer?.invalidate()
        relayoutTimer = Timer.scheduledTimer(withTimeInterval: max(0.05, delay), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.relayout(reason: reason) }
        }
    }

    /// Recomputes the plan from the displays, windows and overrides now; re-lays out the
    /// windows and, when the layout changed, sends it.
    func relayout(reason: String) {
        guard multiActive, !isClosing else { return }
        if allViews.contains(where: \.inLiveResize) { return } // viewDidEndLiveResize comes back
        if let slot = primarySlot, slot.form == .window { windowSizes[slot.entryID] = (desktopView.bounds.width, desktopView.bounds.height) }
        for mw in monitorWindows.values where mw.form == .window && mw.isShown {
            if let e = mw.entryID { windowSizes[e] = (mw.contentSize.width, mw.contentSize.height) }
        }
        let plan = computePlan()
        guard plan.slots.count >= 2 else {
            leaveMulti(userInitiated: false, notice: L10n.displaysChangedOneWindow)
            return
        }
        if plan.notes != monitorPlan?.notes { postPlanNotes(plan) }
        let old = plannedLayout
        applyPlan(plan, initial: state != .connected)
        guard let new = plannedLayout, new != old else { return }
        if old?.monitors.map(\.rect) != new.monitors.map(\.rect) { lastSizeChange = CACurrentMediaTime() }
        NSLog("Naru: monitor layout (%@): %@", reason, new.monitors.map { "\($0.rect)" }.joined(separator: " "))
        sendOrReconnect()
    }

    /// Sends the planned layout over Display Control, or reconnects with it when Windows would
    /// ignore it live (3+ monitors not in one row/column), when there is no Display Control, or
    /// when the H.264 envelope is crossed (`.nativeResolution`).
    func sendOrReconnect() {
        sendRetryTimer?.invalidate()
        guard let layout = plannedLayout else { return }
        renderer.planMonitors(keyedRects(layout), primaryKey: primaryKey)
        guard state == .connected, let s = session else { return } // connect() takes the planned layout
        if let wait = modeSwitchNeeded(inside: Self.fitsCodec(layout)) {
            if wait > 0 {
                NSLog("Naru: layout waits %.1f s before a display-mode reconnect", wait)
                sendRetryTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated { self?.sendOrReconnect() }
                }
                return
            }
            return switchDisplayMode()
        }
        let monitors = MonitorEngineBridge.engineMonitors(from: layout)
        guard MonitorEngineBridge.windowsTakesLive(monitors), s.displayCaps?.available == true else {
            NSLog("Naru: layout of %d monitors is applied by reconnecting", monitors.count)
            return switchDisplayMode()
        }
        let status = s.setMonitorLayout(layout)
        switch status {
        case NARU_LAYOUT_OK: armLayoutTimeout()
        case NARU_LAYOUT_UNSUPPORTED, NARU_LAYOUT_WRONG_STATE: switchDisplayMode()
        default:
            NSLog("Naru: monitor layout refused: %s", naru_layout_status_string(status))
            noticeModel.post(L10n.monitorLayoutRefused, symbol: "exclamationmark.triangle.fill", duration: 8)
        }
    }

    /// Real Windows silently ignores some live layouts (multimon.md §13): no desktop change
    /// within 2.5 s of a send → reconnect with the layout.
    func armLayoutTimeout() {
        layoutTimeout?.invalidate()
        guard multiActive else { return }
        layoutTimeout = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.multiActive, self.state == .connected, let planned = self.plannedLayout,
                      let r = self.session?.monitorReport() else { return }
                if r.matches(planned) || !r.awaitingServer { return }
                NSLog("Naru: the server did not answer the monitor layout; reconnecting with it")
                self.switchDisplayMode()
            }
        }
    }

    func rdpSession(_ s: RDPSession, monitorLayout l: ServerMonitorLayout) {
        guard s === session else { return }
        serverLayout = l
        guard multiActive, let planned = plannedLayout else { return }
        switch l.verdict {
        case .honoured:
            collapseTimer?.invalidate()
            renderer.applyServerMonitors(width: l.desktopWidth, height: l.desktopHeight, originX: l.originX,
                                         originY: l.originY, monitors: l.monitors.map(\.rect))
            if l.matches(planned) {
                layoutTimeout?.invalidate()
            } else if !l.awaitingServer {
                // the server kept fewer monitors (MaxNumMonitors / area budget): close the rest
                var dropped = false
                for m in planned.monitors where l.reported(for: m) == nil {
                    if let key = keyForSlot[m.displayID], key != primaryKey, let mw = monitorWindows.removeValue(forKey: key) {
                        if let w = mw.window { chrome.detach(window: w) }
                        mw.shutdown()
                        dropped = true
                    }
                }
                if dropped { noticeModel.post(L10n.monitorsTruncated(l.monitors.count), symbol: "rectangle.split.2x1", duration: 10) }
            }
        case .single, .mismatch:
            guard !l.awaitingServer else { return }
            // Windows answers a layout with two desktop changes; decide on the settled one.
            collapseTimer?.invalidate()
            collapseTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.multiActive, let r = self.session?.monitorReport(),
                          r.verdict == .single || r.verdict == .mismatch, !r.awaitingServer else { return }
                    NSLog("Naru: the server keeps one desktop (%d×%d, %@); using one window",
                          r.desktopWidth, r.desktopHeight, String(describing: r.verdict))
                    self.serverIsSingle = true
                    self.leaveMulti(userInitiated: false, notice: L10n.serverSingleMonitor)
                }
            }
        case .pending:
            break
        }
    }

    /// The renderer put a desktop on screen: windows waiting for their monitor appear now.
    func desktopShown(_ keys: Set<Int>) {
        for (key, mw) in monitorWindows where !mw.isShown && keys.contains(key) { mw.show() }
        if monitorWindows.values.allSatisfy(\.isShown) { revealWindowsTimer?.invalidate() }
        updateChromeModel()
    }

    /// Displays were added / removed / re-arranged (settled).
    private func displaysChanged() {
        guard multiWanted, !isClosing else { return }
        if multiActive {
            relayout(reason: "displays changed")
        } else if !serverIsSingle {
            let plan = computePlan()
            guard plan.slots.count >= 2 else { return }
            applyPlan(plan, initial: state != .connected)
            sendOrReconnect()
        }
    }

    /// ⌃⌥⌘F / green button / bar / overlay in multi mode: every monitor full screen ↔ every
    /// monitor a window (on the same displays).
    func toggleMultiFullScreen() {
        let anyFull = monitorPlan?.slots.contains { $0.form == .fullScreen } ?? false
        if anyFull {
            formOverride = .window
        } else {
            let profileHasFullScreen = profile.display.monitorMode == .all
                || profile.display.monitors.contains { $0.form == .fullScreen }
            formOverride = profileHasFullScreen ? nil : .fullScreen
        }
        relayout(reason: "form")
        updateChromeModel()
    }

    /// A windowed monitor was moved to another display: it now stands for that display (its
    /// scale follows); within a display, moving changes nothing remotely.
    func windowMovedDisplay(entry: UUID?, window w: NSWindow?) {
        // "all displays": every display has its own monitor; a window stays bound to its display
        guard profile.display.monitorMode != .all else { return }
        guard multiActive, !placingWindows, let e = entry, let screen = w?.screen, let d = DisplayArrangement.localDisplay(for: screen),
              let plan = monitorPlan else { return }
        // a display with a full-screen monitor of this session cannot take a window as well
        if plan.slots.contains(where: { $0.form == .fullScreen && $0.display.displayID == d.id }) { return }
        let current = windowDisplay[e] ?? profile.display.monitors.first { $0.id == e }?.displayUUID
        guard current != d.uuid else { return }
        windowDisplay[e] = d.uuid
        scheduleRelayout(after: 0.3, reason: "window moved to \(d.name)")
    }

    func monitorWindowChangedScreen(_ mw: MonitorWindowController) {
        guard mw.form == .window else { return }
        windowMovedDisplay(entry: mw.entryID, window: mw.window)
    }

    // MARK: HUD

    func multiHUDRows(now: CFTimeInterval) -> [(String, String)] {
        var rows: [(String, String)] = []
        let views = allViews
        let dt = hudLastViewTime > 0 ? now - hudLastViewTime : 0
        var fps: [String] = []
        for v in views {
            let last = hudLastViewCounts[v.interpolationViewID] ?? v.presentedCount
            let rate = dt > 0 ? Double(v.presentedCount &- last) / dt : 0
            hudLastViewCounts[v.interpolationViewID] = v.presentedCount
            let hz = v.window?.screen?.maximumFramesPerSecond ?? 0
            fps.append(String(format: "%.0f/%d", rate, hz))
        }
        hudLastViewTime = now
        guard multiActive || serverLayout != nil else { return rows }
        if views.count > 1 { rows.append((L10n.hudPerViewFPS, fps.joined(separator: " · "))) }
        if let l = serverLayout {
            let verdict: String
            switch l.verdict {
            case .honoured: verdict = "honoured"
            case .single: verdict = "single"
            case .mismatch: verdict = "mismatch"
            case .pending: verdict = "pending"
            }
            rows.append((L10n.hudDisplays, "\(l.monitors.count) · \(l.desktopWidth)×\(l.desktopHeight) · \(verdict)\(l.awaitingServer ? " (waiting)" : "")"))
            rows.append((L10n.hudLayout, l.monitors.map { "\($0.isPrimary ? "*" : "")\($0.width)×\($0.height)@\($0.left),\($0.top)" }.joined(separator: " ")))
        }
        rows.append((L10n.hudDesktopTextures, renderer.desktopLayoutDescription()))
        return rows
    }

    /// Tests.
    var monitorWindowsForTest: [MonitorWindowController] { monitorWindows.values.sorted { $0.key < $1.key } }
    func plannedRectForTest(key: Int) -> PixelRect? { plannedLayout.map(keyedRects)?[key] }
    func refreshDisplaysForTest() { displayObserver?.refreshNow() }
    var h264SessionForTest: Bool { h264Session }
}
