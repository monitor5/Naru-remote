import AppKit
import Metal
import NaruCore
import NaruEngine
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
    /// The view started or stopped presenting HDR (hdr.md §3.3).
    func desktopViewHDRChanged(_ view: MetalDesktopView)
}

extension DesktopViewHost {
    func desktopViewHDRChanged(_ view: MetalDesktopView) {}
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

    // present-latency.md — both default OFF until verified; read once from the environment.
    /// One commit per compositor latch window, and drain a drawable queue that formed (two
    /// presented frames in a row a refresh late). `NARU_PRESENT_PACED=1`.
    static var presentPaced = ProcessInfo.processInfo.environment["NARU_PRESENT_PACED"] == "1"
    /// Draw a frame when it arrives (main queue, coalesced) instead of on the next display link
    /// tick, within the paced rule; implies `presentPaced`. Off while interpolating.
    /// `NARU_PRESENT_ON_ARRIVAL=1`.
    static var presentOnArrival = ProcessInfo.processInfo.environment["NARU_PRESENT_ON_ARRIVAL"] == "1"
    /// Late latch: a frame that cannot be committed on arrival (its latch window already has a
    /// commit) is committed just before the NEXT latch deadline — newest frame at that moment —
    /// instead of right after the vsync; a continuous stream then sits ≈1 refresh + lead after
    /// arrival instead of 2. Implies `presentOnArrival`. `NARU_PRESENT_JIT=1`.
    /// Default ON since 2026-12-17 (real host, 60 Hz window: flowing frames went from
    /// tick wait + 33 ms to 28.6 ms p50 arrival→glass, interval regularity unchanged 98.8 %).
    /// Off: `NARU_PRESENT_JIT=0` or `defaults write app.naru.Naru NaruLowLatencyPresent -bool NO`.
    static var presentJIT = lowLatencySwitch(env: "NARU_PRESENT_JIT", key: "NaruLowLatencyPresent")
    /// Default-on switch with an env (`0`/`1`) and a UserDefaults override.
    static func lowLatencySwitch(env: String, key: String) -> Bool {
        if let e = ProcessInfo.processInfo.environment[env] { return e != "0" }
        if UserDefaults.standard.object(forKey: key) != nil { return UserDefaults.standard.bool(forKey: key) }
        return true
    }
    /// EXPERIMENT (tearing not verified): windowed views present without vsync
    /// (`displaySyncEnabled = false`, 2 drawables) and draw every frame on arrival; full screen
    /// keeps vsync. `NARU_PRESENT_NOVSYNC=1` or UserDefaults `NaruPresentNoVSync`.
    static var presentNoVSync = ProcessInfo.processInfo.environment["NARU_PRESENT_NOVSYNC"] == "1"
        || UserDefaults.standard.bool(forKey: "NaruPresentNoVSync")
    /// The layer currently presents without vsync (`presentNoVSync` and not full screen).
    private var noVSyncActive = false
    private let pacer = PresentPacer()
    private var jitTimer: DispatchSourceTimer?
    private var jitDue: CFTimeInterval = 0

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

    // HDR presentation (hdr.md §3.3): decided per view from its own screen.
    /// The session's stream is HDR / wide gamut (engine colour path ≥ SDR_GAMUT, hysteresis in
    /// the controller) and the profile allows HDR (`DisplaySettings.hdr == .auto`).
    var hdrAllowed = false {
        didSet { if hdrAllowed != oldValue { updateHDR() } }
    }
    /// This view presents HDR: PQ / BT.2100 layer, `.rgb10a2Unorm`, EDR metadata.
    private(set) var hdrActive = false
    /// The view's screen can show more than SDR white (EDR potential headroom > 1).
    private(set) var hdrCapable = false
    /// Tests: pretend the screen has (true) or has no (false) EDR headroom; nil = ask the screen.
    var hdrCapableOverrideForTest: Bool? {
        didSet { updateHDR() }
    }
    private var screenObserver: NSObjectProtocol?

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
        if Self.presentOnArrival || Self.presentJIT || Self.presentNoVSync {
            tap = renderer.signal.addTap(wake: { [weak self] in self?.resumeDisplayLink() },
                                         arrival: { [weak self] in self?.drawOnArrival() })
        } else {
            tap = renderer.signal.addTap(wake: { [weak self] in self?.resumeDisplayLink() })
        }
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
        if let o = screenObserver { NotificationCenter.default.removeObserver(o); screenObserver = nil }
        if hdrActive {
            hdrActive = false
            renderer.setHDRView(interpolationViewID, false)
            host?.desktopViewHDRChanged(self)
        }
    }

    // MARK: - HDR presentation (hdr.md §3.3)

    /// Re-decides HDR for this view: on its screen's EDR headroom (`viewDidMoveToWindow`, the
    /// window's didChangeScreen — never didChangeScreenParameters, which fires hundreds of times
    /// while headroom animates) and `hdrAllowed`. Switching reconfigures the layer between draws;
    /// the next drawable has the new format, and the renderer picks the matching pipeline from
    /// it. SDR stays exactly today's `bgra8Unorm` + sRGB layer.
    func updateHDR() {
        let headroom = window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1
        hdrCapable = hdrCapableOverrideForTest ?? (headroom > 1)
        let on = hdrAllowed && hdrCapable
        guard on != hdrActive else { return }
        hdrActive = on
        if on {
            metalLayer.pixelFormat = MetalRenderer.hdrDrawablePixelFormat
            metalLayer.colorspace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)
            metalLayer.wantsExtendedDynamicRangeContent = true
            // 203 nits (BT.2408 graphics white) = EDR 1.0: SDR UI drawn into the PQ layer keeps
            // the brightness of Mac UI white next to the HDR video.
            metalLayer.edrMetadata = CAEDRMetadata.hdr10(minLuminance: 0.005, maxLuminance: 1000,
                                                         opticalOutputScale: MetalRenderer.hdrReferenceWhiteNits)
        } else {
            metalLayer.edrMetadata = nil
            metalLayer.wantsExtendedDynamicRangeContent = false
            metalLayer.pixelFormat = .bgra8Unorm
            metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        }
        renderer.setHDRView(interpolationViewID, on)
        requestRedraw()
        host?.desktopViewHDRChanged(self)
    }

    /// Tests: the layer (format, colour space, EDR settings).
    var metalLayerForTest: CAMetalLayer { metalLayer }

    /// Why this view does or does not present HDR (HUD).
    var hdrStateDescription: String {
        if hdrActive { return "on" }
        if !hdrCapable { return "off (display has no EDR headroom)" }
        return "off"
    }

    private func observeScreenChanges() {
        if let o = screenObserver { NotificationCenter.default.removeObserver(o); screenObserver = nil }
        guard let window else { return }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification, object: window, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.updateHDR() } }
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
        observeScreenChanges()
        guard window != nil else { return }
        updateHDR()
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

        if Self.presentNoVSync { updateVSyncMode() }
        var drew = false
        let paced = !noVSyncActive && (Self.presentPaced || Self.presentOnArrival || Self.presentJIT)
        if paced { pacer.noteVsync(link.timestamp, refresh: link.targetTimestamp - link.timestamp) }
        let visible = (window?.occlusionState.contains(.visible) ?? false) || (Self.drawWhenHiddenForTests && window != nil)
        if paced, visible, !inLiveResize, !pacer.mayCommit(now: CACurrentMediaTime()) {
            // This latch window already has a commit (or is left empty to drain a queue):
            // whatever is new goes with the next tick. Keep the link alive meanwhile.
            idleTicks = 0
            return
        }
        if Self.presentJIT, visible, !inLiveResize, tap.dirty.value, !tap.force.value, !interpolationPending,
           !renderer.interpolationActive, !renderer.hasPendingDesktop() {
            // New content: commit it at this window's late-latch point, not right after the vsync.
            scheduleJIT()
            idleTicks = 0
            return
        }
        if visible, tap.dirty.exchange(false) || renderer.hasPendingDesktop() || interpolationPending {
            let r = renderer.draw(in: metalLayer, synchronous: inLiveResize, target: link.targetTimestamp,
                                  refresh: link.targetTimestamp - link.timestamp, viewID: interpolationViewID,
                                  monitorKey: monitorKey, wholeIfMissing: wholeIfMissing, tap: tap,
                                  linkTimestamp: link.timestamp, presented: paced ? pacer.feedback(jit: false) : nil)
            if paced, r.committed > 0 { pacer.noteCommit(r.committed) }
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

    /// `presentOnArrival`: a frame was published; draw it now if this latch window has no
    /// commit yet (else the next tick draws it — `dirty` stays set).
    private func drawOnArrival() {
        guard displayLink != nil, !inLiveResize, tap.dirty.value else { return }
        guard (window?.occlusionState.contains(.visible) ?? false) || (Self.drawWhenHiddenForTests && window != nil) else { return }
        // The interpolator plans frames per vsync: leave its schedule to the display link.
        guard !interpolationPending, !renderer.interpolationActive else { return }
        if noVSyncActive {
            // No latch windows without vsync: every frame goes out as it arrives.
            commitNow(jit: false)
            return
        }
        guard Self.presentOnArrival || Self.presentJIT else { return }
        guard pacer.mayCommit(now: CACurrentMediaTime()) else {
            if Self.presentJIT { scheduleJIT() }
            return
        }
        commitNow(jit: false)
    }

    /// Draws the newest frame now (arrival or late-latch timer) under the pacer's rule.
    private func commitNow(jit: Bool, due: CFTimeInterval = 0) {
        guard tap.dirty.exchange(false) else { return }
        let r = renderer.draw(in: metalLayer, synchronous: false, viewID: interpolationViewID,
                              monitorKey: monitorKey, wholeIfMissing: wholeIfMissing, tap: tap,
                              onArrival: true, traceJIT: jit, traceJITDue: due,
                              presented: pacer.feedback(jit: jit))
        if r.committed > 0 { pacer.noteCommit(r.committed) }
        if r.drew {
            presentedCount &+= 1
            idleTicks = 0
        } else if tap.force.value {
            tap.dirty.value = true
        }
    }

    /// `presentNoVSync`: vsync off in a window, on in full screen (direct-to-display tears).
    private func updateVSyncMode() {
        var fullScreen = false
        if let w = window, let sc = w.screen {
            fullScreen = w.styleMask.contains(.fullScreen) || w.frame == sc.frame
        }
        let want = !fullScreen
        guard want != noVSyncActive else { return }
        noVSyncActive = want
        metalLayer.displaySyncEnabled = !want
        metalLayer.maximumDrawableCount = want ? 2 : 3
    }

    /// `presentJIT`: arm the late-latch timer for the next window that may take a commit.
    private func scheduleJIT() {
        let now = CACurrentMediaTime()
        let due = pacer.lateLatchTime(now: now)
        if jitDue > 0, jitDue <= due + 0.0005 { return }      // an earlier (or the same) one is armed
        jitTimer?.cancel()
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        t.schedule(deadline: .now() + max(0, due - now), leeway: .microseconds(100))
        t.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.jitFire() }
        }
        jitTimer = t
        jitDue = due
        t.resume()
    }

    private func jitFire() {
        let due = jitDue     // (trace only)
        jitTimer?.cancel()
        jitTimer = nil
        jitDue = 0
        guard displayLink != nil, !inLiveResize, tap.dirty.value else { return }
        guard (window?.occlusionState.contains(.visible) ?? false) || (Self.drawWhenHiddenForTests && window != nil) else { return }
        guard !interpolationPending, !renderer.interpolationActive else { return }
        guard pacer.mayCommit(now: CACurrentMediaTime()) else {
            scheduleJIT()   // (a drain window, or the timer fired early)
            return
        }
        commitNow(jit: true, due: due)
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
        if Self.immediateMove {
            // present-latency.md: no wait for the next display frame; the engine's input ring
            // coalesces consecutive moves the protocol thread has not sent yet.
            flushMouseMove()
            return
        }
        resumeDisplayLink() // flushed on the next display frame (one move per frame)
    }
    /// Send pointer moves as they come instead of once per display frame (saves up to one
    /// refresh; the engine ring merges moves it has not sent yet). Default ON since 2026-12-17.
    /// Off: `NARU_INPUT_IMMEDIATE_MOVE=0` or UserDefaults `NaruImmediatePointer` NO.
    static var immediateMove = lowLatencySwitch(env: "NARU_INPUT_IMMEDIATE_MOVE", key: "NaruImmediatePointer")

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

    /// NARU_INPUT_TRACE=1: where left-button events go (debugging aid).
    private static let inputTrace = ProcessInfo.processInfo.environment["NARU_INPUT_TRACE"] != nil
    private static var traceMonitor: Any?
    override func mouseDown(with event: NSEvent) {
        if Self.inputTrace, Self.traceMonitor == nil {
            Self.traceMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { e in
                let hit = e.window?.contentView?.superview?.hitTest(e.locationInWindow)
                NSLog("naru-input ev %@ win=%@ key=%d hit=%@ fr=%@", e.type == .leftMouseUp ? "UP" : "DOWN",
                      e.window.map { "\(type(of: $0)) \($0.title)" } ?? "nil", e.window?.isKeyWindow == true ? 1 : 0,
                      hit.map { "\(type(of: $0))" } ?? "nil", e.window?.firstResponder.map { "\(type(of: $0))" } ?? "nil")
                return e
            }
        }
        if Self.inputTrace { NSLog("naru-input view mouseDown state=%d", host?.inputSession != nil ? 1 : 0) }
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        button(NARU_BUTTON_LEFT, down: true, event)
    }
    override func mouseUp(with event: NSEvent) {
        if Self.inputTrace { NSLog("naru-input view mouseUp state=%d", host?.inputSession != nil ? 1 : 0) }
        button(NARU_BUTTON_LEFT, down: false, event)
    }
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

/// present-latency.md: keeps at most one drawable commit per compositor latch window.
///
/// Measured on macOS 27 (windowed, 60 Hz): a drawable committed before ≈1 ms ahead of a vsync
/// is on glass one refresh after that vsync; one committed later waits a whole extra refresh.
/// Drawables are shown in order, each for at least one refresh, so a second commit inside one
/// latch window (or a commit that missed its latch) starts a queue that then stays — +1..+2
/// refreshes of latency for as long as frames keep coming every refresh. The pacer refuses a
/// second commit per window, and when two presented frames in a row reach the glass later than
/// their window predicts, leaves one window empty so the queue drains.
final class PresentPacer: @unchecked Sendable {
    private let lock = NSLock()
    private var lastVsync: CFTimeInterval = 0
    private var refresh: CFTimeInterval = 1.0 / 60
    private var lastCommit: CFTimeInterval = 0
    private var skipUntil: CFTimeInterval = 0
    private var lateRun = 0
    private var drainPending = false
    private(set) var drains = 0
    /// Latch deadline ahead of the vsync (measured 0.7–1.2 ms; conservative).
    static let latchMargin: CFTimeInterval = 0.0015
    static let debug = ProcessInfo.processInfo.environment["NARU_PRESENT_DEBUG"] == "1"

    func noteVsync(_ t: CFTimeInterval, refresh r: CFTimeInterval) {
        lock.lock(); defer { lock.unlock() }
        lastVsync = t
        if r > 0.002 && r < 0.05 { refresh = r }
    }

    private func windowStartLocked(_ t: CFTimeInterval) -> CFTimeInterval {
        let base = lastVsync - Self.latchMargin
        return base + ((t - base) / refresh).rounded(.down) * refresh
    }

    func mayCommit(now: CFTimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard lastVsync > 0 else { return true }
        if now < skipUntil { return false }
        let ws = windowStartLocked(now)
        guard lastCommit < ws else { return false }
        if drainPending {
            // Leave this whole latch window without a commit: the compositor takes one queued
            // drawable and the queue shrinks by one.
            drainPending = false
            skipUntil = ws + refresh
            return false
        }
        return true
    }

    func noteCommit(_ t: CFTimeInterval) {
        lock.lock(); lastCommit = max(lastCommit, t); lock.unlock()
    }

    /// Late latch: lead before the estimated latch deadline (adaptive, presented feedback).
    private(set) var lead: CFTimeInterval = 0.003
    static let minLead: CFTimeInterval = 0.002, maxLead: CFTimeInterval = 0.010
    private var onTimeJIT = 0
    private(set) var jitLate = 0, jitCommits = 0

    /// When a late-latch commit should happen: just ahead of the deadline of the current
    /// window when it has no commit yet, else of the next one.
    func lateLatchTime(now: CFTimeInterval) -> CFTimeInterval {
        lock.lock(); defer { lock.unlock() }
        guard lastVsync > 0 else { return now }
        let ws = windowStartLocked(now)
        let occupied = lastCommit >= ws || now < skipUntil || drainPending
        let target = ws + (occupied ? 2 : 1) * refresh - lead
        return target > now ? target : (occupied ? target + refresh : now)
    }

    /// Presented handler (any thread). `jit`: the commit was a late-latch one.
    func feedback(jit: Bool) -> @Sendable (CFTimeInterval, CFTimeInterval) -> Void {
        { [weak self] committed, presented in self?.presented(committed: committed, at: presented, jit: jit) }
    }

    private func presented(committed: CFTimeInterval, at t: CFTimeInterval, jit: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        guard t > 0, lastVsync > 0 else { return }
        // Best achievable: the vsync that ends the commit's latch window, plus one refresh.
        let expected = windowStartLocked(committed) + refresh + Self.latchMargin + refresh
        let late = t > expected + refresh / 2
        if jit {
            jitCommits += 1
            if late {
                // The late-latch commit missed its latch: start earlier.
                jitLate += 1
                lead = min(Self.maxLead, lead + 0.001)
                onTimeJIT = 0
            } else {
                onTimeJIT += 1
                if onTimeJIT >= 120 { onTimeJIT = 0; lead = max(Self.minLead, lead - 0.00025) }
            }
        }
        lateRun = late ? lateRun + 1 : 0
        if Self.debug { print(String(format: "pacer: commit %.4f glass %.4f expected %.4f late %d run %d vs %.4f r %.4f jit %d lead %.2f", committed, t, expected, late ? 1 : 0, lateRun, lastVsync, refresh, jit ? 1 : 0, lead * 1000)) }
        if lateRun >= 2, !drainPending, skipUntil < t {
            lateRun = 0
            drainPending = true      // the next window that would get a commit stays empty
            drains += 1
        }
    }
}
