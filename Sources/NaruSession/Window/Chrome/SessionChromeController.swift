import AppKit
import SwiftUI

/// The escape UI of one session: a connection bar on every full-screen window of the session,
/// revealed by pushing the pointer against the top edge (EdgeRevealDetector), and the
/// first-full-screen hint. Main thread only; never calls the engine — actions go to `onAction`
/// (the session controller), so a hung protocol thread cannot block the way out.
///
/// Hook-up (phase 2, SessionWindowController): create one per session, `attach` each
/// full-screen window (with its top inset: the camera-housing height when the window covers the
/// notch band, else 0), set `model` fields from session state, route `onAction`, and let
/// MetalDesktopView ask `isPointerOverChrome` before sending pointer input.
@MainActor
final class SessionChromeController {
    let model = ConnectionBarModel()
    /// Every action of the bar, its menu and the hint ends here.
    var onAction: ((ChromeAction) -> Void)?
    /// Diagnostics/tests.
    private(set) var revealCount = 0
    private(set) var lastRevealScreen: NSScreen?

    private let preferences: ChromePreferences
    private var detector = EdgeRevealDetector()
    private var overlays: [ObjectIdentifier: ChromeOverlay] = [:]
    private var pollTimer: Timer?
    private var mouseMonitor: Any?
    private var menuObservers: [NSObjectProtocol] = []
    private var pendingUpward: CGFloat = 0
    private var hintTimer: Timer?

    init(preferences: ChromePreferences? = nil, config: EdgeRevealConfig = .init()) {
        self.preferences = preferences ?? .shared
        detector = EdgeRevealDetector(config: config)
        model.pinned = self.preferences.pinned
        model.barHidden = self.preferences.barPosition == .hidden
        detector.pinned = self.preferences.pinned
        model.perform = { [weak self] action in self?.handle(action) }
        assert(ChromeAction.escapeHatchKeyCodes == KeyboardTables.escapeHatchKeys,
               "KeyboardTables.escapeHatchKeys must list every ⌃⌥⌘ chrome shortcut")
    }

    deinit {
        pollTimer?.invalidate()
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        menuObservers.forEach(NotificationCenter.default.removeObserver)
    }

    // MARK: windows

    /// Adds the bar to a session window (idempotent; call again to update). `topInset`: points
    /// from the top of the window to where the bar may start (camera-housing height when the
    /// window covers the notch band, else 0). `fullScreen`: the top-edge gesture reveals the bar
    /// only over full-screen windows; on a titled window the bar shows only while the session is
    /// not connected (or a reveal is forced) and hides again like in full screen.
    func attach(window: NSWindow, topInset: CGFloat, fullScreen: Bool = true) {
        let key = ObjectIdentifier(window)
        if let existing = overlays[key] {
            existing.topInset = topInset
            existing.isFullScreen = fullScreen
            existing.needsLayout = true
            existing.layoutSubtreeIfNeeded()
            return
        }
        guard let content = window.contentView else { return }
        let overlay = ChromeOverlay(model: model, window: window, topInset: topInset) { [weak self] in
            self?.preferences.suppressHint()
            self?.hideHint()
        }
        overlay.isFullScreen = fullScreen
        overlay.frame = content.bounds
        overlay.autoresizingMask = [.width, .height]
        content.addSubview(overlay, positioned: .above, relativeTo: nil)
        overlays[key] = overlay
        overlay.setBarVisible(detector.revealed && preferences.barPosition == .top, animated: false)
        startTracking()
    }

    func detach(window: NSWindow) {
        overlays.removeValue(forKey: ObjectIdentifier(window))?.removeFromSuperview()
        if overlays.isEmpty { stopTracking() }
    }

    func detachAll() {
        overlays.values.forEach { $0.removeFromSuperview() }
        overlays.removeAll()
        stopTracking()
    }

    /// True if a point (window coordinates) is over the bar or the hint of that window: the
    /// session view must not send it to the remote.
    func isPointerOverChrome(window: NSWindow, pointInWindow p: NSPoint) -> Bool {
        overlays[ObjectIdentifier(window)]?.isOverChrome(pointInWindow: p) ?? false
    }

    // MARK: reveal

    /// Show the bar now (e.g. connection trouble, a shortcut). The bar stays while the session
    /// is not connected (holdOpen), so Cancel/Disconnect are reachable with the mouse.
    func reveal() {
        // no screen: on every window of the session (a forced reveal is not tied to a display)
        if detector.forceReveal() != nil { applyVisibility(on: nil) }
    }

    func hide() {
        if detector.forceHide() != nil { applyVisibility(on: nil) }
    }

    var isBarVisible: Bool { detector.revealed }

    /// Shows the hint on the window of the given screen (or the first), the first few times.
    func showHintIfNeeded(on screen: NSScreen? = nil) {
        guard preferences.takeHint() else { return }
        let target = overlays.values.first { $0.window?.screen == screen } ?? overlays.values.first
        target?.setHintVisible(true)
        hintTimer?.invalidate()
        hintTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideHint() }
        }
    }

    func hideHint() {
        hintTimer?.invalidate()
        hintTimer = nil
        overlays.values.forEach { $0.setHintVisible(false) }
    }

    private func handle(_ action: ChromeAction) {
        switch action {
        case .togglePin:
            model.pinned.toggle()
            detector.pinned = model.pinned
            preferences.pinned = model.pinned
        case .hideBar:
            // From the bar: hide it (shortcuts only). From the title-bar menu: toggles back.
            if preferences.barPosition == .hidden {
                preferences.barPosition = .top
                model.barHidden = false
                if !detector.revealed, model.phase != .connected { reveal() } else { applyVisibility(on: nil) }
            } else {
                preferences.barPosition = .hidden
                model.barHidden = true
                if detector.forceHide() != nil { applyVisibility(on: nil) }
            }
        default:
            break
        }
        onAction?(action)
    }

    private func startTracking() {
        guard pollTimer == nil else { return }
        // Polling NSEvent.mouseLocation is independent of event delivery: it also sees the
        // pointer in the menu-bar band above a window that ends below the camera housing, and
        // on displays without a session window. 30 Hz; nothing else runs per tick.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        pollTimer?.tolerance = 0.005
        // Mouse events give the upward push at the edge (deltaY < 0 is up in AppKit events);
        // the monitor only observes, it returns every event unchanged.
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            if event.deltaY < 0 { self?.pendingUpward += -event.deltaY }
            return event
        }
        let nc = NotificationCenter.default
        menuObservers = [
            nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.menuOpen = true }
            },
            nc.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.menuOpen = false }
            },
        ]
    }

    private func stopTracking() {
        pollTimer?.invalidate()
        pollTimer = nil
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        menuObservers.forEach(NotificationCenter.default.removeObserver)
        menuObservers = []
    }

    private func tick() {
        guard preferences.barPosition == .top, NSApp.isActive,
              overlays.values.contains(where: { $0.window?.isVisible == true }) else {
            pendingUpward = 0
            return
        }
        let p = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(p, $0.frame, false) || p.y == $0.frame.maxY && p.x >= $0.frame.minX && p.x < $0.frame.maxX })
        else { return }
        // The edge gesture belongs to displays that show a full-screen session window; the top
        // edge above a titled window is the menu bar.
        if !detector.revealed,
           !overlays.values.contains(where: { $0.isFullScreen && $0.window?.screen == screen }) {
            pendingUpward = 0
            return
        }
        let overBar = overlays.values.contains { $0.isOverBar(screenPoint: p, margin: detector.config.hideMargin) }
        let hold = model.menuOpen || model.phase != .connected
        let change = detector.update(time: ProcessInfo.processInfo.systemUptime, pointer: p, screenFrame: screen.frame,
                                     upwardDelta: pendingUpward, overBar: overBar, holdOpen: hold)
        pendingUpward = 0
        if change != nil { applyVisibility(on: screen) }
    }

    private func applyVisibility(on screen: NSScreen?) {
        let show = detector.revealed && preferences.barPosition == .top
        if show {
            revealCount += 1
            lastRevealScreen = screen
        }
        // Multi-monitor: the bar appears on the display whose top edge was pushed; a forced
        // reveal (no screen) shows it on every session window.
        for overlay in overlays.values {
            let here = screen == nil || overlay.window?.screen == screen
            overlay.setBarVisible(show && here, animated: true)
        }
    }
}

/// Transparent view covering a session window; hosts the bar and the hint. Hit-testing returns
/// nil everywhere except over a visible bar/hint, so clicks elsewhere go to the session view.
@MainActor
final class ChromeOverlay: NSView {
    var topInset: CGFloat
    var isFullScreen = true
    private let bar: NonFocusingHostingView<ConnectionBarView>
    private let hint: NonFocusingHostingView<FullScreenHintView>
    private var barVisible = false
    private var hintVisible = false

    init(model: ConnectionBarModel, window: NSWindow, topInset: CGFloat, onHintDismiss: @escaping () -> Void) {
        self.topInset = topInset
        bar = NonFocusingHostingView(rootView: ConnectionBarView(model: model))
        hint = NonFocusingHostingView(rootView: FullScreenHintView(onDismissForever: onHintDismiss))
        super.init(frame: .zero)
        wantsLayer = true
        bar.wantsLayer = true
        hint.wantsLayer = true
        bar.isHidden = true
        hint.isHidden = true
        addSubview(bar)
        addSubview(hint)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { false }
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // `point` is in the superview's coordinates
        let local = convert(point, from: superview)
        if barVisible, bar.frame.contains(local) { return bar.hitTest(convert(local, to: bar.superview)) ?? bar }
        if hintVisible, hint.frame.contains(local) { return hint.hitTest(convert(local, to: hint.superview)) ?? hint }
        return nil
    }

    override func layout() {
        super.layout()
        let size = bar.fittingSize
        bar.frame = NSRect(x: (bounds.width - size.width) / 2, y: topInset + 6, width: size.width, height: size.height)
        let hs = hint.fittingSize
        let hw = min(hs.width, bounds.width - 40)
        hint.frame = NSRect(x: (bounds.width - hw) / 2, y: topInset + 6 + size.height + 12, width: hw, height: hs.height)
    }

    func setBarVisible(_ visible: Bool, animated: Bool) {
        guard visible != barVisible else { return }
        barVisible = visible
        needsLayout = true
        layoutSubtreeIfNeeded()
        if visible { bar.alphaValue = animated ? 0 : 1; bar.isHidden = false }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = animated ? 0.15 : 0
            bar.animator().alphaValue = visible ? 1 : 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.barVisible else { return }
                self.bar.isHidden = true
            }
        }
    }

    func setHintVisible(_ visible: Bool) {
        hintVisible = visible
        needsLayout = true
        layoutSubtreeIfNeeded()
        hint.isHidden = !visible
    }

    func isOverChrome(pointInWindow p: NSPoint) -> Bool {
        let local = convert(p, from: nil)
        return (barVisible && bar.frame.contains(local)) || (hintVisible && hint.frame.contains(local))
    }

    func isOverBar(screenPoint p: NSPoint, margin: CGFloat) -> Bool {
        guard barVisible, let w = window else { return false }
        let inWindow = w.convertPoint(fromScreen: p)
        let local = convert(inWindow, from: nil)
        return bar.frame.insetBy(dx: -margin, dy: -margin).contains(local)
    }
}
