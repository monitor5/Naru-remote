// Host setup runtime, app side (docs/handoff/hostsetup-runtime.md): one per session window.
//  - presents the optimizer's flow view (HostTuningUI.makeView, NaruLibraryUI) in a panel attached
//    to the primary session window — a child panel, not a sheet, so the remote screen stays
//    clickable for the Windows permission prompt;
//  - runs the flow through HostTuningRuntime (Core/), with this object as the injector's target
//    (RDPSession input) and as the runtime's host (input lock, notices, reconnect, store);
//  - announces the exchange folder as a drive only while a flow is open;
//  - shows the passive diagnosis once per session, ~10 s after connecting.

import AppKit
import NaruCore
import NaruHostTuning
import NaruEngine

@MainActor
final class HostSetupController: NSObject, HostInputTarget, HostTuningRuntimeHost, NSWindowDelegate {
    private weak var owner: SessionWindowController?
    let clock = MainQueueClock.shared
    /// Per session, not per flow: a permission prompt started by a closed flow may still be up.
    let latch = InjectionLatch()

    // connection tracking
    private(set) var connectionGeneration = 0
    private(set) var firstFrameTime: TimeInterval?
    private var framesAtConnect: UInt64 = 0
    private var sampler: Timer?
    private var maxFPS: Double = 0
    private var connectedAt: TimeInterval?
    private var diagnosisDone = false

    // flow
    private var share: HostSetupShare?
    private(set) var runtime: HostTuningRuntime?
    private var panel: NSPanel?
    private var pendingEffects: [HostTuning.Flow.Effect] = []
    private var shareAnnounced = false
    private var shareWaitStarted: TimeInterval?
    private var awaitingReconnectObservation = false
    private var reconnectWaitStarted: TimeInterval?

    // input lock while typing
    private var lockMonitor: Any?
    private var shieldViews: [NSView] = []

    /// Practice mode (catalog values under HKCU\Software\NaruSetupTest, no elevation) — hidden
    /// switch for the real-host trial: `defaults write <bundle id> NaruHostTuningPractice -bool YES`.
    static var practiceMode: Bool { UserDefaults.standard.bool(forKey: "NaruHostTuningPractice") }
    /// Where the per-session exchange folders live (tests point it elsewhere).
    static var shareBaseDirectory = HostSetupShare.defaultBaseDirectory
    /// Per-host optimizer memory (tests point it elsewhere).
    static var store = HostTuningStore.shared

    /// What the session connects with when the profile's optimizer "adjust automatically" is on
    /// (NaruOptimizer, optimizer agent): context from HostCodecMemory, the stored facts and the last
    /// observation of this host, and the main screen's size as the expected desktop.
    static func effective(for profile: ConnectionProfile) -> NaruOptimizer.Effective {
        let hostKey = HostTuning.hostKey(host: profile.host, port: profile.port)
        let file = profile.optimization.autoAdjust ? Self.store.load(hostKey: hostKey) : HostTuningStore.HostFile(hostKey: hostKey)
        var w: Int?, h: Int?
        if let screen = NSScreen.main {
            let scale = profile.display.useRetinaResolution ? screen.backingScaleFactor : 1
            w = Int(screen.frame.width * scale)
            h = Int(screen.frame.height * scale)
        }
        let context = NaruOptimizer.Context(
            hostSendsHEVC: HostCodecMemory.shared.sendsHEVC(host: profile.host, port: profile.port),
            hostClass: file.facts.map(HostTuning.hardwareClass), desktopWidth: w, desktopHeight: h,
            observation: file.observation)
        return NaruOptimizer.effective(profile: profile, context: context)
    }

    init(owner: SessionWindowController) {
        self.owner = owner
        super.init()
        HostSetupRunnerBridge.install()
    }

    // MARK: - HostInputTarget

    var isConnected: Bool { owner?.inputSession != nil }

    var unicodeInputAvailable: Bool { owner?.inputSession?.unicodeInputAvailable ?? false }

    var hasFocus: Bool {
        guard NSApp.isActive, let owner, let key = NSApp.keyWindow else { return false }
        return owner.isSessionWindow(key) || (panel != nil && key === panel)
    }

    func releaseHeldKeys() {
        guard let owner, let s = owner.inputSession else { return }
        for view in owner.allViews {
            let releases = view.translator.releaseAll()
            if !releases.isEmpty { s.send(releases) }
        }
    }

    func send(_ events: [InjectionEvent]) {
        guard let s = owner?.inputSession else { return }
        s.send(events.map { e -> KeyAction in
            switch e {
            case let .key(code, down): return .scancode(code, down: down, isRepeat: false)
            case let .unicode(unit, down): return .unicode(unit, down: down)
            }
        })
    }

    // MARK: - session events (from SessionWindowController)

    func sessionStateChanged(_ state: SessionState) {
        switch state {
        case .connected:
            connectionGeneration += 1
            firstFrameTime = nil
            framesAtConnect = owner?.inputSession?.rawStats()?.frames_decoded ?? 0
            connectedAt = clock.now
            maxFPS = 0
            startSampler()
            if runtime != nil { ensureShared() }
        case .reconnecting, .disconnected, .idle, .connecting:
            firstFrameTime = nil
            shareAnnounced = false
            if state == .disconnected || state == .idle { stopSampler() }
        }
    }

    /// The session window is going away.
    func sessionEnded() {
        stopSampler()
        endInputLock()
        runtime?.cancel()
        closePanel()
        share?.destroy()
        share = nil
    }

    // MARK: - starting a flow

    func start(kind: HostTuning.FlowKind) {
        guard let owner, let window = owner.window else { return }
        if let panel {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        guard owner.inputSession != nil else {
            owner.postHostSetupNotice(HostSetupL10n.notConnected, symbol: "wifi.exclamationmark")
            return
        }
        guard let makeView = HostTuningUI.makeView else {
            owner.postHostSetupNotice(HostSetupL10n.viewUnavailable, symbol: "exclamationmark.triangle.fill")
            return
        }
        let share = self.share ?? HostSetupShare(sessionID: owner.id, baseDirectory: Self.shareBaseDirectory)
        do { try share.prepare() } catch {
            owner.postHostSetupNotice("\(error)", symbol: "exclamationmark.triangle.fill")
            return
        }
        self.share = share
        HostSetupShare.removeStale(baseDirectory: Self.shareBaseDirectory,
                                   keeping: Set(SessionManager.shared.controllers.map(\.id)).union([owner.id]))

        let profile = owner.profile
        let hostKey = HostTuning.hostKey(host: profile.host, port: profile.port)
        let records = Self.store.load(hostKey: hostKey).records
        HostTuning.selfTestWritesAbsentDefault = UserDefaults.standard.bool(forKey: "NaruHostTuningSelfTest")
        let flow = HostTuning.Flow(kind: kind, hostKey: hostKey, share: HostTuning.shareName,
                                   practice: Self.practiceMode, goal: profile.optimization.goal,
                                   observation: currentObservation(), records: records)
        let model = HostTuningFlowModel(flow: flow, title: profile.displayName)
        let injector = RunDialogInjector(target: self, clock: clock, latch: latch)
        let watcher = MarkerWatcher(directory: share.directory, clock: clock)
        let rt = HostTuningRuntime(model: model, share: share, injector: injector, watcher: watcher,
                                   lender: PasteboardLender())
        rt.host = self
        // effects wait (briefly) until the drive is announced, so Windows can find the files
        model.execute = { [weak self] fx in self?.execute(fx) }
        model.close = { [weak self] in self?.closePanel() }
        runtime = rt
        pendingEffects = []
        ensureShared()

        let panel = makePanel(content: makeView(model), over: window)
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
        model.send(.start)
        if !latch.isOpen { askWhetherPromptAnswered(in: panel) }
    }

    private func execute(_ fx: [HostTuning.Flow.Effect]) {
        pendingEffects += fx
        flushEffects()
    }

    private func flushEffects() {
        guard let rt = runtime, !pendingEffects.isEmpty else { return }
        let needsDrive = pendingEffects.contains { if case .run = $0 { return true }; if case .showManual = $0 { return true }; return false }
        if needsDrive, !shareAnnounced {
            // up to 8 s for the announce; then go on anyway (the marker timeout handles a failure)
            if shareWaitStarted == nil { shareWaitStarted = clock.now }
            if clock.now - (shareWaitStarted ?? clock.now) < 8 {
                clock.after(0.1) { [weak self] in self?.pollShare(); self?.flushEffects() }
                return
            }
        }
        shareWaitStarted = nil
        let fx = pendingEffects
        pendingEffects = []
        rt.execute(fx)
    }

    private func ensureShared() {
        guard let s = owner?.inputSession, let share else { return }
        if s.sharedFolderState(name: HostTuning.shareName) == NARU_SHARE_STATE_NONE {
            s.shareFolder(name: HostTuning.shareName, path: share.directory.path)
        }
        pollShare()
    }

    private func pollShare() {
        guard let s = owner?.inputSession else { shareAnnounced = false; return }
        shareAnnounced = s.sharedFolderState(name: HostTuning.shareName) == NARU_SHARE_STATE_ANNOUNCED
    }

    private func unshare() {
        owner?.inputSession?.unshareFolder(name: HostTuning.shareName)
        shareAnnounced = false
    }

    // MARK: - panel

    private func makePanel(content: NSView, over window: NSWindow) -> NSPanel {
        let size = NSSize(width: max(560, content.fittingSize.width), height: max(420, content.fittingSize.height))
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                            backing: .buffered, defer: false)
        panel.title = HostSetupL10n.panelTitle
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isFloatingPanel = false
        panel.contentView = content
        panel.delegate = self
        let f = window.frame
        panel.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: f.maxY - size.height - 80))
        window.addChildWindow(panel, ordered: .above)
        return panel
    }

    private func closePanel() {
        endInputLock()
        if let panel {
            self.panel = nil
            panel.delegate = nil
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            panel.close()
        }
        if let rt = runtime, !rt.isFinished { rt.cancel() }
        runtime = nil
        pendingEffects = []
        awaitingReconnectObservation = false
        unshare()
        // the folder stays until the session ends (emptied by the next flow)
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSPanel) === panel else { return }
        panel = nil
        closePanel()
    }

    private func askWhetherPromptAnswered(in panel: NSPanel) {
        let alert = NSAlert()
        alert.messageText = HostSetupL10n.promptStillOpenTitle
        alert.informativeText = HostSetupL10n.promptStillOpenText
        alert.addButton(withTitle: HostSetupL10n.promptManual)
        alert.addButton(withTitle: HostSetupL10n.promptAnswered)
        alert.beginSheetModal(for: panel) { [weak self] response in
            if response == .alertSecondButtonReturn { self?.latch.open() }
        }
    }

    // MARK: - HostTuningRuntimeHost

    func runtimeInjecting(_ active: Bool) {
        if active { beginInputLock() } else { endInputLock() }
    }

    func runtimeAwaitingConsent(_ waiting: Bool) {
        guard let owner else { return }
        if waiting {
            owner.postHostSetupNotice(HostSetupL10n.pressYes, symbol: "lock.shield", duration: 120)
            // out of the way of the prompt (it opens in the middle of the remote screen)
            if let panel, let w = owner.window {
                let f = w.frame
                panel.setFrameOrigin(NSPoint(x: f.maxX - panel.frame.width - 16, y: f.maxY - panel.frame.height - 60))
            }
        }
    }

    func runtimeRequestReconnect() {
        guard let owner else { return }
        awaitingReconnectObservation = true
        reconnectWaitStarted = nil
        owner.postHostSetupNotice(HostSetupL10n.reconnecting, symbol: "arrow.clockwise", duration: 4)
        owner.hostSetupReconnect()
    }

    func runtimeFinished() {
        closePanel()
    }

    func runtimePasteboardChanged() {
        owner?.inputSession?.clipboardChanged()
    }

    var runtimeClipboardRedirected: Bool { owner?.profile.redirection.clipboard ?? false }

    func runtimeSave(record: HostTuning.Record) {
        Self.store.save(record: record)
    }

    func runtimeSave(facts: HostTuning.Facts, hostKey: String) {
        Self.store.saveFacts(facts, hostKey: hostKey)
    }

    // MARK: - input lock

    /// While a line is typed, the user's own keys and clicks must not reach the remote (they would
    /// land in the Run dialog). Window level, no change to the desktop view: a local event monitor
    /// swallows input aimed at the session's windows and the panel; Esc stops the typing.
    private func beginInputLock() {
        guard lockMonitor == nil, let owner else { return }
        let mask: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp,
                                           .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
                                           .scrollWheel, .leftMouseDragged, .rightMouseDragged]
        lockMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self else { return event }
            let w = event.window
            let ours = w.map { self.owner?.isSessionWindow($0) == true || $0 === self.panel } ?? (event.type == .keyDown || event.type == .keyUp)
            guard ours else { return event }
            if event.type == .keyDown, event.keyCode == 53 { self.runtime?.cancelTyping() } // Esc
            return nil
        }
        for w in owner.sessionWindows {
            guard let content = w.contentView else { continue }
            let shield = HostSetupShieldView(frame: content.bounds)
            shield.autoresizingMask = [.width, .height]
            content.addSubview(shield, positioned: .above, relativeTo: nil)
            shieldViews.append(shield)
        }
    }

    private func endInputLock() {
        if let m = lockMonitor { NSEvent.removeMonitor(m) }
        lockMonitor = nil
        shieldViews.forEach { $0.removeFromSuperview() }
        shieldViews = []
    }

    // MARK: - statistics, first frame, passive diagnosis, reconnect verification

    private func startSampler() {
        sampler?.invalidate()
        sampler = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
    }

    private func stopSampler() {
        sampler?.invalidate()
        sampler = nil
    }

    private func sample() {
        guard let owner, let s = owner.inputSession, let st = s.rawStats() else { return }
        if firstFrameTime == nil, st.frames_decoded > framesAtConnect { firstFrameTime = clock.now }
        if st.fps > maxFPS { maxFPS = st.fps }
        if runtime != nil, !shareAnnounced { pollShare() }
        let since = clock.now - (connectedAt ?? clock.now)

        if awaitingReconnectObservation, firstFrameTime != nil {
            // give the new connection a moment to show its codec (first graphics after the reconnect)
            if reconnectWaitStarted == nil { reconnectWaitStarted = clock.now }
            let codecKnown = st.graphics.0 != 0 && st.frames_decoded > framesAtConnect + 10
            if codecKnown || clock.now - (reconnectWaitStarted ?? clock.now) > 10 {
                awaitingReconnectObservation = false
                if let o = currentObservation() {
                    Self.store.saveObservation(o, hostKey: HostTuning.hostKey(host: owner.profile.host, port: owner.profile.port))
                    runtime?.reconnected(o)
                }
            }
        }

        if !diagnosisDone, since >= 10, firstFrameTime != nil {
            diagnosisDone = true
            passiveDiagnosis()
        }
        // after a minute the sampler only serves running flows / reconnect checks
        if diagnosisDone, runtime == nil, !awaitingReconnectObservation, since > 60 { stopSampler() }
    }

    func currentObservation() -> HostTuning.SessionObservation? {
        guard let owner, let st = owner.inputSession?.rawStats() else { return nil }
        return HostTuning.SessionObservation(stats: st, fpsWhileMoving: maxFPS > 1 ? maxFPS : nil,
                                             monitorCount: 1 + owner.monitorWindows.count)
    }

    /// Once per session, statistics only (no input to the remote PC), non-blocking.
    private func passiveDiagnosis() {
        guard let owner, owner.profile.optimization.notifyOnConnect, runtime == nil,
              let o = currentObservation() else { return }
        Self.store.saveObservation(o, hostKey: HostTuning.hostKey(host: owner.profile.host, port: owner.profile.port))
        let findings = HostTuning.diagnose(observation: o).filter(\.actionable)
        guard let first = findings.first else { return }
        let text: String
        if first.items.contains(.hevc), first.values.count >= 2 {
            text = HostSetupL10n.diagnosisNoHEVC(size: first.values[0], codec: first.values[1])
        } else {
            text = HostSetupL10n.diagnosisGeneric
        }
        owner.postHostSetupNotice(text, symbol: "wand.and.stars", duration: 15)
    }
}

/// The "sending a command" card over the session (visual only: input is swallowed by the monitor).
final class HostSetupShieldView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.25).cgColor
        let card = NSVisualEffectView()
        card.material = .hudWindow
        card.state = .active
        card.wantsLayer = true
        card.layer?.cornerRadius = 12
        card.translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: HostSetupL10n.sending)
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let detail = NSTextField(wrappingLabelWithString: HostSetupL10n.sendingDetail)
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let row = NSStackView(views: [spinner, title])
        row.spacing = 8
        let stack = NSStackView(views: [row, detail])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        addSubview(card)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
            card.centerXAnchor.constraint(equalTo: centerXAnchor),
            card.topAnchor.constraint(equalTo: topAnchor, constant: 72),
            card.widthAnchor.constraint(equalToConstant: 380),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // input is handled by the controller's event monitor; the card itself takes no clicks
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
