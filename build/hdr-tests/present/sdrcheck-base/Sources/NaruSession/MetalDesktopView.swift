import AppKit
import Metal
import NaruModel
import NaruRDP
import QuartzCore

/// What the desktop view needs from its window controller.
@MainActor
protocol DesktopViewHost: AnyObject {
    /// The session input goes to, or nil when input must be dropped (not connected).
    var inputSession: RDPSession? { get }
    /// Runs one of the ⌃⌥⌘ escape-hatch actions. Returns true if `keyCode` is one.
    func performLocalShortcut(keyCode: UInt16) -> Bool
    func desktopViewSizeChanged()
    func desktopViewFocusChanged(_ focused: Bool)
    /// [chrome C3] True when the event is over the connection bar / hint: not for the remote.
    func isPointerOverChrome(_ event: NSEvent) -> Bool
}

/// Pointer state shared by every view of one session (multi-monitor: one view per remote
/// monitor): moves are coalesced per session, so a pointer crossing from one window to another
/// never sends a stale move from the old window after the new one's.
@MainActor
final class PointerCoalescer {
    var pendingMove: (x: Int32, y: Int32)?
    var lastPoint: (x: Int32, y: Int32) = (0, 0)
}

/// Shows the remote desktop (Metal) and turns mouse / keyboard events into RDP input.
/// Multi-monitor: `monitorKey` makes the view show one remote monitor of the desktop 1:1
/// (MetalRenderer resolves the key on the desktop on screen); input maps through that monitor's
/// framebuffer rectangle.
@MainActor
final class MetalDesktopView: NSView {
    let renderer: MetalRenderer
    weak var host: DesktopViewHost?
    let translator: KeyboardTranslator
    /// Wake-up / dirty / force flags of this view (FrameSignal).
    private(set) var tap: FrameSignal.Tap!
    /// Session-wide pointer coalescing (replaced by the controller's shared one).
    var pointer = PointerCoalescer()
    /// The remote monitor this view shows (nil: the whole desktop, aspect-fit — single window).
    var monitorKey: Int? {
        didSet {
            guard monitorKey != oldValue else { return }
            requestRedraw()
            refreshCursor()
        }
    }
    /// With a `monitorKey` the desktop on screen does not map (a single-monitor desktop): show
    /// the whole desktop (the session's main window) instead of black.
    var wholeIfMissing = true
    /// Frames this view presented (HUD: per-view fps).
    private(set) var presentedCount: UInt64 = 0
    /// Tests: lets the renderer's `drawableHook` read the drawable back.
    static var readbackForTests = false
    /// Tests: draw even while the window is not visible (screen locked, other Space).
    static var drawWhenHiddenForTests = false
    /// One of several windows of a session (multi-monitor): pointer moves arrive while the
    /// window is not key (the pointer crosses between monitors without a click), and the click
    /// that makes it key also goes to the remote.
    var multiMonitorInput = false {
        didSet { if multiMonitorInput != oldValue { updateTrackingAreas() } }
    }

    private let metalLayer = CAMetalLayer()
    private var displayLink: CADisplayLink?
    private var idleTicks = 0
    /// Frame interpolation: identifies this view to the renderer's interpolator, and whether its
    /// schedule has frames due later (the display link must keep running for them).
    private static var nextViewID = 1
    let interpolationViewID: Int = {
        defer { MetalDesktopView.nextViewID += 1 }
        return MetalDesktopView.nextViewID
    }()
    private var interpolationPending = false
    /// `maximumFramesPerSecond` of the screen the frame-rate range was set for (0 = none yet).
    private var appliedMaxFPS = 0
    private var trackingArea: NSTrackingArea?
    private lazy var textInput = TextInputBridge(view: self) { [weak self] text in
        guard let self else { return }
        self.host?.inputSession?.send(self.translator.text(text))
    }

    /// Latest remote desktop size (from desktop_resized), used for input mapping.
    private(set) var remoteWidth = 0
    private(set) var remoteHeight = 0

    // Mouse
    private var scrollAccumY: CGFloat = 0
    private var scrollAccumX: CGFloat = 0
    /// Wheel units (120 = one notch) per point of trackpad travel.
    private static let trackpadGain: CGFloat = 2.0

    // Cursor
    private var cursorState: RemoteCursorState = .systemDefault
    private var currentCursor: NSCursor = .arrow
    private let cursorFactory = CursorFactory()

    private var hasKeyFocus = false

    /// `translator`: share one between the views of a session, so keys held while the focus
    /// moves between its windows stay held (multi-monitor).
    init(renderer: MetalRenderer, keyboard: KeyboardSettings, translator: KeyboardTranslator? = nil) {
        self.renderer = renderer
        self.translator = translator ?? KeyboardTranslator(settings: keyboard)
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        metalLayer.device = renderer.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.framebufferOnly = !Self.readbackForTests
        metalLayer.isOpaque = true
        metalLayer.allowsNextDrawableTimeout = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.backgroundColor = NSColor.black.cgColor
        // While the window is being resized the last frame is stretched, never blanked.
        metalLayer.contentsGravity = .resize
        metalLayer.needsDisplayOnBoundsChange = false
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        tap = renderer.signal.addTap { [weak self] in self?.resumeDisplayLink() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer { metalLayer }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { multiMonitorInput && NSApp.isActive }
    override var wantsUpdateLayer: Bool { true }

    /// Stops the display link; call when the window closes.
    func teardown() {
        displayLink?.invalidate()
        displayLink = nil
        renderer.removeInterpolationView(interpolationViewID)
        renderer.signal.removeTap(tap)
    }

    /// Draw again on the next tick even if nothing changed (source or size changed).
    func requestRedraw() {
        tap.force.value = true
        tap.dirty.value = true
        resumeDisplayLink()
    }

    // MARK: - geometry

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        updateDrawableSize()
        if displayLink == nil {
            let link = displayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
            updateFrameRateRange()
        }
        resumeDisplayLink()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
        updateFrameRateRange()
        refreshCursor()
        host?.desktopViewSizeChanged()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
        if inLiveResize {
            // Track the window edge: draw inside the resize transaction.
            renderer.draw(in: metalLayer, synchronous: true, viewID: interpolationViewID,
                          monitorKey: monitorKey, wholeIfMissing: wholeIfMissing, tap: tap)
        }
        refreshCursor()
        host?.desktopViewSizeChanged()
    }

    override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        metalLayer.presentsWithTransaction = true
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        metalLayer.presentsWithTransaction = false
        tap.dirty.value = true
        resumeDisplayLink()
        host?.desktopViewSizeChanged()
    }

    var backingScale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    private func updateDrawableSize() {
        let scale = backingScale
        metalLayer.contentsScale = scale
        let size = CGSize(width: max(1, (bounds.width * scale).rounded()),
                          height: max(1, (bounds.height * scale).rounded()))
        if metalLayer.drawableSize != size {
            metalLayer.drawableSize = size
            requestRedraw()
        }
    }

    func updateFrameRateRange() {
        guard let link = displayLink else { return }
        let screenFPS = window?.screen?.maximumFramesPerSecond ?? 0
        appliedMaxFPS = screenFPS
        let maxFPS = Float(max(60, screenFPS > 0 ? screenFPS : 120))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, maxFPS), maximum: maxFPS, preferred: maxFPS)
        // The interpolator plans generated frames for the fastest display showing the session.
        renderer.setInterpolationView(interpolationViewID, refreshRate: Double(screenFPS > 0 ? screenFPS : 60))
    }

    /// The framebuffer rectangle this view shows: the whole remote desktop, or its monitor.
    func sourceRect() -> PixelRect {
        if monitorKey != nil, let r = renderer.sourceRect(monitorKey: monitorKey, wholeIfMissing: wholeIfMissing) {
            return r
        }
        return PixelRect(x: 0, y: 0, width: remoteWidth, height: remoteHeight)
    }

    /// Aspect-fit rectangle of the shown source in drawable pixels.
    private func fitRect(_ src: PixelRect) -> FitGeometry {
        let size = metalLayer.drawableSize
        return FitGeometry.fit(remoteWidth: src.width, remoteHeight: src.height,
                               drawableWidth: Int(size.width), drawableHeight: Int(size.height))
    }

    /// View points covered by one remote pixel as currently shown.
    var pointsPerRemotePixel: CGFloat {
        let src = sourceRect()
        let fit = fitRect(src)
        guard !fit.isEmpty, src.width > 0 else { return 1 / backingScale }
        return CGFloat(fit.width) / CGFloat(src.width) / backingScale
    }

    func remoteDesktopResized(width: Int, height: Int) {
        remoteWidth = width
        remoteHeight = height
        refreshCursor()
    }

    // MARK: - display link

    fileprivate func tick(_ link: CADisplayLink) {
        // The window moved to a screen with another refresh rate (120 Hz built-in panel <->
        // 60 Hz external): a moved window keeps its backing properties, so this is not caught
        // by viewDidChangeBackingProperties, and a range capped at 60 would stay at 60.
        if let fps = window?.screen?.maximumFramesPerSecond, fps != appliedMaxFPS {
            updateFrameRateRange()
        }
        flushMouseMove()
        flushScroll()

        var drew = false
        let visible = (window?.occlusionState.contains(.visible) ?? false) || (Self.drawWhenHiddenForTests && window != nil)
        if visible, tap.dirty.exchange(false) || renderer.hasPendingDesktop() || interpolationPending {
            let r = renderer.draw(in: metalLayer, synchronous: inLiveResize, target: link.targetTimestamp,
                                  refresh: link.targetTimestamp - link.timestamp, viewID: interpolationViewID,
                                  monitorKey: monitorKey, wholeIfMissing: wholeIfMissing, tap: tap)
            drew = r.drew
            if drew { presentedCount &+= 1 }
            interpolationPending = r.keepTicking
            if !drew, tap.force.value { tap.dirty.value = true }
        } else if !visible {
            interpolationPending = false
        }
        if drew {
            idleTicks = 0
        } else {
            idleTicks += 1
            // Idle (or hidden): stop ticking. FrameSignal / input wakes us again. Frames the
            // interpolator still has due keep the link alive.
            if (idleTicks > 30 && !interpolationPending) || !visible { pauseDisplayLink() }
        }
    }

    private func pauseDisplayLink() {
        guard let link = displayLink, !link.isPaused else { return }
        tap.paused.value = true
        link.isPaused = true
        // Ordering contract with FrameSignal: re-check after publishing `paused`.
        if tap.dirty.value, window?.occlusionState.contains(.visible) ?? false {
            resumeDisplayLink()
        }
    }

    func resumeDisplayLink() {
        idleTicks = 0
        guard let link = displayLink else { return }
        tap.paused.value = false
        if link.isPaused { link.isPaused = false }
    }

    /// Diagnostics: true while the display link is stopped (idle session).
    var isDisplayLinkPaused: Bool { displayLink?.isPaused ?? true }

    /// The window became visible again: draw whatever is current.
    func windowVisibilityChanged() {
        tap.dirty.value = true
        resumeDisplayLink()
    }

    // MARK: - mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate,
                                            multiMonitorInput ? .activeInActiveApp : .activeInKeyWindow,
                                            .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    /// View point (points, flipped) -> framebuffer pixel: through the aspect-fit transform of
    /// the shown source (the whole desktop, or this view's monitor — then 1:1 and offset by the
    /// monitor's framebuffer origin, which handles monitors left of / above the primary),
    /// clamped inside the source.
    func remotePoint(viewPoint p: NSPoint) -> (x: Int32, y: Int32)? {
        let src = sourceRect()
        let fit = fitRect(src)
        guard !fit.isEmpty, src.width > 0, src.height > 0 else { return nil }
        let scale = backingScale
        let fx = (p.x * scale - CGFloat(fit.x)) * CGFloat(src.width) / CGFloat(fit.width)
        let fy = (p.y * scale - CGFloat(fit.y)) * CGFloat(src.height) / CGFloat(fit.height)
        let x = Int32(src.x + Int(min(max(0, fx.rounded(.down)), CGFloat(src.width - 1))))
        let y = Int32(src.y + Int(min(max(0, fy.rounded(.down)), CGFloat(src.height - 1))))
        return (x, y)
    }

    private func remotePoint(_ event: NSEvent) -> (x: Int32, y: Int32) {
        remotePoint(viewPoint: convert(event.locationInWindow, from: nil)) ?? pointer.lastPoint
    }

    private func queueMove(_ event: NSEvent) {
        guard host?.inputSession != nil else { return }
        let p = remotePoint(event)
        guard p != pointer.lastPoint || pointer.pendingMove != nil else { return }
        pointer.pendingMove = p
        pointer.lastPoint = p
        resumeDisplayLink() // flushed on the next display frame (one move per frame)
    }

    /// Sends the session's pending pointer move (whichever of its views ticks first).
    func flushMouseMove() {
        guard let move = pointer.pendingMove else { return }
        pointer.pendingMove = nil
        host?.inputSession?.mouseMove(move.x, move.y)
    }

    private func button(_ b: naru_button, down: Bool, _ event: NSEvent) {
        guard let session = host?.inputSession else { return }
        if down, host?.isPointerOverChrome(event) == true { return } // [chrome C3] (ups always go)
        // Smart ⌘: ⌘-click becomes Ctrl-click and cancels the bare-⌘ Win tap.
        if down { session.send(translator.noteNonKeyActivity()) }
        flushMouseMove()
        let p = remotePoint(event)
        pointer.lastPoint = p
        session.mouseButton(b, down: down, p.x, p.y)
    }

    override func mouseMoved(with event: NSEvent) {
        // [chrome C3] moves over the connection bar stay local (arrow cursor); drags still go
        // to the remote so a drag that crosses the bar keeps its button state.
        if host?.isPointerOverChrome(event) == true { overChrome = true; NSCursor.arrow.set(); return }
        if overChrome { overChrome = false; currentCursor.set() }
        queueMove(event)
    }
    /// [chrome C3] the pointer was last seen over the connection bar.
    private var overChrome = false
    override func mouseDragged(with event: NSEvent) { queueMove(event) }
    override func rightMouseDragged(with event: NSEvent) { queueMove(event) }
    override func otherMouseDragged(with event: NSEvent) { queueMove(event) }

    override func mouseDown(with event: NSEvent) {
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        button(NARU_BUTTON_LEFT, down: true, event)
    }
    override func mouseUp(with event: NSEvent) { button(NARU_BUTTON_LEFT, down: false, event) }
    override func rightMouseDown(with event: NSEvent) { button(NARU_BUTTON_RIGHT, down: true, event) }
    override func rightMouseUp(with event: NSEvent) { button(NARU_BUTTON_RIGHT, down: false, event) }

    private func otherButton(_ event: NSEvent) -> naru_button? {
        switch event.buttonNumber {
        case 2: return NARU_BUTTON_MIDDLE
        case 3: return NARU_BUTTON_BACK
        case 4: return NARU_BUTTON_FORWARD
        default: return nil
        }
    }
    override func otherMouseDown(with event: NSEvent) {
        if let b = otherButton(event) { button(b, down: true, event) }
    }
    override func otherMouseUp(with event: NSEvent) {
        if let b = otherButton(event) { button(b, down: false, event) }
    }

    override func scrollWheel(with event: NSEvent) {
        guard host?.inputSession != nil else { return }
        if host?.isPointerOverChrome(event) == true { return } // [chrome C3]
        let p = remotePoint(event)
        if p != pointer.lastPoint {
            pointer.pendingMove = p
            pointer.lastPoint = p
        }
        if event.phase == .began || event.phase == .mayBegin {
            scrollAccumX = 0
            scrollAccumY = 0
        }
        // scrollingDelta already honours "natural scrolling"; Windows: +wheel = up,
        // +hwheel = right, so the horizontal sign flips (as in FreeRDP's mac client).
        let dy = event.scrollingDeltaY
        let dx = -event.scrollingDeltaX
        if event.hasPreciseScrollingDeltas {
            // Trackpad / Magic Mouse: accumulate, emitted once per display frame.
            if dy != 0, (dy > 0) != (scrollAccumY > 0) { scrollAccumY = 0 }
            if dx != 0, (dx > 0) != (scrollAccumX > 0) { scrollAccumX = 0 }
            scrollAccumY += dy * Self.trackpadGain
            scrollAccumX += dx * Self.trackpadGain
            resumeDisplayLink()
        } else {
            // Line-based wheel: 120 per line, sent right away.
            scrollAccumY += dy * 120
            scrollAccumX += dx * 120
            flushScroll()
        }
    }

    private func flushScroll() {
        guard scrollAccumX != 0 || scrollAccumY != 0 else { return }
        guard let session = host?.inputSession else {
            scrollAccumX = 0; scrollAccumY = 0
            return
        }
        flushMouseMove()
        let p = pointer.lastPoint
        let vy = Int32(scrollAccumY.rounded(.towardZero))
        if vy != 0 {
            session.mouseWheel(vy, horizontal: false, p.x, p.y)
            scrollAccumY -= CGFloat(vy)
        }
        let vx = Int32(scrollAccumX.rounded(.towardZero))
        if vx != 0 {
            session.mouseWheel(vx, horizontal: true, p.x, p.y)
            scrollAccumX -= CGFloat(vx)
        }
    }

    // MARK: - cursor

    func setRemoteCursor(_ state: RemoteCursorState) {
        cursorState = state
        refreshCursor()
    }

    private func refreshCursor() {
        let cursor: NSCursor
        switch cursorState {
        case .systemDefault: cursor = .arrow
        case .hidden: cursor = CursorFactory.hidden
        case .shape(let pointer):
            cursor = cursorFactory.cursor(for: pointer, pointsPerRemotePixel: pointsPerRemotePixel)
        }
        guard cursor !== currentCursor else { return }
        currentCursor = cursor
        if mouseIsInside { cursor.set() }
    }

    private var mouseIsInside: Bool {
        guard let window, window.isKeyWindow || (multiMonitorInput && NSApp.isActive) else { return false }
        let p = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return bounds.contains(p) && !isHiddenOrHasHiddenAncestor
    }

    override func cursorUpdate(with event: NSEvent) { overChrome ? NSCursor.arrow.set() : currentCursor.set() } // [chrome C3]
    override func mouseEntered(with event: NSEvent) { currentCursor.set() }

    // MARK: - keyboard

    private var flags: UInt { NSEvent.modifierFlags.rawValue }

    override var inputContext: NSTextInputContext? {
        translator.settings.useMacInputMethod ? textInput.inputContext : nil
    }

    override func keyDown(with event: NSEvent) {
        guard let session = host?.inputSession else { return }
        let mods = event.modifierFlags.rawValue
        if translator.isLocalShortcut(keyCode: event.keyCode, modifierFlags: mods) {
            _ = host?.performLocalShortcut(keyCode: event.keyCode)
            return
        }
        if translator.shouldUseInputMethod(keyCode: event.keyCode, modifierFlags: mods,
                                           hasMarkedText: textInput.hasMarkedText),
           textInput.handle(event) { return }
        session.send(translator.keyDown(keyCode: event.keyCode, modifierFlags: mods, isRepeat: event.isARepeat))
    }

    override func keyUp(with event: NSEvent) {
        guard let session = host?.inputSession else { return }
        session.send(translator.keyUp(keyCode: event.keyCode, modifierFlags: event.modifierFlags.rawValue))
    }

    override func flagsChanged(with event: NSEvent) {
        guard let session = host?.inputSession else { return }
        session.send(translator.flagsChanged(keyCode: event.keyCode, modifierFlags: event.modifierFlags.rawValue))
    }

    /// ⌘-shortcuts go to the remote instead of the menu while this view has focus.
    /// Local shortcuts the session does not handle itself (⌘Q / ⌘M in smart mode) fall
    /// through to the menu.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self, host?.inputSession != nil else {
            return super.performKeyEquivalent(with: event)
        }
        if translator.isLocalShortcut(keyCode: event.keyCode, modifierFlags: event.modifierFlags.rawValue) {
            if host?.performLocalShortcut(keyCode: event.keyCode) == true { return true }
            return super.performKeyEquivalent(with: event)
        }
        keyDown(with: event)
        return true
    }

    /// Keys from the system shortcut event tap (⌘Tab, ⌘Space …).
    func handleCaptured(keyCode: UInt16, modifierFlags: UInt, kind: CapturedKeyKind) {
        guard let session = host?.inputSession else { return }
        switch kind {
        case .down(let isRepeat):
            if translator.isLocalShortcut(keyCode: keyCode, modifierFlags: modifierFlags) {
                // Captured keys never reach the menu, so only the escape hatches apply here.
                _ = host?.performLocalShortcut(keyCode: keyCode)
                return
            }
            session.send(translator.keyDown(keyCode: keyCode, modifierFlags: modifierFlags, isRepeat: isRepeat))
        case .up:
            session.send(translator.keyUp(keyCode: keyCode, modifierFlags: modifierFlags))
        case .flagsChanged:
            session.send(translator.flagsChanged(keyCode: keyCode, modifierFlags: modifierFlags))
        }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, window?.isKeyWindow == true { focusGained() }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { focusLost() }
        return ok
    }

    /// Window became key (or the view became first responder in a key window), or the
    /// session just connected while focused. `sync`: false when the focus only moved from
    /// another window of the same session (multi-monitor) — keys held across that move stay
    /// held, and the remote must not see a focus-in (it resets the keyboard state).
    func focusGained(sync: Bool = true) {
        guard window?.firstResponder === self else { return }
        hasKeyFocus = true
        guard sync else { host?.desktopViewFocusChanged(true); return }
        translator.syncModifiers(modifierFlags: flags)
        if let session = host?.inputSession {
            let leds: UInt32 = translator.remoteCapsLockOn(modifierFlags: flags) ? UInt32(NARU_LED_CAPS_LOCK) : 0
            session.focusIn(leds: leds)
        }
        host?.desktopViewFocusChanged(true)
    }

    /// Focus lost / window resigned key / disconnect: release every held key.
    func focusLost() {
        let releases = translator.releaseAll()
        if !releases.isEmpty { host?.inputSession?.send(releases) }
        if textInput.hasMarkedText { textInput.discardMarkedText() }
        guard hasKeyFocus else { return }
        hasKeyFocus = false
        host?.desktopViewFocusChanged(false)
    }

    /// Session ended: forget pressed keys without sending anything.
    func resetInputState() {
        _ = translator.releaseAll()
        if textInput.hasMarkedText { textInput.discardMarkedText() }
        pointer.pendingMove = nil
        scrollAccumX = 0
        scrollAccumY = 0
        setRemoteCursor(.systemDefault)
    }
}

/// CADisplayLink retains its target; this keeps the view out of that cycle.
private final class DisplayLinkProxy: NSObject {
    weak var view: MetalDesktopView?
    init(_ view: MetalDesktopView) { self.view = view }
    @MainActor @objc func tick(_ link: CADisplayLink) {
        guard let view else { link.invalidate(); return }
        view.tick(link)
    }
}
