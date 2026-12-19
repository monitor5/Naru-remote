// Host setup runtime, pure part: executes the effects of a setup flow (HostTuning.Flow in
// NaruHostTuning emits them; see docs/handoff/optimizer.md) against the session: files into the
// exchange folder, one line into the Run dialog (automatic path) or onto the clipboard (manual
// path), marker files, the UAC wait. It reports what happened; deciding what comes next is the
// flow's job.

import Foundation

/// The runtime's view of a flow effect (mirrors HostTuning.Flow's effects; the controller maps).
enum HostSetupEffect: Equatable, Sendable {
    case placeFiles([String: Data])
    /// One Run-dialog line (≤ 259 characters). `elevated`: Ctrl+Shift+Enter (UAC prompt).
    case run(line: String, elevated: Bool)
    /// Wait for `<share>/<name>`.
    case waitForMarker(name: String, seconds: TimeInterval)
}

/// What became of an effect.
enum HostSetupReport: Equatable, Sendable {
    case filesPlaced
    case filesFailed(String)
    /// The line was typed and run. After an elevated line the user must answer the UAC prompt on
    /// the remote screen; the runner sends nothing until a marker arrives or `uacWaitEnded()`.
    case lineSent(elevated: Bool)
    /// The automatic path cannot (or should not) be used: show the line for the user to paste
    /// (it is on the clipboard when `onClipboard`). Marker watching works the same way.
    case lineNeedsManual(line: String, elevated: Bool, reason: ManualReason, onClipboard: Bool)
    /// The flow produced a line the Run dialog cannot take (too long, control characters).
    case lineRejected(RunLineScript.LineProblem)
    case markerArrived(name: String, data: Data?)
    case markerTimedOut(name: String)
    case cancelled
}

enum ManualReason: Equatable, Sendable {
    case userChoseManual
    case unicodeUnavailable       // server did not advertise Unicode input
    case noFocus                  // the session window was not in front
    case notReady                 // not connected / not settled within the wait
    case interrupted(RunDialogInjector.Abort) // focus lost, reconnect … before Enter
    case busy
}

/// Shares / unshares the exchange folder as a drive (the engine; a fake in tests).
@MainActor
protocol HostDriveAnnouncer: AnyObject {
    /// Starts sharing; `completion(true)` once the server has been told.
    func share(name: String, path: String, completion: @escaping (Bool) -> Void)
    func unshare(name: String)
}

@MainActor
final class HostSetupExecutor {
    let share: HostSetupShare
    let injector: RunDialogInjector
    let watcher: MarkerWatcher
    let lender: PasteboardLender?
    /// Automatic path allowed (profile / user choice). Off: every line goes the manual way.
    var automatic = true
    /// Marker waits on the manual path are at least this long (the user has to paste).
    var manualMarkerTimeout: TimeInterval = 600
    /// The last line went the manual way (its marker gets the manual timeout).
    private(set) var lastLineManual = false

    private var markerWatch: UUID?

    init(share: HostSetupShare, injector: RunDialogInjector, watcher: MarkerWatcher, lender: PasteboardLender?) {
        self.share = share
        self.injector = injector
        self.watcher = watcher
        self.lender = lender
    }

    var latch: InjectionLatch { injector.latch }

    func perform(_ effect: HostSetupEffect, report: @escaping (HostSetupReport) -> Void) {
        switch effect {
        case let .placeFiles(files):
            do {
                try share.place(files)
                report(.filesPlaced)
            } catch {
                report(.filesFailed(String(describing: error)))
            }

        case let .run(line, elevated):
            guard automatic else {
                manual(line, elevated, .userChoseManual, report)
                return
            }
            injector.run(line: line, elevated: elevated) { [weak self] outcome in
                guard let self else { return }
                switch outcome {
                case .sent(let e):
                    self.lastLineManual = false
                    report(.lineSent(elevated: e))
                case .refused(.line(let problem)):
                    report(.lineRejected(problem))
                case .refused(let r):
                    let reason: ManualReason
                    switch r {
                    case .unicodeUnavailable: reason = .unicodeUnavailable
                    case .noFocus: reason = .noFocus
                    case .notConnected, .settling: reason = .notReady
                    case .busy, .latchClosed, .line: reason = .busy
                    }
                    self.manual(line, elevated, reason, report)
                case .aborted(.cancelled, _):
                    report(.cancelled)
                case .aborted(let a, _):
                    self.manual(line, elevated, .interrupted(a), report)
                }
            }

        case let .waitForMarker(name, seconds):
            if let w = markerWatch { watcher.cancel(w) }
            let timeout = lastLineManual ? max(seconds, manualMarkerTimeout) : seconds
            markerWatch = watcher.watch(name, timeout: timeout) { [weak self] result in
                guard let self else { return }
                self.markerWatch = nil
                switch result {
                case .arrived(let url, _):
                    // The command ran: the UAC prompt (if any) is over.
                    self.latch.open()
                    self.lender?.restore()
                    report(.markerArrived(name: name, data: try? Data(contentsOf: url)))
                case .timedOut:
                    report(.markerTimedOut(name: name))
                case .cancelled:
                    report(.cancelled)
                }
            }
        }
    }

    /// The user dismissed "press Yes on the remote screen" (or gave up waiting): input may flow
    /// again. The marker watch keeps running.
    func uacWaitEnded() {
        latch.open()
    }

    /// Ends whatever runs (flow closed). Restores the clipboard.
    func cancelAll() {
        injector.cancel()
        if let w = markerWatch { watcher.cancel(w) }
        markerWatch = nil
        lender?.restore()
        latch.open()
    }

    private func manual(_ line: String, _ elevated: Bool, _ reason: ManualReason,
                        _ report: @escaping (HostSetupReport) -> Void) {
        lastLineManual = true
        var onClipboard = false
        if let lender {
            lender.lend(line)
            onClipboard = true
        }
        report(.lineNeedsManual(line: line, elevated: elevated, reason: reason, onClipboard: onClipboard))
    }
}
