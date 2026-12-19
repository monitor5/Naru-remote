import Foundation
import QuartzCore
import NaruCore
import NaruEngine
import NaruRender
import os

// MARK: - Values handed to the UI
// The value types (DisconnectReason, CertificatePrompt, CredentialKind/Prompt/Answer, RemoteDisplay,
// SessionState) live in NaruCore (SessionValues.swift); their C conversions stay here.

extension SessionState {
    init(_ s: naru_state) {
        switch s {
        case NARU_STATE_CONNECTING: self = .connecting
        case NARU_STATE_CONNECTED: self = .connected
        case NARU_STATE_RECONNECTING: self = .reconnecting
        case NARU_STATE_DISCONNECTED: self = .disconnected
        default: self = .idle
        }
    }
}

/// Everything the protocol thread reports, delivered on the main thread.
@MainActor
protocol RDPSessionDelegate: AnyObject {
    func rdpSession(_ session: RDPSession, stateChanged state: SessionState, reason: DisconnectReason?)
    func rdpSession(_ session: RDPSession, desktopResizedTo width: Int, _ height: Int)
    func rdpSession(_ session: RDPSession, cursorChanged cursor: RemoteCursorState)
    func rdpSession(_ session: RDPSession, status: String)
    func rdpSession(_ session: RDPSession, keyboardIndicators leds: UInt32)
    /// Must call `reply` exactly once (on any thread). Not calling it never deadlocks:
    /// `RDPSession.close()` cancels outstanding prompts.
    func rdpSession(_ session: RDPSession, verifyCertificate cert: CertificatePrompt,
                    reply: @escaping @Sendable (naru_cert_decision) -> Void)
    func rdpSession(_ session: RDPSession, needsCredentials prompt: CredentialPrompt,
                    reply: @escaping @Sendable (CredentialAnswer?) -> Void)
    /// Multi-monitor: what the server made of the monitor layout (after every desktop change,
    /// ResetGraphics, Monitor Layout PDU and sent layout).
    func rdpSession(_ session: RDPSession, monitorLayout: ServerMonitorLayout)
    /// Colour (hdr.md §3.3): the video stream became / stopped being one the engine can present
    /// as HDR (colour path SDR_GAMUT or HDR_TONEMAP). Raw, no hysteresis.
    func rdpSession(_ session: RDPSession, hdrStream: Bool)
}

extension RDPSessionDelegate {
    func rdpSession(_ session: RDPSession, monitorLayout: ServerMonitorLayout) {}
    func rdpSession(_ session: RDPSession, hdrStream: Bool) {}
}

/// A one-shot answer the protocol thread waits for.
private final class PromptBox<T>: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var done = false
    private var value: T?

    func complete(_ v: T?) {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        value = v
        lock.unlock()
        semaphore.signal()
    }

    func wait() -> T? {
        semaphore.wait()
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private struct HandleBox: @unchecked Sendable {
    let handle: OpaquePointer
    let retained: Unmanaged<RDPSession>
}

/// Swift wrapper around one `naru_session` (one connection attempt + its auto-reconnects).
///
/// Lifetime: `start()` retains `self` for the C callbacks (user pointer). `close()` asks the
/// engine to stop and frees it on a background queue; the retain is released only after
/// `naru_session_free` has joined the protocol thread, so no callback can ever see a
/// deallocated object. All `naru_*` calls that take the handle happen on the main thread,
/// and `close()` nils the handle there, so none can use a freed session.
final class RDPSession: @unchecked Sendable {
    let profile: ConnectionProfile
    let renderer: MetalRenderer
    @MainActor weak var delegate: RDPSessionDelegate?
    /// Input still held on the server, handed from the window's previous engine session to
    /// this one (start) and from this one to the next (close). nil: not carried.
    private let inputCarry: HeldInputCarry?

    @MainActor private(set) var handle: OpaquePointer?
    private let closed = AtomicFlag(false)
    private var retainedSelf: Unmanaged<RDPSession>?
    private let rendererOwner: UInt64

    // Outstanding prompts, so close() can cancel them.
    private let promptLock = NSLock()
    private var promptCancels: [Int: () -> Void] = [:]
    private var nextPromptID = 0

    // --- protocol thread only ---------------------------------------------------------
    private var fbBase: UnsafePointer<UInt8>?
    private var fbStride = 0
    private var fbToken: UInt64 = 0
    private var pointerCache: [UInt64: RemotePointer] = [:]
    /// The engine session for the renderer's HDR plane copy (set before connecting; valid until
    /// naru_session_free, which joins this thread).
    private var engineHandle: OpaquePointer?
    /// Colour path watch (hdr.md §3.3): checked at most every 250 ms while frames arrive.
    private var colourCheckedAt: CFTimeInterval = 0
    private var colourHDR = false
    // -----------------------------------------------------------------------------------

    // Global bookkeeping for shutdown and leak checks.
    private static let reaperQueue = DispatchQueue(label: "naru.session.reaper", attributes: .concurrent)
    private static let reaperGroup = DispatchGroup()
    private static let liveLock = OSAllocatedUnfairLock(initialState: 0)
    /// Engine sessions created and not yet freed (protocol threads that may still run).
    static var liveEngineSessions: Int { liveLock.withLock { $0 } }

    @MainActor
    init(profile: ConnectionProfile, renderer: MetalRenderer, inputCarry: HeldInputCarry? = nil) {
        self.profile = profile
        self.renderer = renderer
        self.inputCarry = inputCarry
        self.rendererOwner = renderer.beginOwner()
        precondition(Self.dirtyRectMatchesEngine, "DirtyRect must have the memory layout of naru_rect")
    }

    /// The engine's frame rectangles are handed to the renderer by rebinding the pointer.
    static let dirtyRectMatchesEngine: Bool =
        MemoryLayout<DirtyRect>.size == MemoryLayout<naru_rect>.size
        && MemoryLayout<DirtyRect>.stride == MemoryLayout<naru_rect>.stride
        && MemoryLayout<DirtyRect>.alignment == MemoryLayout<naru_rect>.alignment
        && MemoryLayout<DirtyRect>.offset(of: \.x) == MemoryLayout<naru_rect>.offset(of: \.x)
        && MemoryLayout<DirtyRect>.offset(of: \.y) == MemoryLayout<naru_rect>.offset(of: \.y)
        && MemoryLayout<DirtyRect>.offset(of: \.w) == MemoryLayout<naru_rect>.offset(of: \.w)
        && MemoryLayout<DirtyRect>.offset(of: \.h) == MemoryLayout<naru_rect>.offset(of: \.h)

    var isClosed: Bool { closed.value }

    // MARK: - lifecycle (main thread)

    /// Result of announcing the multi-monitor layout at connect (nil: none was given).
    @MainActor private(set) var initialLayoutStatus: naru_layout_status?

    /// Configures and starts the engine. Returns an error text, or nil on success.
    /// `layout` (≥ 2 monitors): announced in the connection data (naru_session_set_monitors);
    /// if the engine refuses it the session connects with `display` alone (logged, never fails).
    @MainActor
    func start(display: RemoteDisplay, layout: RemoteLayout? = nil, username: String, domain: String,
               password: String?, gatewayPassword: String?) -> String? {
        precondition(handle == nil && retainedSelf == nil, "RDPSession.start called twice")
        var cb = naru_callbacks()
        let retained = Unmanaged.passRetained(self)
        retainedSelf = retained
        cb.user = retained.toOpaque()
        cb.state_changed = { user, state, info in RDPSession.from(user).onState(state, info) }
        cb.desktop_resized = { user, px, w, h, stride in RDPSession.from(user).onDesktopResized(px, w, h, stride) }
        cb.frame_updated = { user, rects, count in RDPSession.from(user).onFrame(rects, count) }
        cb.pointer_set = { user, bgra, w, h, hx, hy in RDPSession.from(user).onPointer(bgra, w, h, hx, hy) }
        cb.pointer_hidden = { user in RDPSession.from(user).deliverCursor(.hidden) }
        cb.pointer_default = { user in RDPSession.from(user).deliverCursor(.systemDefault) }
        cb.verify_certificate = { user, cert in RDPSession.from(user).onVerify(cert) }
        cb.authenticate = { user, creds in RDPSession.from(user).onAuthenticate(creds) }
        cb.keyboard_indicators = { user, leds in RDPSession.from(user).onIndicators(leds) }
        cb.status_message = { user, msg in RDPSession.from(user).onStatus(msg) }

        guard let h = naru_session_new(&cb) else {
            retainedSelf = nil
            retained.release()
            return L10n.startFailed
        }
        handle = h
        engineHandle = h
        Self.liveLock.withLock { $0 += 1 }
        // what the window's previous engine session left held: released once this one connects
        inputCarry?.hand(to: h)
        // colour (hdr.md §3.3): the profile's HDR setting; the plane is asked for by the window
        // once a view presents HDR (setHDROutput)
        naru_session_set_hdr_mode(h, profile.display.hdr == .off ? NARU_HDR_OFF : NARU_HDR_AUTO)
        naru_session_set_monitor_callback(h, { user, report in
            guard let user, let report else { return }
            RDPSession.from(user).onMonitorReport(report.pointee)
        }, retained.toOpaque())

        // Options (FreeRDP command line syntax).
        let args = ConnectionArguments.build(for: profile)
        var errorBuffer = [CChar](repeating: 0, count: 512)
        let argsOK = withCStringArray(args) { argv in
            naru_session_apply_args(h, Int32(args.count), argv, &errorBuffer, errorBuffer.count)
        }
        if !argsOK {
            let message = String(cString: errorBuffer)
            NSLog("Naru: engine rejected options %@: %@", args.joined(separator: " "), message)
            return message.isEmpty ? L10n.startFailed : message
        }
        // Host setup (HostSetup/, hostsetup-runtime.md): rdpdr always loaded, so the setup drive can
        // be added during the session; Unicode key events requested, so the runner types
        // independent of the remote keyboard layout / IME (the translator still decides what it
        // sends); an IRP for a drive that was just removed is answered with an error instead of
        // ending the connection (upstream treats it as a channel failure).
        _ = naru_session_set(h, "FreeRDP_DeviceRedirection", "TRUE")
        _ = naru_session_set(h, "FreeRDP_UnicodeInput", "TRUE")
        _ = naru_session_set(h, "FreeRDP_IgnoreInvalidDevices", "TRUE")

        // Credentials: "DOMAIN\user" is split here because the engine takes the
        // strings verbatim (the command line parser that would split it is bypassed).
        var user = username, dom = domain
        if dom.isEmpty, let slash = user.firstIndex(of: "\\") {
            dom = String(user[..<slash])
            user = String(user[user.index(after: slash)...])
        }
        naru_session_set_credentials(h, user.isEmpty ? nil : user, dom.isEmpty ? nil : dom,
                                     (password?.isEmpty ?? true) ? nil : password)

        let gw = profile.gateway
        if gw.enabled, !gw.useSessionCredentials {
            naru_session_set_gateway_credentials(
                h, gw.username.isEmpty ? nil : gw.username, gw.domain.isEmpty ? nil : gw.domain,
                (gatewayPassword?.isEmpty ?? true) ? nil : gatewayPassword)
        }

        naru_session_set_display(h, UInt32(clamping: display.width), UInt32(clamping: display.height),
                                 UInt32(clamping: display.desktopScale), UInt32(clamping: display.deviceScale))
        if let layout, layout.monitors.count > 1 {
            let status = MonitorEngineBridge.setInitialLayout(h, layout)
            initialLayoutStatus = status
            if status != NARU_LAYOUT_OK {
                NSLog("Naru: monitor layout refused (%s), connecting with one monitor: %@",
                      naru_layout_status_string(status), String(describing: layout.monitors))
            }
        }

        if !naru_session_connect(h) { return L10n.startFailed }
        startNetworkWatch() // liveness (RDPSession+Liveness.swift)
        return nil
    }

    /// Ends the session (if still running) and frees the engine in the background.
    /// Idempotent. Pending prompts are answered with reject / cancel.
    @MainActor
    func close() {
        closed.value = true
        let cancels: [() -> Void] = promptLock.withLock {
            let c = Array(promptCancels.values)
            promptCancels.removeAll()
            return c
        }
        cancels.forEach { $0() }

        guard let h = handle else {
            // start() failed before an engine existed, or close() already ran.
            if let r = retainedSelf { retainedSelf = nil; r.release() }
            return
        }
        stopNetworkWatch() // liveness
        handle = nil
        naru_session_disconnect(h)
        // after the disconnect nothing more goes out: what is held now is for the next session
        inputCarry?.store(from: h)
        guard let retained = retainedSelf else { return }
        retainedSelf = nil
        let box = HandleBox(handle: h, retained: retained)
        Self.reaperGroup.enter()
        Self.reaperQueue.async {
            naru_session_free(box.handle) // joins the protocol thread
            box.retained.release()
            Self.liveLock.withLock { $0 -= 1 }
            Self.reaperGroup.leave()
        }
    }

    /// Waits until every closed session has been freed (or the timeout passed).
    /// Returns false on timeout.
    @discardableResult
    static func waitForTeardown(timeout: TimeInterval) -> Bool {
        reaperGroup.wait(timeout: .now() + timeout) == .success
    }

    // MARK: - input / control (main thread; all no-ops once closed or not connected)

    @MainActor var state: SessionState {
        guard let h = handle else { return .disconnected }
        return SessionState(naru_session_state(h))
    }

    @MainActor func send(_ actions: [KeyAction]) {
        guard let h = handle else { return }
        for action in actions {
            switch action {
            case let .scancode(code, down, isRepeat): naru_send_scancode(h, code, down, isRepeat)
            case let .unicode(unit, down): naru_send_unicode(h, unit, down)
            }
        }
    }

    @MainActor func mouseMove(_ x: Int32, _ y: Int32) {
        guard let h = handle else { return }
        naru_send_mouse_move(h, x, y)
        #if DEBUG
        Self.inputCountsForTest.moves += 1
        Self.inputCountsForTest.lastMove = (x, y)
        #endif
    }

    /// Input actually handed to the engine (tests: pointer over the connection bar must not count).
    /// Recorded in debug builds only (tests and harnesses build debug): a release build does not
    /// pay for it on every pointer move (architecture.md §6 latent bug 13).
    @MainActor static var inputCountsForTest: (moves: Int, buttons: Int, lastMove: (Int32, Int32)) = (0, 0, (0, 0))
    @MainActor static var lastButtonForTest: (Int32, Int32) = (0, 0)

    @MainActor func mouseButton(_ button: naru_button, down: Bool, _ x: Int32, _ y: Int32) {
        guard let h = handle else { return }
        naru_send_mouse_button(h, button, down, x, y)
        #if DEBUG
        Self.inputCountsForTest.buttons += 1
        Self.lastButtonForTest = (x, y)
        #endif
    }

    @MainActor func mouseWheel(_ delta: Int32, horizontal: Bool, _ x: Int32, _ y: Int32) {
        if let h = handle { naru_send_mouse_wheel(h, delta, horizontal, x, y) }
    }

    @MainActor func focusIn(leds: UInt32) {
        if let h = handle { naru_send_focus_in(h, leds) }
    }

    @MainActor var canResize: Bool {
        guard let h = handle else { return false }
        return naru_session_can_resize(h)
    }

    @MainActor @discardableResult
    func resize(_ d: RemoteDisplay) -> Bool {
        guard let h = handle else { return false }
        return naru_session_resize(h, UInt32(clamping: d.width), UInt32(clamping: d.height),
                                   UInt32(clamping: d.desktopScale), UInt32(clamping: d.deviceScale))
    }

    /// Multi-monitor layout change over Display Control (queued; any state the engine accepts).
    @MainActor func setMonitorLayout(_ layout: RemoteLayout) -> naru_layout_status {
        guard let h = handle else { return NARU_LAYOUT_WRONG_STATE }
        return MonitorEngineBridge.sendLayout(h, layout)
    }

    /// Display Control caps of this connection (nil until they arrived).
    @MainActor var displayCaps: naru_display_caps? {
        guard let h = handle else { return nil }
        return MonitorEngineBridge.displayCaps(h)
    }

    /// The engine's newest monitor report (nil before the first desktop).
    @MainActor func monitorReport() -> ServerMonitorLayout? {
        guard let h = handle else { return nil }
        return MonitorEngineBridge.report(h)
    }

    @MainActor func setOutputSuppressed(_ suppressed: Bool) {
        // Any state: the engine records the wish and its protocol thread applies it while
        // connected (also after an auto-reconnect, or when a pending connect completes).
        guard let h = handle else { return }
        naru_session_set_output_suppressed(h, suppressed)
    }

    @MainActor func clipboardChanged() {
        if let h = handle { naru_clipboard_local_changed(h) }
    }

    /// Numbers the adaptive Retina policy watches (NaruCore `LinkSample`). nil when not connected.
    typealias LinkQuality = LinkSample

    @MainActor func linkQuality() -> LinkQuality? {
        guard let h = handle else { return nil }
        var st = naru_stats()
        guard naru_session_get_stats(h, &st) else { return nil }
        return LinkQuality(rttMs: Int(st.rtt_ms),
                           bandwidthKbps: LinkPolicy.trustedBandwidth(reportedKbps: Int(st.bandwidth_kbps), inKbps: Int(st.in_kbps)),
                           fps: Double(st.fps), decodeMs: Double(st.decode_ms))
    }

    /// What the graphics pipeline is doing right now (NaruCore `VideoCodecSample`). nil when not
    /// connected or before the first graphics update.
    typealias VideoCodecState = VideoCodecSample

    @MainActor func videoCodecState() -> VideoCodecState? {
        guard let h = handle else { return nil }
        var st = naru_stats()
        guard naru_session_get_stats(h, &st) else { return nil }
        let codec = withUnsafeBytes(of: st.graphics) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        return VideoCodecState(capsVersion: st.gfx_caps_version, codec: codec,
                               codecFailures: st.codec_failures, failureRun: st.codec_failures_run,
                               gfxChannelClosed: st.gfx_channel_closed,
                               lastFailedCodec: st.last_failed_codec,
                               refreshRequests: st.refresh_requests)
    }

    /// Engine statistics for the HUD (transport, codec, RTT …) from `naru_session_get_stats`.
    /// Empty when not connected.
    @MainActor func engineStats() -> [(String, String)] {
        guard let h = handle else { return [] }
        var st = naru_stats()
        guard naru_session_get_stats(h, &st) else { return [] }
        func known(_ text: String) -> String { text.isEmpty ? "—" : text }
        var rows: [(String, String)] = []
        rows.append((L10n.hudTransport, known(readC(&st.transport))))
        var graphics = known(readC(&st.graphics))
        if !st.graphics_pipeline { graphics += " · no GFX" }
        rows.append((L10n.hudCodec, graphics))
        rows.append((L10n.hudHardwareDecode,
                     st.hardware_decode_known ? (st.hardware_decode ? L10n.yes : L10n.no) : "—"))
        rows.append((L10n.hudRTT, st.rtt_ms > 0 ? "\(st.rtt_ms) ms" : "—"))
        rows.append((L10n.hudBandwidth, st.bandwidth_kbps > 0
            ? String(format: "%.1f Mbit/s", Double(st.bandwidth_kbps) / 1000) : "—"))
        rows.append((L10n.hudReceived, ByteCountFormatter.string(fromByteCount: Int64(clamping: st.bytes_in &+ st.udp_bytes_in),
                                                                 countStyle: .binary)))
        rows.append((L10n.hudFramesDecoded, "\(st.frames_decoded)"))
        rows.append((L10n.hudDecodeRate, st.fps > 0
            ? String(format: "%.0f fps · %.1f ms", Double(st.fps), Double(st.decode_ms)) : "—"))
        rows.append((L10n.hudBitrate, String(format: "↓ %.1f  ↑ %.1f Mbit/s",
                                             Double(st.in_kbps) / 1000, Double(st.out_kbps) / 1000)))
        if st.reconnects > 0 { rows.append((L10n.hudReconnects, "\(st.reconnects)")) }
        rows.append((L10n.hudLink, Self.linkText(st))) // liveness
        rows.append((L10n.hudSecurity, known(readC(&st.security))))
        rows.append((L10n.hudAudio, known(readC(&st.audio))))
        rows.append((L10n.hudServer, known(readC(&st.server))))
        return rows
    }

    // MARK: - callbacks (protocol thread)

    private static func from(_ user: UnsafeMutableRawPointer?) -> RDPSession {
        Unmanaged<RDPSession>.fromOpaque(user!).takeUnretainedValue()
    }

    private func onState(_ state: naru_state, _ info: UnsafePointer<naru_disconnect_info>?) {
        let s = SessionState(state)
        var reason: DisconnectReason?
        if s == .disconnected {
            // The engine's gdi (and its framebuffer) is gone by now.
            fbBase = nil
            fbToken = 0
            if let i = info?.pointee {
                reason = DisconnectReason(
                    errorCode: i.error_code, errorName: string(i.error_name), errorText: string(i.error_text),
                    errorInfo: i.error_info, infoText: string(i.info_text), byUser: i.by_user,
                    unstable: i.unstable, networkFailure: i.network_failure)
            }
        }
        // Note: during RECONNECTING the gdi survives (FreeRDP neither calls PostDisconnect
        // nor PostConnect on auto-reconnect), and every reallocation of the buffer goes
        // through desktop_resized — so the base pointer stays valid across reconnects.
        onMain { [self] in
            guard !self.isClosed else { return }
            self.delegate?.rdpSession(self, stateChanged: s, reason: reason)
        }
    }

    private func onDesktopResized(_ pixels: UnsafePointer<UInt8>?, _ w: UInt32, _ h: UInt32, _ stride: UInt32) {
        guard !isClosed, let pixels else {
            fbBase = nil
            return
        }
        fbBase = pixels
        fbStride = Int(stride)
        fbToken = renderer.setFramebuffer(owner: rendererOwner, pixels: pixels, width: Int(w),
                                          height: Int(h), stride: Int(stride))
        let width = Int(w), height = Int(h)
        onMain { [self] in
            guard !self.isClosed else { return }
            self.delegate?.rdpSession(self, desktopResizedTo: width, height)
        }
    }

    private func onFrame(_ rects: UnsafePointer<naru_rect>?, _ count: UInt32) {
        guard let base = fbBase, let rects, count > 0, fbToken != 0 else { return }
        // `naru_rect` and `DirtyRect` have the same layout (asserted in init): no copy.
        rects.withMemoryRebound(to: DirtyRect.self, capacity: Int(count)) { dirty in
            renderer.upload(token: fbToken, base: base, stride: fbStride, rects: dirty, count: Int(count),
                            hdr: engineHandle == nil ? nil : self)
        }
        watchColour()
    }

    /// Protocol thread: reports a change of "the stream can be presented as HDR" (no cost while
    /// no frames arrive; one relaxed read of the colour state per 250 ms otherwise).
    private func watchColour() {
        let now = CACurrentMediaTime()
        guard now - colourCheckedAt >= 0.25, let h = engineHandle else { return }
        colourCheckedAt = now
        var info = naru_colour_info()
        let hdr = naru_session_get_colour_info(h, &info) && info.path.rawValue >= NARU_COLOUR_PATH_SDR_GAMUT.rawValue
        guard hdr != colourHDR else { return }
        colourHDR = hdr
        onMain { [self] in
            guard !self.isClosed else { return }
            self.delegate?.rdpSession(self, hdrStream: hdr)
        }
    }

    // MARK: - colour (main thread)

    /// The engine's description of the video stream (HUD), nil until a picture was decoded.
    @MainActor func colourInfo() -> naru_colour_info? {
        guard let h = handle else { return nil }
        var info = naru_colour_info()
        return naru_session_get_colour_info(h, &info) ? info : nil
    }

    /// Some view of this session presents HDR: the engine then produces the HDR plane.
    @MainActor func setHDROutput(_ wanted: Bool) {
        guard let h = handle else { return }
        naru_session_set_hdr_output(h, wanted)
    }

    private func onMonitorReport(_ report: naru_monitor_report) {
        let layout = ServerMonitorLayout(report)
        onMain { [self] in
            guard !self.isClosed else { return }
            self.delegate?.rdpSession(self, monitorLayout: layout)
        }
    }

    private func onPointer(_ bgra: UnsafePointer<UInt8>?, _ w: UInt32, _ h: UInt32, _ hx: UInt32, _ hy: UInt32) {
        guard let bgra, w > 0, h > 0 else { return deliverCursor(.hidden) }
        let width = Int(w), height = Int(h), hotX = Int(hx), hotY = Int(hy)
        let id = RemotePointer.hash(bgra: bgra, width: width, height: height, hotX: hotX, hotY: hotY)
        let pointer: RemotePointer
        if let hit = pointerCache[id] {
            pointer = hit
        } else {
            guard let made = RemotePointer.make(id: id, bgra: bgra, width: width, height: height,
                                                hotX: hotX, hotY: hotY) else { return }
            if pointerCache.count >= 64 { pointerCache.removeAll(keepingCapacity: true) }
            pointerCache[id] = made
            pointer = made
        }
        deliverCursor(.shape(pointer))
    }

    private func deliverCursor(_ cursor: RemoteCursorState) {
        onMain { [self] in
            guard !self.isClosed else { return }
            self.delegate?.rdpSession(self, cursorChanged: cursor)
        }
    }

    private func onIndicators(_ leds: UInt32) {
        onMain { [self] in
            guard !self.isClosed else { return }
            self.delegate?.rdpSession(self, keyboardIndicators: leds)
        }
    }

    private func onStatus(_ message: UnsafePointer<CChar>?) {
        guard let message else { return }
        let text = String(cString: message)
        onMain { [self] in
            guard !self.isClosed else { return }
            self.delegate?.rdpSession(self, status: text)
        }
    }

    /// Registers a prompt so `close()` can cancel it; returns nil when already closed.
    private func register<T>(_ box: PromptBox<T>) -> Int? {
        promptLock.withLock { () -> Int? in
            // Checked under the lock close() takes, so a prompt cannot slip past it.
            guard !closed.value else { return nil }
            nextPromptID += 1
            let id = nextPromptID
            promptCancels[id] = { box.complete(nil) }
            return id
        }
    }

    private func unregister(_ id: Int) {
        promptLock.withLock { _ = promptCancels.removeValue(forKey: id) }
    }

    private func onVerify(_ certPtr: UnsafePointer<naru_certificate>?) -> naru_cert_decision {
        guard let c = certPtr?.pointee else { return NARU_CERT_REJECT }
        let prompt = CertificatePrompt(
            host: string(c.host), port: c.port, commonName: string(c.common_name), subject: string(c.subject),
            issuer: string(c.issuer), fingerprint: string(c.fingerprint), flags: c.flags, changed: c.changed,
            oldSubject: string(c.old_subject), oldIssuer: string(c.old_issuer),
            oldFingerprint: string(c.old_fingerprint))
        let box = PromptBox<naru_cert_decision>()
        guard let id = register(box) else { return NARU_CERT_REJECT }
        onMain { [self] in
            guard !self.isClosed, let delegate = self.delegate else { return box.complete(nil) }
            delegate.rdpSession(self, verifyCertificate: prompt) { box.complete($0) }
        }
        let decision = box.wait()
        unregister(id)
        return decision ?? NARU_CERT_REJECT
    }

    private func onAuthenticate(_ credsPtr: UnsafeMutablePointer<naru_credentials>?) -> Bool {
        guard let creds = credsPtr else { return false }
        let kind: CredentialKind
        switch creds.pointee.kind {
        case NARU_AUTH_SERVER: kind = .server
        case NARU_AUTH_GATEWAY: kind = .gateway
        case NARU_AUTH_SMARTCARD_PIN: kind = .smartcardPIN
        default: kind = .other
        }
        let prompt = CredentialPrompt(kind: kind, username: readC(&creds.pointee.username),
                                      domain: readC(&creds.pointee.domain))
        let box = PromptBox<CredentialAnswer>()
        guard let id = register(box) else { return false }
        onMain { [self] in
            guard !self.isClosed, let delegate = self.delegate else { return box.complete(nil) }
            delegate.rdpSession(self, needsCredentials: prompt) { box.complete($0) }
        }
        let answer = box.wait()
        unregister(id)
        guard let answer, !isClosed else { return false }
        var user = answer.username, dom = answer.domain
        if dom.isEmpty, let slash = user.firstIndex(of: "\\") {
            dom = String(user[..<slash])
            user = String(user[user.index(after: slash)...])
        }
        writeC(user, into: &creds.pointee.username)
        writeC(dom, into: &creds.pointee.domain)
        writeC(answer.password, into: &creds.pointee.password)
        return true
    }
}

// MARK: - C string helpers

private func string(_ p: UnsafePointer<CChar>?) -> String {
    p.map { String(cString: $0) } ?? ""
}

/// Reads a NUL-terminated string out of a fixed-size C char array (imported as a tuple).
private func readC<T>(_ tuple: inout T) -> String {
    withUnsafeBytes(of: &tuple) { raw in
        let bytes = raw.bindMemory(to: UInt8.self)
        let end = bytes.firstIndex(of: 0) ?? bytes.count
        return String(decoding: UnsafeBufferPointer(rebasing: bytes[..<end]), as: UTF8.self)
    }
}

/// The desktop view's input goes to the session through `SessionInput` (same engine calls).
extension RDPSession: SessionInput {
    @MainActor func mouseButton(_ b: MouseButton, down: Bool, _ x: Int32, _ y: Int32) {
        let button: naru_button
        switch b {
        case .left: button = NARU_BUTTON_LEFT
        case .right: button = NARU_BUTTON_RIGHT
        case .middle: button = NARU_BUTTON_MIDDLE
        case .back: button = NARU_BUTTON_BACK
        case .forward: button = NARU_BUTTON_FORWARD
        }
        mouseButton(button, down: down, x, y)
    }

    @MainActor func focusIn(capsLock: Bool) {
        focusIn(leds: capsLock ? UInt32(NARU_LED_CAPS_LOCK) : 0)
    }
}

/// The renderer copies the engine's HDR plane through the session (protocol thread, inside
/// `upload`; `engineHandle` is valid until naru_session_free, which joins that thread).
extension RDPSession: HDRPlaneSource {
    func lockPlane() -> HDRPlaneView? {
        guard let h = engineHandle else { return nil }
        var p = naru_hdr_plane()
        guard naru_session_lock_hdr_plane(h, &p, true) else { return nil }
        return HDRPlaneView(texels: p.texels, width: p.width, height: p.height, stride: p.stride,
                            dirty: DirtyRect(x: p.dirty.x, y: p.dirty.y, w: p.dirty.w, h: p.dirty.h))
    }

    func unlockPlane() {
        if let h = engineHandle { naru_session_unlock_hdr_plane(h) }
    }
}

/// Writes `value` NUL-terminated into a fixed-size C char array, truncating on a UTF-8
/// character boundary.
private func writeC<T>(_ value: String, into tuple: inout T) {
    withUnsafeMutableBytes(of: &tuple) { raw in
        let cap = raw.count
        guard cap > 0 else { return }
        var utf8 = Array(value.utf8)
        if utf8.count > cap - 1 {
            var n = cap - 1
            while n > 0, (utf8[n] & 0xC0) == 0x80 { n -= 1 } // do not split a character
            utf8 = Array(utf8[..<n])
        }
        raw.copyBytes(from: utf8)
        for i in utf8.count..<cap { raw[i] = 0 }
    }
}

/// Calls `body` with a C `argv` (const char* const*) for `strings`.
private func withCStringArray<R>(_ strings: [String], _ body: (UnsafePointer<UnsafePointer<CChar>?>) -> R) -> R {
    let duplicated: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
    defer { duplicated.forEach { free($0) } }
    let argv: [UnsafePointer<CChar>?] = duplicated.map { $0.map { UnsafePointer($0) } } + [nil]
    return argv.withUnsafeBufferPointer { body($0.baseAddress!) }
}
