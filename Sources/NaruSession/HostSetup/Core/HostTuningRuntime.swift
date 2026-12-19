// Host setup runtime: executes HostTuning.Flow's effects (NaruHostTuning, docs/handoff/optimizer.md)
// against a session — files into the exchange folder, Run-dialog lines through the injector,
// marker files through the watcher, the manual path through the clipboard — and feeds the
// outcomes back to the flow as events. No AppKit windows here (the controller does those through
// `HostTuningRuntimeHost`), so the whole flow runs in the tests against a simulated host.

import Foundation
import NaruCore
import NaruHostTuning

@MainActor
protocol HostTuningRuntimeHost: AnyObject {
    /// A line is being typed: lock the user's input (and show "Sending a command…"), or unlock.
    func runtimeInjecting(_ active: Bool)
    /// An elevated line was started: Windows shows its permission prompt, which only the user
    /// answers. Nothing is typed until the flow's marker arrives (or the user says it is answered).
    func runtimeAwaitingConsent(_ waiting: Bool)
    /// "Applies on the next connection": reconnect quietly; call `reconnected(_:)` afterwards.
    func runtimeRequestReconnect()
    func runtimeFinished()
    /// The manual path put the line on the pasteboard: announce it to the remote clipboard.
    func runtimePasteboardChanged()
    /// Clipboard redirection is on for this session (else the line is only shown, with Copy).
    var runtimeClipboardRedirected: Bool { get }
    func runtimeSave(record: HostTuning.Record)
    func runtimeSave(facts: HostTuning.Facts, hostKey: String)
}

@MainActor
final class HostTuningRuntime {
    typealias Effect = HostTuning.Flow.Effect

    let model: HostTuningFlowModel
    let share: HostSetupShare
    let injector: RunDialogInjector
    let watcher: MarkerWatcher
    let lender: PasteboardLender?
    weak var host: HostTuningRuntimeHost?

    private var queue: [Effect] = []
    private var typing = false
    private var watch: UUID?
    private var fileFailures = 0
    private(set) var awaitingConsent = false
    private(set) var isFinished = false
    /// What happened, in order (tests, diagnostics; no secrets: lines are commands we generated).
    private(set) var log: [String] = []

    init(model: HostTuningFlowModel, share: HostSetupShare, injector: RunDialogInjector, watcher: MarkerWatcher,
         lender: PasteboardLender?) {
        self.model = model
        self.share = share
        self.injector = injector
        self.watcher = watcher
        self.lender = lender
        model.execute = { [weak self] fx in self?.execute(fx) }
    }

    var latch: InjectionLatch { injector.latch }

    func execute(_ effects: [Effect]) {
        queue += effects
        drain()
    }

    /// The user cancelled the flow (window closed, session ending): stop everything, restore.
    func cancel() {
        guard !isFinished else { return }
        if injector.isRunning { injector.cancel() }
        model.send(.cancel) // → .stopWaiting, .finished
        cleanUp()
    }

    /// Esc while typing: stop before Enter (the flow then offers the manual path).
    func cancelTyping() {
        injector.cancel()
    }

    /// The user says the Windows permission prompt is gone (answered or closed): typing may
    /// resume. The marker watch keeps running.
    func consentPromptAnswered() {
        latch.open()
        setAwaitingConsent(false)
    }

    /// After the reconnect the flow asked for: the new connection's statistics.
    func reconnected(_ observation: HostTuning.SessionObservation) {
        guard !isFinished else { return }
        model.send(.reconnected(observation))
    }

    // MARK: - effects

    private func drain() {
        while !typing, !queue.isEmpty, !isFinished {
            let effect = queue.removeFirst()
            switch effect {
            case .removeFiles(let names):
                names.forEach(share.remove)
            case .placeFiles(let files):
                do {
                    try share.place(files)
                    fileFailures = 0
                } catch {
                    note("files failed: \(error)")
                    queue.removeAll()
                    fileFailures += 1
                    // once on the manual path too: give up instead of looping
                    model.send(fileFailures > 1 ? .cancel : .runFailed("files: \(error)"))
                    return
                }
            case .run(let line):
                typing = true
                note("run \(line.elevated ? "elevated" : "normal"): \(line.text)")
                host?.runtimeInjecting(true)
                injector.run(line: line.text, elevated: line.elevated) { [weak self] outcome in
                    self?.typed(outcome)
                }
            case .showManual(let line):
                note("manual: \(line.text)")
                if let lender, host?.runtimeClipboardRedirected == true {
                    lender.lend(line.text)
                    host?.runtimePasteboardChanged()
                }
            case .askUserToConfirmUAC:
                setAwaitingConsent(true)
            case .waitForMarker(let name, let seconds, let payload):
                startWatch(name, seconds, payload)
            case .stopWaiting:
                stopWatch()
            case .requestReconnect:
                note("reconnect requested")
                host?.runtimeRequestReconnect()
            case .saveRecord(let r):
                host?.runtimeSave(record: r)
            case .saveFacts(let f):
                host?.runtimeSave(facts: f, hostKey: model.flow.hostKey)
            case .showResult:
                break // the view shows model.flow.result
            case .finished:
                note("finished")
                cleanUp()
                host?.runtimeFinished()
            }
        }
    }

    private func typed(_ outcome: RunDialogInjector.Outcome) {
        typing = false
        host?.runtimeInjecting(false)
        note("outcome: \(outcome)")
        switch outcome {
        case .sent:
            drain()
        case .refused(let r):
            queue.removeAll() // the flow re-plans (manual path)
            model.send(.runFailed(Self.describe(r)))
        case .aborted(let a, _):
            queue.removeAll()
            model.send(.runFailed(Self.describe(a)))
        }
    }

    private func startWatch(_ name: String, _ seconds: Double, _ payload: String?) {
        stopWatch()
        note("wait \(name) \(Int(seconds)) s")
        watch = watcher.watch(name, timeout: seconds) { [weak self] result in
            guard let self else { return }
            self.watch = nil
            switch result {
            case .arrived:
                self.note("marker \(name)")
                // the command ran, so any permission prompt is behind us
                self.latch.open()
                self.setAwaitingConsent(false)
                let data = payload.flatMap { self.share.read($0) }
                self.model.send(.markerSeen(name, payload: data))
            case .timedOut:
                self.note("timeout \(name)")
                // the latch stays as it is: a permission prompt may still be up
                self.model.send(.timeout(name))
            case .cancelled:
                break
            }
        }
    }

    private func stopWatch() {
        if let w = watch {
            watch = nil
            watcher.cancel(w)
        }
    }

    private func setAwaitingConsent(_ on: Bool) {
        guard awaitingConsent != on else { return }
        awaitingConsent = on
        host?.runtimeAwaitingConsent(on)
    }

    private func cleanUp() {
        guard !isFinished else { return }
        isFinished = true
        queue.removeAll()
        stopWatch()
        lender?.restore()
        if awaitingConsent { awaitingConsent = false; host?.runtimeAwaitingConsent(false) }
    }

    private func note(_ s: String) { log.append(s) }

    static func describe(_ r: RunDialogInjector.Refusal) -> String {
        switch r {
        case .notConnected: return "not connected"
        case .settling: return "the session was not ready"
        case .noFocus: return "the session window was not in front"
        case .unicodeUnavailable: return "the remote PC does not accept Unicode key input"
        case .line(let p): return "line rejected: \(p)"
        case .latchClosed: return "waiting for the Windows permission prompt to be answered"
        case .busy: return "busy"
        }
    }

    static func describe(_ a: RunDialogInjector.Abort) -> String {
        switch a {
        case .cancelled: return "cancelled"
        case .focusLost: return "the session window lost the focus"
        case .disconnected: return "the connection ended"
        case .reconnected: return "the connection was re-established"
        }
    }
}
