// Host setup runtime, pure part: the automatic path (method A, design-host-setup.md §3, §6.1).
// Types one line into the remote Run dialog: Win+R, wait, the line as Unicode key events,
// Enter (or Ctrl+Shift+Enter for a line that needs administrator rights).
//
// Safety rules enforced here (not left to the UI):
//  - Nothing is sent unless the session is connected, has drawn its first frame at least
//    `minimumSettledTime` ago, has the focus, and the server accepts Unicode key events (with
//    scancodes the text would depend on the remote keyboard layout / IME state).
//  - Before Enter every step re-checks: user cancel (Esc), focus lost, disconnect, reconnect.
//    An abort releases every key the injection holds and closes the Run dialog with Escape
//    (unless the connection went away), so a half line is never run.
//  - After an elevated launch the latch closes: no input at all goes out through the runner
//    until the controller re-opens it (completion marker arrived or the user dismissed the wait).
//    The app never types into the UAC prompt.

import Foundation

/// What the runner needs from the session. The app implements it with RDPSession and the
/// session window; the tests with a recorder (or the facade against a local test server).
@MainActor
protocol HostInputTarget: AnyObject {
    var isConnected: Bool { get }
    /// +1 per (re)connection of the engine, automatic reconnects included.
    var connectionGeneration: Int { get }
    /// Clock time at which the current connection's first frame was on screen; nil before.
    var firstFrameTime: TimeInterval? { get }
    /// The server accepts Unicode key events (naru_session_unicode_input).
    var unicodeInputAvailable: Bool { get }
    /// The session window (or a sheet of it) is the key window of the active app.
    var hasFocus: Bool { get }
    /// Releases every key the user's own keyboard holds down on the remote.
    func releaseHeldKeys()
    func send(_ events: [InjectionEvent])
}

/// Closed after an elevated launch: the UAC prompt (or whatever the remote shows now) must not
/// get a single key from the app.
@MainActor
final class InjectionLatch {
    enum Reason: Equatable, Sendable { case awaitingElevation }
    private(set) var closedFor: Reason?
    var isOpen: Bool { closedFor == nil }
    /// Events the runner tried to send while closed (must stay 0; checked by the tests).
    private(set) var violations = 0

    func close(_ reason: Reason) { closedFor = reason }
    func open() { closedFor = nil }
    func noteViolation() { violations += 1 }
}

@MainActor
final class RunDialogInjector {
    enum Refusal: Equatable, Sendable {
        case notConnected
        case settling(remaining: TimeInterval)
        case noFocus
        case unicodeUnavailable
        case line(RunLineScript.LineProblem)
        case latchClosed
        case busy
    }

    enum Abort: Equatable, Sendable {
        case cancelled, focusLost, disconnected, reconnected
    }

    enum Outcome: Equatable, Sendable {
        case refused(Refusal)
        /// `runDialogOpened`: Win+R went out (and Escape was sent to close it, unless the
        /// connection was gone).
        case aborted(Abort, runDialogOpened: Bool)
        case sent(elevated: Bool)
    }

    let target: HostInputTarget
    let clock: HostSetupClock
    let latch: InjectionLatch
    var config: RunnerConfig
    /// How long `run` waits for the settling gate before refusing.
    var maximumSettleWait: TimeInterval = 10

    private(set) var isRunning = false
    /// Everything this runner sent (tests, diagnostics).
    private(set) var sentLog: [InjectionEvent] = []

    private var steps: [InjectionStep] = []
    private var index = 0
    private var committed = false
    private var generation = 0
    private var held: [UInt32] = [] // keys this injection holds down, in press order
    private var winRDone = false
    private var elevated = false
    private var completion: ((Outcome) -> Void)?
    private var pending: HostSetupTimer?
    private var cancelRequested = false

    init(target: HostInputTarget, clock: HostSetupClock, latch: InjectionLatch, config: RunnerConfig = .standard) {
        self.target = target
        self.clock = clock
        self.latch = latch
        self.config = config
    }

    /// Why `line` could not be sent right now (nil: it could).
    func preflight(_ line: String) -> Refusal? {
        if isRunning { return .busy }
        if !latch.isOpen { return .latchClosed }
        if let p = RunLineScript.check(line, config: config) { return .line(p) }
        if !target.isConnected { return .notConnected }
        guard let first = target.firstFrameTime else { return .settling(remaining: config.minimumSettledTime) }
        let remaining = first + config.minimumSettledTime - clock.now
        if remaining > 0 { return .settling(remaining: remaining) }
        if !target.unicodeInputAvailable { return .unicodeUnavailable }
        if !target.hasFocus { return .noFocus }
        return nil
    }

    /// Types `line` and runs it. Waits for the settling gate (up to `maximumSettleWait`), refuses
    /// on any other failed precondition. `completion` is called exactly once.
    func run(line: String, elevated: Bool, completion: @escaping (Outcome) -> Void) {
        if isRunning { completion(.refused(.busy)); return }
        startOrWait(line: line, elevated: elevated, waited: 0, completion: completion)
    }

    /// User cancel (Esc in the overlay). Before Enter: aborts. After: ignored (the line runs).
    func cancel() {
        guard isRunning, !committed else { return }
        cancelRequested = true
        // Do not wait for the next step: abort now (a wait may be 1.5 s long).
        pending?.cancel()
        pending = nil
        abort(.cancelled)
    }

    // MARK: - internals

    private func startOrWait(line: String, elevated: Bool, waited: TimeInterval,
                             completion: @escaping (Outcome) -> Void) {
        let refusal = preflight(line)
        if case let .settling(remaining)? = refusal, waited + remaining <= maximumSettleWait {
            isRunning = true // busy while waiting
            pending = clock.after(remaining + 0.05) { [weak self] in
                guard let self else { return }
                self.pending = nil
                self.isRunning = false
                if self.cancelRequested { self.cancelRequested = false; completion(.aborted(.cancelled, runDialogOpened: false)); return }
                self.startOrWait(line: line, elevated: elevated, waited: waited + remaining + 0.05, completion: completion)
            }
            self.completion = completion
            self.steps = []
            return
        }
        if let refusal { completion(.refused(refusal)); return }

        isRunning = true
        cancelRequested = false
        committed = false
        winRDone = false
        held = []
        index = 0
        self.elevated = elevated
        self.completion = completion
        generation = target.connectionGeneration
        steps = RunLineScript.steps(line: line, elevated: elevated, config: config)
        // The user's own held keys (a modifier still down from the menu shortcut …) first.
        target.releaseHeldKeys()
        advance()
    }

    private func abortReason() -> Abort? {
        if cancelRequested { return .cancelled }
        if !target.isConnected { return .disconnected }
        if target.connectionGeneration != generation { return .reconnected }
        if !target.hasFocus { return .focusLost }
        return nil
    }

    private func advance() {
        while index < steps.count {
            let step = steps[index]
            if !committed, let reason = abortReason() { abort(reason); return }
            index += 1
            switch step {
            case let .send(events):
                emit(events)
                if events == [.key(HostKeyCode.leftWin, down: false)] { winRDone = true }
            case let .wait(seconds):
                pending = clock.after(seconds) { [weak self] in
                    self?.pending = nil
                    self?.advance()
                }
                return
            case .commit:
                committed = true
            }
        }
        finish(.sent(elevated: elevated))
    }

    private func emit(_ events: [InjectionEvent]) {
        guard latch.isOpen else { latch.noteViolation(); return }
        for e in events {
            if case let .key(code, down) = e {
                if down { held.append(code) } else { held.removeAll { $0 == code } }
            }
        }
        sentLog += events
        target.send(events)
    }

    private func abort(_ reason: Abort) {
        guard isRunning, completion != nil else { return }
        pending?.cancel()
        pending = nil
        let connectionUsable = target.isConnected && target.connectionGeneration == generation
        if connectionUsable {
            // Keys this injection pressed are released in any case (a stuck Win key would turn
            // the user's next keys into shortcuts).
            if !held.isEmpty {
                emit(held.reversed().map { .key($0, down: false) })
            }
            // Close the Run dialog so the half-typed line is discarded, not run later.
            if winRDone {
                emit([.key(HostKeyCode.escape, down: true), .key(HostKeyCode.escape, down: false)])
            }
        }
        finish(.aborted(reason, runDialogOpened: winRDone))
    }

    private func finish(_ outcome: Outcome) {
        if case .sent(elevated: true) = outcome { latch.close(.awaitingElevation) }
        isRunning = false
        cancelRequested = false
        steps = []
        let done = completion
        completion = nil
        done?(outcome)
    }
}
