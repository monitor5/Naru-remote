import AppKit
import NaruCore
import NaruRender
import SwiftUI

/// One extra window of a multi-monitor session (multimon.md §1, §8 B4): shows one remote
/// monitor of the session's desktop. The session (renderer, engine, overlays' model, prompts,
/// HUD) stays with the owning `SessionWindowController`, whose own window shows the remote
/// primary monitor; this window only has a view, an overlay copy and window behaviour, and
/// forwards everything else to the owner.
///
/// Forms: borderless full screen at the monitor's area of its display (the same borderless
/// window the single-window full screen uses), or a titled, resizable window whose content
/// size is the monitor size (resizing it changes the monitor, debounced by the owner; moving it
/// within a display changes nothing remotely). Closing it disconnects the session, like the
/// owner's close button: a monitor without a window would leave a part of the remote desktop
/// (and windows on it) where nobody can see it.
@MainActor
final class MonitorWindowController: NSWindowController, NSWindowDelegate {
    weak var session: SessionWindowController?
    /// The monitor this window shows (MetalRenderer key).
    let key: Int
    let view: MetalDesktopView
    let overlayHost: OverlayHostingView
    private(set) var form: MonitorEntry.Form = .fullScreen
    /// The entry of the profile it belongs to (windowed form: size is remembered per entry).
    var entryID: UUID?
    /// Ordered on screen (a window created during a live layout change waits until the desktop
    /// with its monitor is on screen, so it never shows black or the old layout).
    var isShown: Bool { window?.isVisible ?? false }
    private var resizeTimer: Timer?

    init(owner: SessionWindowController, key: Int, renderer: MetalRenderer, keyboard: KeyboardSettings,
         translator: KeyboardTranslator, pointer: PointerCoalescer, overlayModel: OverlayModel, title: String) {
        self.session = owner
        self.key = key
        view = MetalDesktopView(renderer: renderer, keyboard: keyboard, translator: translator)
        view.pointer = pointer
        view.monitorKey = key
        view.wholeIfMissing = false
        view.multiMonitorInput = true
        overlayHost = OverlayHostingView(rootView: OverlayView(model: overlayModel))
        overlayHost.isShowingCard = { [weak overlayModel] in overlayModel.map { $0.phase != .hidden } ?? false }
        let window = SessionWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                                   styleMask: [.borderless, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.backgroundColor = .black
        window.title = title
        window.contentMinSize = NSSize(width: 480, height: 320)
        super.init(window: window)
        window.delegate = self
        window.localShortcutHandler = { [weak self] event in self?.session?.handleLocalShortcutEvent(event) ?? false }
        window.fullScreenToggleHandler = { [weak self] in self?.session?.perform(.toggleFullScreen) }

        let content = NSView(frame: window.contentRect(forFrameRect: window.frame))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.cgColor
        view.frame = content.bounds
        view.autoresizingMask = [.width, .height]
        content.addSubview(view)
        overlayHost.frame = content.bounds
        overlayHost.autoresizingMask = [.width, .height]
        content.addSubview(overlayHost)
        window.contentView = content
        window.initialFirstResponder = view
        view.host = owner
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var isFullScreen: Bool { form == .fullScreen }

    /// Borderless at `frame` (the monitor's area: the display, below the camera housing unless
    /// the notch area is used, or one column of a split display).
    func placeFullScreen(frame: NSRect) {
        guard let window else { return }
        form = .fullScreen
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.styleMask = [.borderless, .miniaturizable]
        window.collectionBehavior = [.managed, .fullScreenNone, .ignoresCycle]
        window.level = .normal
        window.hasShadow = false
        window.isMovable = false
        if window.frame != frame { window.setFrame(frame, display: true) }
    }

    /// Titled window with content size `size` (points) on `screen`; keeps its position when it is
    /// already on that display.
    func placeWindow(contentSize size: NSSize, on screen: NSScreen) {
        guard let window else { return }
        let wasFull = form == .fullScreen || !window.styleMask.contains(.titled)
        form = .window
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.collectionBehavior = [.managed, .fullScreenNone]
        window.hasShadow = true
        window.isMovable = true
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        let v = screen.visibleFrame
        frame.size.width = min(frame.width, v.width)
        frame.size.height = min(frame.height, v.height)
        if !wasFull, window.screen == screen, v.intersects(window.frame) {
            frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        } else {
            frame.origin = NSPoint(x: v.midX - frame.width / 2, y: v.midY - frame.height / 2)
        }
        if window.frame != frame { window.setFrame(frame, display: true) }
    }

    /// Content size in points (windowed form).
    var contentSize: NSSize { window?.contentView?.bounds.size ?? .zero }

    func show() {
        guard let window, !window.isVisible else { return }
        // Never activates the app: the owner decides about focus.
        window.orderFront(nil)
        view.windowVisibilityChanged()
    }

    func shutdown() {
        resizeTimer?.invalidate()
        view.focusLost()
        view.teardown()
        (window as? SessionWindow)?.localShortcutHandler = nil
        (window as? SessionWindow)?.fullScreenToggleHandler = nil
        window?.delegate = nil
        window?.orderOut(nil)
        window?.close()
    }

    // MARK: - NSWindowDelegate (forwarded to the session)

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        session?.closeSession()
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        session?.sessionWindowDidBecomeKey(view)
    }

    func windowDidResignKey(_ notification: Notification) {
        session?.sessionWindowDidResignKey(view)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if window?.occlusionState.contains(.visible) == true { view.windowVisibilityChanged() }
        session?.sessionWindowOcclusionChanged()
    }

    func windowDidMiniaturize(_ notification: Notification) { session?.sessionWindowOcclusionChanged() }
    func windowDidDeminiaturize(_ notification: Notification) {
        view.windowVisibilityChanged()
        session?.sessionWindowOcclusionChanged()
    }

    func windowDidChangeScreen(_ notification: Notification) {
        view.updateFrameRateRange()
        session?.monitorWindowChangedScreen(self)
    }
}
