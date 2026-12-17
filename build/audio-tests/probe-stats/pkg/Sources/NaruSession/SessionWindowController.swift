import AppKit
import AVFoundation
import NaruModel
import NaruRDP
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
    private let overlayHost: NSHostingView<OverlayView>
    private let hudModel = HUDModel()
    private let hudHost: NSHostingView<HUDView>
    private var hintHost: NSView?
    private var hintShown = false
    /// The escape UI: connection bar, hint, ⌃⌥⌘ actions (SessionChrome/).
    let chrome = SessionChromeController()
    private let noticeModel = NoticeModel()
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
        profile = request.profile
        username = request.profile.username
        domain = request.profile.domain
        password = request.password
        gatewayPassword = request.gatewayPassword
        renderer.setSmoothScaling(request.profile.display.smoothScaling)
        // Renderer track: client-side frame interpolation from the profile (off by default).
        renderer.setFrameInterpolation(InterpolationMode(multiplier: request.profile.performance.frameInterpolation.multiplier))
        desktopView = MetalDesktopView(renderer: renderer, keyboard: request.profile.keyboard)
        overlayHost = NSHostingView(rootView: OverlayView(model: overlayModel))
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
        overlayModel.onLeaveFullScreen = { [weak self] in self?.setBorderlessFullScreen(false) }

        chrome.model.host = request.profile.displayName
        chrome.model.captureOn = request.profile.keyboard.captureSystemShortcuts
        chrome.model.multiMonitorAvailable = false // multi-monitor windows: multimon.md phase 2
        chrome.onAction = { [weak self] action in self?.perform(action) }
        chrome.attach(window: window, topInset: 0, fullScreen: false)
        updateChromeModel()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.screensChanged() } }
        // ⌃⌥⌘⎋ lasts until the session is clicked (a click on the bar does not count).
        mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.captureSuspended, let w = event.window, w === self.window,
                  !self.chrome.isPointerOverChrome(window: w, pointInWindow: event.locationInWindow)
            else { return event }
            self.captureSuspended = false
            self.desktopViewFocusChanged(true)
            return event
        }

        // macOS does not deliver keyUp to the first responder while ⌘ is held: route it.
        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            guard let self, event.window === self.window, event.modifierFlags.contains(.command),
                  self.window?.firstResponder === self.desktopView else { return event }
            self.desktopView.keyUp(with: event)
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

    private func handleLocalShortcutEvent(_ event: NSEvent) -> Bool {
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
        case .toggleFullScreen: setBorderlessFullScreen(!isFullScreen)
        case .minimize:
            // A borderless window cannot be miniaturised (measured: miniaturize(_:) is a no-op).
            // Leave full screen first and come back to it when the window is restored.
            if isFullScreen {
                setBorderlessFullScreen(false)
                reenterFullScreenOnDeminiaturize = true
            }
            window?.miniaturize(nil)
        case .toggleDisplays:
            // One window <-> the profile's monitor layout needs the multi-monitor windows
            // (multimon.md phase 2); until then say why nothing happens.
            NSSound.beep()
            if !profile.display.usesMultipleMonitors {
                noticeModel.post(L10n.monitorLayoutUnavailable, symbol: "rectangle.split.2x1", duration: 6)
            }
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
            if isFullScreen, let screen = window?.screen { applyFullScreenFrame(on: screen) }
            updateChromeModel()
        case .toggleShortcutCapture:
            captureOverride = !captureShortcuts
            captureSuspended = false
            if captureShortcuts, window?.firstResponder === desktopView { desktopViewFocusChanged(true) } else { stopShortcutCapture() }
            updateChromeModel()
        case .togglePin, .hideBar:
            break // the chrome controller handled it
        }
    }

    private(set) var lastActionForTest: ChromeAction?

    private var useNotchArea: Bool { notchOverride ?? profile.display.useNotchArea }
    private var captureShortcuts: Bool { captureOverride ?? profile.keyboard.captureSystemShortcuts }

    private func updateChromeModel() {
        let m = chrome.model
        let notched = (window?.screen?.safeAreaInsets.top ?? 0) > 0
        if m.isFullScreen != isFullScreen { m.isFullScreen = isFullScreen }
        if m.notchAvailable != (isFullScreen && notched) { m.notchAvailable = isFullScreen && notched }
        if m.notchOn != useNotchArea { m.notchOn = useNotchArea }
        if m.captureOn != captureShortcuts { m.captureOn = captureShortcuts }
        if overlayModel.isFullScreen != isFullScreen { overlayModel.isFullScreen = isFullScreen }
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
        if window.frame != frame { window.setFrame(frame, display: true) }
        chrome.attach(window: window, topInset: inset > 0 && useNotchArea ? inset : 0, fullScreen: true)
        updateChromeModel()
    }

    /// Hide the Dock and menu bar while a full-screen session window is key (normal level:
    /// app switching and Mission Control bring them back — chrome.md §4).
    private func applyPresentationOptions() {
        guard let window, window.isKeyWindow || NSApp.keyWindow == nil else { return }
        let want: NSApplication.PresentationOptions = isFullScreen ? [.hideDock, .hideMenuBar] : []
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
        if profile.display.startFullScreen { setBorderlessFullScreen(true) }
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

    private func connect() {
        guard !isClosing, session == nil else { return }
        window?.contentView?.layoutSubtreeIfNeeded()
        let s = RDPSession(profile: profile, renderer: renderer)
        s.delegate = self
        session = s
        state = .connecting
        lastStatus = ""
        lastRequested = nil
        resizeReadyAt = nil
        revealTimer?.invalidate()
        setPhase(.connecting)
        setOverlay(.connecting(host: profile.address))

        let display = desiredDisplay()
        requestedDisplay = display
        if let error = s.start(display: display, username: username, domain: domain, password: password,
                               gatewayPassword: gatewayPassword) {
            s.close()
            session = nil
            state = .disconnected
            setPhase(.disconnected)
            setOverlay(.disconnected(title: L10n.genericTitle, message: L10n.startFailed, detail: error))
        }
    }

    /// Drops the current engine session (if any) and starts a fresh one in this window.
    func reconnect() {
        guard !isClosing else { return }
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
        preflightTask?.cancel()
        revealTimer?.invalidate()
        if isFullScreen, NSApp.keyWindow === window || NSApp.keyWindow == nil { NSApp.presentationOptions = [] }
        chrome.detachAll()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        if let mouseDownMonitor { NSEvent.removeMonitor(mouseDownMonitor) }
        mouseDownMonitor = nil
        gradeTimer?.invalidate()
        desktopView.focusLost()
        dismissSheet()
        session?.close()
        session = nil
        desktopView.teardown()
        [resizeTimer, canResizeTimer, adaptiveTimer, clipboardTimer, hudTimer].forEach { $0?.invalidate() }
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
        if phase == .hidden {
            guard !overlayHost.isHidden else { overlayModel.phase = .hidden; return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                overlayHost.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.overlayTarget == .hidden else { return }
                    self.overlayHost.isHidden = true
                    self.overlayModel.phase = .hidden
                }
            }
            return
        }
        if overlayModel.phase != phase { overlayModel.phase = phase }
        if overlayHost.isHidden || overlayHost.alphaValue < 1 {
            if overlayHost.isHidden { overlayHost.alphaValue = 0; overlayHost.isHidden = false }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                overlayHost.animator().alphaValue = 1
            }
        }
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
        switch newState {
        case .idle, .connecting:
            setPhase(.connecting)
        case .connected:
            didConnect()
        case .reconnecting:
            desktopView.focusLost()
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
        // The overlay (and the phase shown in the title, tab and bar) changes only once the new
        // connection's first frame is on screen — and, while the link keeps dropping right after
        // reconnecting, only once it has lasted `stableAfter` s. So a flapping link shows one
        // steady "reconnecting" card instead of the dim switching on and off.
        // After an automatic reconnect the card also stays `reconnectHold` s, so a link that
        // drops again right away (the engine backs off 2/4/8 s) never toggles the dim at all.
        let unstable = isUnstable
        let afterReconnect = phase == .reconnecting
        if unstable { setOverlay(.reconnecting(status: L10n.unstableReconnecting)) }
        waitThenPresentConnected(holdFor: unstable ? Self.stableAfter : (afterReconnect ? Self.reconnectHold : 0))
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

        if let window, window.isKeyWindow {
            if window.firstResponder !== desktopView { window.makeFirstResponder(desktopView) }
            desktopView.focusGained()
            notifyClipboard()
        }
        if occluded { session?.setOutputSuppressed(true) }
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
        return lastStatus
    }

    /// "… retrying in N s" from the engine's reconnect-storm guard.
    static func stormRetrySeconds(_ status: String) -> Int? {
        guard status.hasPrefix("The connection was closed again right after reconnecting"),
              let r = status.range(of: "retrying in ") else { return nil }
        return Int(status[r.upperBound...].prefix { $0.isNumber })
    }

    private func didDisconnect(_ reason: DisconnectReason?) {
        revealTimer?.invalidate()
        desktopView.focusLost()
        desktopView.resetInputState()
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
    }

    func rdpSession(_ s: RDPSession, desktopResizedTo width: Int, _ height: Int) {
        guard s === session else { return }
        remoteSize = (width, height)
        desktopView.remoteDesktopResized(width: width, height: height)
        if profile.display.sizing == .followWindow { scheduleResize(after: Self.resizeDebounce) }
    }

    func rdpSession(_ s: RDPSession, cursorChanged cursor: RemoteCursorState) {
        guard s === session else { return }
        desktopView.setRemoteCursor(cursor)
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

    // MARK: - DesktopViewHost

    var inputSession: RDPSession? {
        state == .connected ? session : nil
    }

    func desktopViewSizeChanged() {
        guard profile.display.sizing == .followWindow else { return }
        scheduleResize(after: Self.resizeDebounce)
    }

    func isPointerOverChrome(_ event: NSEvent) -> Bool {
        guard let window, event.window === window else { return false }
        return chrome.isPointerOverChrome(window: window, pointInWindow: event.locationInWindow)
    }

    func desktopViewFocusChanged(_ focused: Bool) {
        if focused, captureShortcuts, !captureSuspended, window?.isKeyWindow == true {
            startShortcutCapture()
        } else if !focused {
            stopShortcutCapture()
        }
    }

    private func startShortcutCapture() {
        let ok = SystemShortcutCapture.shared.start { [weak self] keyCode, flags, kind in
            self?.desktopView.handleCaptured(keyCode: keyCode, modifierFlags: flags, kind: kind)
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
        if d.sizing == .followWindow { (w, h) = Self.fitCodecLimits(width: w, height: h) }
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
        adaptiveTimer = Timer.scheduledTimer(withTimeInterval: Self.adaptiveInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.adaptiveRetinaTick() }
        }
        adaptiveTimer?.tolerance = 0.5
    }

    private func adaptiveRetinaTick() {
        guard state == .connected, let s = session, s.canResize, let q = s.linkQuality() else { return }
        // Nothing to decide on a 1x display; keep the current decision for when it returns.
        guard desktopView.backingScale >= 2, !occluded, window?.isMiniaturized == false else { return }

        let slowLink = (q.bandwidthKbps > 0 && q.bandwidthKbps < 10_000) || q.rttMs > 150
        let slowDecode = q.fps > 20 && q.decodeMs > 12
        let fastLink = (q.bandwidthKbps == 0 || q.bandwidthKbps > 25_000) && q.rttMs < 80
        let now = CACurrentMediaTime()

        if !retinaDemoted {
            adaptiveBadTicks = (slowLink || slowDecode) ? adaptiveBadTicks + 1 : 0
            if adaptiveBadTicks >= Self.adaptiveDemoteTicks {
                setRetinaDemoted(true, at: now)
            }
        } else {
            adaptiveGoodTicks = (fastLink && q.decodeMs < 8) ? adaptiveGoodTicks + 1 : 0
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
        scheduleResize(after: 0.1)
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
        guard profile.display.sizing == .followWindow, state == .connected, let s = session,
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
        updateGrade()
        gradeTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateGrade() }
        }
        gradeTimer?.tolerance = 0.5
    }

    private func updateGrade() {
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
        // Renderer track: frame interpolation rows (source / output fps, generated / dropped …).
        hudModel.rows += renderer.interpolationHUDRows(now: now).map { .init(key: $0.0, value: $0.1) }
        if let s = session { setEngineStats(s.engineStats()) }
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        guard let window else { return }
        if activeSheet == nil, window.firstResponder !== desktopView { window.makeFirstResponder(desktopView) }
        captureSuspended = false
        desktopView.focusGained()
        notifyClipboard()
        startClipboardPoll()
        applyPresentationOptions()
    }

    func windowDidResignKey(_ notification: Notification) {
        desktopView.focusLost()
        stopShortcutCapture()
        clipboardTimer?.invalidate()
        clipboardTimer = nil
        guard isFullScreen else { return }
        // Give the Dock and menu bar back unless the new key window is our sheet or another
        // full-screen session (it sets them itself). App deactivation restores them anyway.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            let key = NSApp.keyWindow
            if key === window || key?.sheetParent === window { return }
            if let other = key?.windowController as? SessionWindowController, other.isFullScreen { return }
            if key == nil, !NSApp.isActive { return }
            NSApp.presentationOptions = []
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window else { return }
        let visible = window.occlusionState.contains(.visible) && !window.isMiniaturized
        occluded = !visible
        session?.setOutputSuppressed(!visible)
        if visible { desktopView.windowVisibilityChanged() }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        if isFullScreen { NSApp.presentationOptions = [] }
        occluded = true
        session?.setOutputSuppressed(true)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        if reenterFullScreenOnDeminiaturize {
            reenterFullScreenOnDeminiaturize = false
            setBorderlessFullScreen(true)
        }
        occluded = false
        session?.setOutputSuppressed(false)
        desktopView.windowVisibilityChanged()
    }

    func windowDidChangeScreen(_ notification: Notification) {
        desktopView.updateFrameRateRange()
        desktopViewSizeChanged()
        updateChromeModel()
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
