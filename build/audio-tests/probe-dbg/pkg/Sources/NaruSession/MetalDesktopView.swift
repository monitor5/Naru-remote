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

/// Shows the remote desktop (Metal) and turns mouse / keyboard events into RDP input.
@MainActor
final class MetalDesktopView: NSView {
    let renderer: MetalRenderer
    weak var host: DesktopViewHost?
    let translator: KeyboardTranslator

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
    private var pendingMove: (x: Int32, y: Int32)?
    private var lastRemotePoint: (x: Int32, y: Int32) = (0, 0)
    private var scrollAccumY: CGFloat = 0
    private var scrollAccumX: CGFloat = 0
    /// Wheel units (120 = one notch) per point of trackpad travel.
    private static let trackpadGain: CGFloat = 2.0

    // Cursor
    private var cursorState: RemoteCursorState = .systemDefault
    private var currentCursor: NSCursor = .arrow
    private let cursorFactory = CursorFactory()

    private var hasKeyFocus = false

    init(renderer: MetalRenderer, keyboard: KeyboardSettings) {
        self.renderer = renderer
        self.translator = KeyboardTranslator(settings: keyboard)
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        metalLayer.device = renderer.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.allowsNextDrawableTimeout = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.backgroundColor = NSColor.black.cgColor
        // While the window is being resized the last frame is stretched, never blanked.
        metalLayer.contentsGravity = .resize
        metalLayer.needsDisplayOnBoundsChange = false
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        renderer.signal.setWake { [weak self] in self?.resumeDisplayLink() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer { metalLayer }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }
    override var wantsUpdateLayer: Bool { true }

    /// Stops the display link; call when the window closes.
    func teardown() {
        displayLink?.invalidate()
        displayLink = nil
        renderer.removeInterpolationView(interpolationViewID)
        renderer.signal.setWake(nil)
        renderer.signal.paused.value = true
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
            renderer.draw(in: metalLayer, synchronous: true)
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
        renderer.signal.contentChanged()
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
            renderer.forceRedraw.value = true
            renderer.signal.contentChanged()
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

    /// Aspect-fit rectangle of the remote desktop in drawable pixels.
    private func fitRect() -> FitGeometry {
        let size = metalLayer.drawableSize
        return FitGeometry.fit(remoteWidth: remoteWidth, remoteHeight: remoteHeight,
                               drawableWidth: Int(size.width), drawableHeight: Int(size.height))
    }

    /// View points covered by one remote pixel as currently shown.
    var pointsPerRemotePixel: CGFloat {
        let fit = fitRect()
        guard !fit.isEmpty, remoteWidth > 0 else { return 1 / backingScale }
        return CGFloat(fit.width) / CGFloat(remoteWidth) / backingScale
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
        let visible = window?.occlusionState.contains(.visible) ?? false
        if visible, renderer.signal.dirty.exchange(false) || renderer.hasPendingDesktop() || interpolationPending {
            let r = renderer.draw(in: metalLayer, synchronous: inLiveResize, target: link.targetTimestamp,
                                  refresh: link.targetTimestamp - link.timestamp, viewID: interpolationViewID)
            drew = r.drew
            interpolationPending = r.keepTicking
            if !drew, renderer.forceRedraw.value { renderer.signal.dirty.value = true }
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
        renderer.signal.paused.value = true
        link.isPaused = true
        // Ordering contract with FrameSignal: re-check after publishing `paused`.
        if renderer.signal.dirty.value, window?.occlusionState.contains(.visible) ?? false {
            resumeDisplayLink()
        }
    }

    func resumeDisplayLink() {
        idleTicks = 0
        guard let link = displayLink else { return }
        renderer.signal.paused.value = false
        if link.isPaused { link.isPaused = false }
    }

    /// Diagnostics: true while the display link is stopped (idle session).
    var isDisplayLinkPaused: Bool { displayLink?.isPaused ?? true }

    /// The window became visible again: draw whatever is current.
    func windowVisibilityChanged() {
        renderer.signal.contentChanged()
        resumeDisplayLink()
    }

    // MARK: - mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate,
                                            .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    private func remotePoint(_ event: NSEvent) -> (x: Int32, y: Int32) {
        let p = convert(event.locationInWindow, from: nil)
        let fit = fitRect()
        guard !fit.isEmpty else { return lastRemotePoint }
        let scale = backingScale
        let fx = (p.x * scale - CGFloat(fit.x)) * CGFloat(remoteWidth) / CGFloat(fit.width)
        let fy = (p.y * scale - CGFloat(fit.y)) * CGFloat(remoteHeight) / CGFloat(fit.height)
        let x = Int32(min(max(0, fx.rounded(.down)), CGFloat(remoteWidth - 1)))
        let y = Int32(min(max(0, fy.rounded(.down)), CGFloat(remoteHeight - 1)))
        return (x, y)
    }

    private func queueMove(_ event: NSEvent) {
        guard host?.inputSession != nil else { return }
        let p = remotePoint(event)
        guard p != lastRemotePoint || pendingMove != nil else { return }
        pendingMove = p
        lastRemotePoint = p
        resumeDisplayLink() // flushed on the next display frame (one move per frame)
    }

    private func flushMouseMove() {
        guard let move = pendingMove else { return }
        pendingMove = nil
        host?.inputSession?.mouseMove(move.x, move.y)
    }

    private func button(_ b: naru_button, down: Bool, _ event: NSEvent) {
        guard let session = host?.inputSession else { return }
        if down, host?.isPointerOverChrome(event) == true { return } // [chrome C3] (ups always go)
        // Smart ⌘: ⌘-click becomes Ctrl-click and cancels the bare-⌘ Win tap.
        if down { session.send(translator.noteNonKeyActivity()) }
        flushMouseMove()
        let p = remotePoint(event)
        lastRemotePoint = p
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
        if p != lastRemotePoint {
            pendingMove = p
            lastRemotePoint = p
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
        let p = lastRemotePoint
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
        guard let window, window.isKeyWindow else { return false }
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
    /// session just connected while focused.
    func focusGained() {
        guard window?.firstResponder === self else { return }
        hasKeyFocus = true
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
        pendingMove = nil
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
