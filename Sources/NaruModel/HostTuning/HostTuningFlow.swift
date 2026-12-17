import Foundation

extension HostTuning {
    public enum FlowKind: String, Codable, CaseIterable, Sendable {
        /// Read and show (the user may go on to apply).
        case check
        /// Read, preselect the recommended items.
        case applyRecommended
        /// The "H.265 (HEVC) setup…" entry: only the `hevc` item.
        case hevc
        /// Undo Naru's latest changes on this host.
        case undo
    }

    /// Check → recommend → apply → verify → (reconnect) → (undo), as a pure state machine.
    ///
    /// The session layer (runtime) executes the effects and reports back with events. The machine
    /// never decides by looking at the remote screen: only marker files in the share, timeouts and
    /// the session's own statistics after a reconnect. Previous values are recorded (`.saveRecord`)
    /// before any write runs; the app never answers the UAC prompt (`.askUserToConfirmUAC` only shows
    /// "press Yes on the remote screen" and stops typing).
    public struct Flow: Sendable {
        public enum Path: String, Codable, Sendable {
            /// Naru types the line into Win+R.
            case automatic
            /// The user runs the line (copy button); Naru only watches the share.
            case manual
        }

        public enum FailReason: String, Codable, Hashable, Sendable {
            /// The marker did not arrive in time.
            case timeout
            /// q.json could not be read.
            case badResult
            /// Typing into the session was not possible (runtime's reason in `runFailure`).
            case cannotType
        }

        public enum Step: Hashable, Sendable {
            case idle
            /// Explain what will be read; [Start] / [Run it myself] / [Cancel].
            case explain
            /// Waiting for q.done of the first read.
            case reading(Path)
            case readFailed(FailReason)
            /// Facts and per-item states; selection.
            case review
            /// Exact commands shown; [Apply] / [Back].
            case confirm
            /// Elevated command started: "press Yes on the remote screen". `line` = direct-line index (nil: apply.cmd).
            case waitingForConsent(Path, line: Int?)
            /// apply.started seen, waiting for apply.done.
            case writing
            /// Reading back.
            case verifying
            /// The write did not take effect (declined, or the elevated command could not reach the share).
            case applyNotConfirmed
            /// Outcome shown; may offer [Reconnect now].
            case result
            /// Waiting for the reconnected session's statistics.
            case awaitingReconnect
            /// Undo list (and conflicts) shown; [Undo] / [Cancel].
            case undoReview
            case finished
            case cancelled
        }

        public enum Choice: Hashable, Sendable {
            case startAutomatic
            case startManual
            case toggle(ItemID)
            case select(Set<ItemID>)
            /// Review → confirm (shows the exact commands).
            case reviewChanges
            case back
            /// Confirm the write (or the undo); `force` also undoes values someone else changed.
            case confirm(force: Bool)
            case retry
            case useDirectLines
            case useManual
            /// Manual path: "I ran it" (re-arms the wait, useful after a long pause).
            case iRanIt
            case reconnectNow
            case later
            /// Undo the record just written (offered when the result is not what was wanted).
            case undo
            case done
        }

        public enum Event: Hashable, Sendable {
            case start
            case userChose(Choice)
            /// q.json content (the runtime may also deliver it as `.markerSeen("q.done", payload:)`).
            case factsArrived(Data)
            case markerSeen(String, payload: Data?)
            case timeout(String)
            case runFailed(String)
            case reconnected(SessionObservation)
            case cancel
        }

        public enum Effect: Hashable, Sendable {
            case removeFiles([String])
            case placeFiles([String: Data])
            /// Type this line into Win+R (Enter, or Ctrl+Shift+Enter when elevated).
            case run(RunLine)
            /// Show the line for the user to run (copy button), do not type.
            case showManual(RunLine)
            /// When `name` appears in the share: read `payload` (if any) and send `.markerSeen(name, payload:)`.
            /// After `seconds`: send `.timeout(name)`. A new wait replaces the previous one.
            case waitForMarker(name: String, seconds: Double, payload: String?)
            case stopWaiting
            /// Show "press Yes on the remote screen"; stop input injection until a marker or timeout.
            case askUserToConfirmUAC
            case requestReconnect
            case saveRecord(Record)
            case saveFacts(Facts)
            case showResult(Result)
            case finished
        }

        public struct Result: Hashable, Sendable {
            public enum Outcome: String, Codable, Sendable {
                case checked, applied, partiallyApplied, notApplied, undone, partiallyUndone, nothingToDo, readOnly
            }
            public var outcome: Outcome
            public var matched: [ItemID] = []
            public var failed: [ItemID] = []
            /// Written and verified, take effect after the remote PC restarts.
            public var restartItems: [ItemID] = []
            /// Written and verified, take effect on the next connection.
            public var reconnectItems: [ItemID] = []
            /// HEVC judged after reconnecting: true = caps 11.x and HEVC frames.
            public var hevcConfirmed: Bool?
            public var observation: SessionObservation?
            public var conflicts: [UndoConflict] = []

            public var offersReconnect: Bool { !reconnectItems.isEmpty && hevcConfirmed == nil }
        }

        public struct Timeouts: Hashable, Sendable {
            public var read: Double = 45
            public var manual: Double = 900
            public var consent: Double = 120
            public var applyDone: Double = 30
            public init() {}
        }

        // configuration
        public let kind: FlowKind
        public let hostKey: String
        public let share: String
        public let practice: Bool
        public let goal: OptimizationGoal
        public var observation: SessionObservation?
        public var records: [Record]
        public var timeouts = Timeouts()
        private let clock: @Sendable () -> Date

        // state
        public private(set) var step: Step = .idle
        public private(set) var path: Path = .automatic
        public private(set) var facts: Facts?
        public private(set) var recommendations: [Recommendation] = []
        public private(set) var selection: Set<ItemID> = []
        public private(set) var plan: ApplyPlan?
        /// The write in progress (saved before it runs).
        public private(set) var record: Record?
        /// For undo: the record being undone.
        public private(set) var undoTarget: Record?
        public private(set) var conflicts: [UndoConflict] = []
        public private(set) var result: Result?
        /// The line the user is asked to run on the manual path.
        public private(set) var manualLine: RunLine?
        public private(set) var runFailure: String?
        private var phase: Phase = .initialRead
        private var applyLog: [String: Int]?
        private var directIndex = 0
        /// The elevated command never signalled that it started (UAC declined, or the share was not reachable from it).
        public private(set) var consentTimedOut = false
        private var undoing = false

        private enum Phase: Hashable, Sendable { case initialRead, verifyRead }

        public init(kind: FlowKind, hostKey: String, share: String = HostTuning.shareName, practice: Bool = false,
                    goal: OptimizationGoal = .balanced, observation: SessionObservation? = nil, records: [Record] = [],
                    clock: @escaping @Sendable () -> Date = { Date() }) {
            self.kind = kind
            self.hostKey = hostKey
            self.share = share
            self.practice = practice
            self.goal = goal
            self.observation = observation
            self.records = records
            self.clock = clock
        }

        /// Writes are possible on this PC (no block reason).
        public var writable: Bool { facts.map { HostTuning.blockReasons($0).isEmpty } ?? false }
        public var blockReasons: [BlockReason] { facts.map(HostTuning.blockReasons) ?? [] }
        /// Items shown in the review (HEVC setup: only `hevc`).
        public var visibleRecommendations: [Recommendation] {
            kind == .hevc ? recommendations.filter { $0.item == .hevc } : recommendations
        }
        public var selectedChanges: [Change] {
            recommendations.filter { selection.contains($0.item) && $0.state.canSelect }.flatMap(\.changes)
        }

        // MARK: Event handling

        public mutating func handle(_ event: Event) -> [Effect] {
            switch event {
            case .cancel:
                guard step != .finished, step != .cancelled else { return [] }
                step = .cancelled
                return [.stopWaiting, .finished]
            case .start:
                guard step == .idle else { return [] }
                step = .explain
                return []
            case .userChose(let c):
                return choose(c)
            case .factsArrived(let data):
                return factsArrived(data)
            case .markerSeen(let name, let payload):
                return marker(name, payload: payload)
            case .timeout(let name):
                return timedOut(name)
            case .runFailed(let why):
                return runFailed(why)
            case .reconnected(let o):
                return reconnected(o)
            }
        }

        // MARK: Reading

        private mutating func startRead(_ p: Path, phase: Phase) -> [Effect] {
            path = p
            self.phase = phase
            let line = HostTuning.readRunLine(share: share)
            var fx: [Effect] = [
                .removeFiles([Files.readResult, Files.readDone, Files.readOutput]),
                .placeFiles([Files.readScript: Data(HostTuning.readScript(practice: practice, share: share).utf8)]),
            ]
            if p == .automatic {
                manualLine = nil
                fx.append(.run(line))
            } else {
                manualLine = line
                fx.append(.showManual(line))
            }
            fx.append(.waitForMarker(name: Files.readDone, seconds: p == .automatic ? timeouts.read : timeouts.manual,
                                     payload: Files.readResult))
            step = phase == .initialRead ? .reading(p) : .verifying
            return fx
        }

        private mutating func factsArrived(_ data: Data) -> [Effect] {
            let reading: Bool
            switch step {
            case .reading, .verifying: reading = true
            default: reading = false
            }
            guard reading else { return [] }
            guard let f = try? HostTuning.parseFacts(data) else {
                if phase == .verifyRead { return finishWrite(verifiedWith: nil) }
                step = .readFailed(.badResult)
                return [.stopWaiting]
            }
            facts = f
            var fx: [Effect] = [.stopWaiting, .saveFacts(f)]
            if phase == .verifyRead {
                fx += finishWrite(verifiedWith: f)
                return fx
            }
            if kind == .undo || undoing {
                fx += prepareUndo(target: undoTarget ?? records.filter { $0.undone == nil && $0.undoOf == nil }
                    .sorted { $0.date > $1.date }.first)
                return fx
            }
            recommendations = HostTuning.recommendations(facts: f, observation: observation, goal: goal, records: records)
            let visible = visibleRecommendations
            selection = Set(visible.filter { kind == .hevc ? $0.state.canSelect : $0.preselected }.map(\.item))
            step = .review
            return fx
        }

        // MARK: Choices

        private mutating func choose(_ c: Choice) -> [Effect] {
            switch (step, c) {
            case (.explain, .startAutomatic), (.readFailed, .retry):
                return startRead(.automatic, phase: .initialRead)
            case (.explain, .startManual), (.readFailed, .useManual), (.reading(.automatic), .useManual):
                return startRead(.manual, phase: .initialRead)
            case (.reading(.manual), .iRanIt):
                return [.waitForMarker(name: Files.readDone, seconds: timeouts.manual, payload: Files.readResult)]

            case (.review, .toggle(let id)):
                guard writable, recommendations.first(where: { $0.item == id })?.state.canSelect == true else { return [] }
                if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
                return []
            case (.review, .select(let ids)):
                guard writable else { return [] }
                selection = ids.filter { id in recommendations.first { $0.item == id }?.state.canSelect == true }
                return []
            case (.review, .reviewChanges):
                let changes = selectedChanges
                guard writable, !changes.isEmpty else { return [] }
                plan = HostTuning.applyPlan(changes: changes, share: share, practice: practice)
                step = .confirm
                return []
            case (.review, .done), (.result, .done), (.result, .later), (.readFailed, .done), (.applyNotConfirmed, .done):
                step = .finished
                return [.stopWaiting, .finished]

            case (.confirm, .back):
                step = .review
                return []
            case (.confirm, .confirm(_)), (.undoReview, .confirm(force: false)):
                return startWrite(path: .automatic)
            case (.undoReview, .confirm(force: true)):
                guard let target = undoTarget, let f = facts else { return [] }
                let (changes, _) = HostTuning.undoPlan(for: target, current: f, force: true)
                plan = HostTuning.applyPlan(changes: changes, share: share, practice: target.practice)
                return startWrite(path: .automatic)
            case (.undoReview, .done), (.undoReview, .back):
                step = .finished
                return [.finished]

            case (.applyNotConfirmed, .retry):
                return startWrite(path: .automatic)
            case (.applyNotConfirmed, .useManual), (.waitingForConsent(.automatic, _), .useManual):
                return startWrite(path: .manual)
            case (.applyNotConfirmed, .useDirectLines):
                directIndex = 0
                return runDirect()
            case (.waitingForConsent(.manual, _), .iRanIt):
                return [.waitForMarker(name: Files.applyDone, seconds: timeouts.manual, payload: Files.applyLog)]

            case (.result, .reconnectNow):
                step = .awaitingReconnect
                return [.requestReconnect]
            case (.result, .undo), (.awaitingReconnect, .undo):
                guard let r = record else { return [] }
                return beginUndo(of: r)
            case (.awaitingReconnect, .later), (.awaitingReconnect, .done):
                step = .finished
                return [.finished]
            default:
                return []
            }
        }

        // MARK: Writing

        private mutating func startWrite(path p: Path) -> [Effect] {
            guard let plan, let f = facts, let primary = plan.runLines.first else { return [] }
            path = p
            consentTimedOut = false
            applyLog = nil
            var fx: [Effect] = []
            if record == nil || step == .confirm || step == .undoReview {
                var r = HostTuning.makeRecord(changes: plan.changes, hostKey: hostKey, facts: f, date: clock(),
                                              practice: undoTarget?.practice ?? practice)
                if let target = undoTarget { r.undoOf = target.id; r.createdPracticeRoot = false }
                record = r
                fx.append(.saveRecord(r)) // previous values are on disk before anything runs
            }
            fx.append(.removeFiles([Files.applyStarted, Files.applyLog, Files.applyDone]))
            fx.append(.placeFiles(plan.files))
            if p == .automatic {
                manualLine = nil
                fx.append(.run(primary))
            } else {
                manualLine = primary
                fx.append(.showManual(primary))
            }
            if primary.elevated { fx.append(.askUserToConfirmUAC) }
            fx.append(.waitForMarker(name: Files.applyStarted, seconds: p == .automatic ? timeouts.consent : timeouts.manual,
                                     payload: nil))
            step = .waitingForConsent(p, line: nil)
            return fx
        }

        private mutating func runDirect() -> [Effect] {
            guard let plan, directIndex < plan.directLines.count else {
                return startRead(.automatic, phase: .verifyRead)
            }
            let line = plan.directLines[directIndex]
            step = .waitingForConsent(.automatic, line: directIndex)
            var fx: [Effect] = []
            if let m = line.marker { fx.append(.removeFiles([m])) }
            fx.append(.run(line))
            if line.elevated { fx.append(.askUserToConfirmUAC) }
            fx.append(.waitForMarker(name: line.marker ?? "direct\(directIndex + 1).done", seconds: timeouts.consent, payload: nil))
            return fx
        }

        private mutating func marker(_ name: String, payload: Data?) -> [Effect] {
            if name == Files.readDone {
                guard let payload else {
                    if case .reading = step { step = .readFailed(.badResult); return [.stopWaiting] }
                    if step == .verifying { return finishWrite(verifiedWith: nil) }
                    return []
                }
                return factsArrived(payload)
            }
            switch step {
            case .waitingForConsent(_, let line):
                if line == nil, name == Files.applyStarted {
                    step = .writing
                    return [.waitForMarker(name: Files.applyDone, seconds: timeouts.applyDone, payload: Files.applyLog)]
                }
                if line == nil, name == Files.applyDone { // started marker missed: fine
                    applyLog = payload.map(HostTuning.parseApplyLog)
                    return startRead(.automatic, phase: .verifyRead)
                }
                if let i = line, name == (plan?.directLines[i].marker ?? "direct\(i + 1).done") {
                    directIndex = i + 1
                    return runDirect()
                }
                return []
            case .writing where name == Files.applyDone:
                applyLog = payload.map(HostTuning.parseApplyLog)
                return startRead(.automatic, phase: .verifyRead)
            default:
                return []
            }
        }

        private mutating func timedOut(_ name: String) -> [Effect] {
            switch step {
            case .reading:
                guard name == Files.readDone else { return [] }
                step = .readFailed(.timeout)
                return []
            case .verifying:
                guard name == Files.readDone else { return [] }
                return finishWrite(verifiedWith: nil)
            case .waitingForConsent(_, let line):
                if let i = line {
                    // no marker from a direct line: go on (the read-back decides)
                    directIndex = i + 1
                    return runDirect()
                }
                guard name == Files.applyStarted || name == Files.applyDone else { return [] }
                consentTimedOut = true
                // Declined, or the elevated command could not reach the share: the read-back tells.
                return startRead(.automatic, phase: .verifyRead)
            case .writing:
                guard name == Files.applyDone else { return [] }
                return startRead(.automatic, phase: .verifyRead)
            default:
                return []
            }
        }

        private mutating func runFailed(_ why: String) -> [Effect] {
            runFailure = why
            switch step {
            case .reading(.automatic):
                return startRead(.manual, phase: .initialRead)
            case .verifying where path == .automatic:
                return startRead(.manual, phase: .verifyRead)
            case .waitingForConsent(.automatic, nil):
                return startWrite(path: .manual)
            case .waitingForConsent(.automatic, .some):
                step = .applyNotConfirmed
                return [.stopWaiting]
            default:
                return []
            }
        }

        /// Verification after a write (or after giving up on markers). `f` nil = read-back failed.
        private mutating func finishWrite(verifiedWith f: Facts?) -> [Effect] {
            guard var r = record else { return [] }
            var fx: [Effect] = [.stopWaiting]
            guard let f else {
                // Could not read back: keep the record pending (undo still possible), say so.
                result = Result(outcome: .notApplied, failed: r.items)
                step = .result
                fx.append(.showResult(result!))
                return fx
            }
            r = HostTuning.verify(r, facts: f, log: applyLog)
            record = r
            fx.append(.saveRecord(r))
            let isUndo = r.undoOf != nil
            let matchedItems = Set(r.entries.filter { $0.verification == .matched }.compactMap(\.item))
            let failedItems = Set(r.entries.filter { $0.verification == .mismatch }.compactMap(\.item))
            let nothingChanged = r.entries.allSatisfy { $0.verification == .mismatch && $0.observed == $0.before }

            if nothingChanged && !r.entries.isEmpty {
                step = .applyNotConfirmed
                return fx
            }
            var res = Result(outcome: .applied)
            res.matched = HostTuning.catalog.map(\.id).filter { matchedItems.contains($0) && !failedItems.contains($0) }
            res.failed = HostTuning.catalog.map(\.id).filter { failedItems.contains($0) }
            if isUndo {
                res.outcome = failedItems.isEmpty ? .undone : .partiallyUndone
                if failedItems.isEmpty, var target = undoTarget {
                    target.undone = clock()
                    undoTarget = target
                    fx.append(.saveRecord(target))
                    if let i = records.firstIndex(where: { $0.id == target.id }) { records[i] = target }
                }
                res.conflicts = conflicts
            } else {
                res.outcome = failedItems.isEmpty ? .applied : (matchedItems.isEmpty ? .notApplied : .partiallyApplied)
                res.restartItems = res.matched.filter { HostTuning.item($0).takesEffect != .newConnection }
                res.reconnectItems = res.matched.filter { HostTuning.item($0).takesEffect == .newConnection }
                records.append(r)
            }
            result = res
            step = .result
            fx.append(.showResult(res))
            return fx
        }

        // MARK: Reconnect check

        private mutating func reconnected(_ o: SessionObservation) -> [Effect] {
            guard step == .awaitingReconnect, var res = result else { return [] }
            observation = o
            res.observation = o
            if res.reconnectItems.contains(.hevc) {
                res.hevcConfirmed = (o.capsMajor ?? 0) >= 11 && o.isHEVC
            }
            result = res
            step = .result
            return [.showResult(res)]
        }

        // MARK: Undo

        private mutating func beginUndo(of r: Record) -> [Effect] {
            undoTarget = r
            record = nil
            undoing = true
            // Read the current state first (someone may have changed a value since).
            return startRead(path, phase: .initialRead)
        }

        private mutating func prepareUndo(target: Record?) -> [Effect] {
            guard let target, let f = facts else {
                result = Result(outcome: .nothingToDo)
                step = .result
                return [.showResult(result!)]
            }
            undoTarget = target
            let (changes, conflicts) = HostTuning.undoPlan(for: target, current: f)
            self.conflicts = conflicts
            plan = HostTuning.applyPlan(changes: changes, share: share, practice: target.practice)
            if changes.isEmpty && conflicts.isEmpty {
                var t = target
                t.undone = clock()
                undoTarget = t
                result = Result(outcome: .nothingToDo)
                step = .result
                return [.saveRecord(t), .showResult(result!)]
            }
            step = .undoReview
            return []
        }
    }
}
