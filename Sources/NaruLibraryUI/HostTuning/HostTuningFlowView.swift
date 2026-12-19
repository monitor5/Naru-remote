import AppKit
import NaruCore
import NaruHostTuning
import SwiftUI

/// Installs the flow sheet factory so the session layer can present it without importing NaruLibraryUI.
public enum HostTuningViews {
    @MainActor public static func install() {
        HostTuningUI.makeView = { model in
            NSHostingView(rootView: HostTuningFlowView(model: model))
        }
    }
}

/// The optimizer flow as one sheet: explain → reading → review (facts + items) → confirm → consent →
/// applying → result → (reconnect) → undo. Driven entirely by `HostTuning.Flow` state.
public struct HostTuningFlowView: View {
    @ObservedObject var model: HostTuningFlowModel
    typealias HT = HostTuning

    /// Sheet height (screenshots use a taller one to show everything).
    var height: CGFloat = 560

    public init(model: HostTuningFlowModel) { self.model = model }

    init(model: HostTuningFlowModel, height: CGFloat) {
        self.model = model
        self.height = height
    }

    private var flow: HT.Flow { model.flow }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if flow.practice { Banner(text: L10n.tuningPractice, color: .orange) }
                    content
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
        }
        .frame(width: 620, height: height)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: flow.kind == .undo ? "arrow.uturn.backward.circle" : "slider.horizontal.3")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(flow.kind == .hevc ? L10n.tuningSheetTitleHEVC : flow.kind == .undo ? L10n.tuningSheetTitleUndo : L10n.tuningSheetTitle)
                    .font(.headline)
                Text(model.title).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: Content per step

    @ViewBuilder private var content: some View {
        switch flow.step {
        case .idle, .explain:
            explain
        case .reading(.automatic):
            Progress(text: L10n.tuningReading)
        case .reading(.manual):
            ManualLine(intro: L10n.tuningManualRead, line: flow.manualLine, copy: model.copy)
        case .readFailed(let r):
            Banner(text: L10n.tuningReadFailed(r), color: .red)
            if let why = flow.runFailure { Text(why).font(.caption).foregroundStyle(.secondary) }
        case .review:
            review
        case .confirm:
            confirm
        case .waitingForConsent(let path, _):
            consent(path)
        case .writing:
            Progress(text: L10n.tuningWriting)
        case .verifying:
            Progress(text: L10n.tuningVerifying)
        case .applyNotConfirmed:
            Banner(text: L10n.tuningNotConfirmedHeading, color: .orange)
            Text(L10n.tuningNotConfirmedBody).fixedSize(horizontal: false, vertical: true)
            if let plan = flow.plan { CommandBox(text: plan.regCommands.joined(separator: "\n"), copy: model.copy) }
        case .result:
            result
        case .awaitingReconnect:
            Progress(text: L10n.tuningReconnecting)
        case .undoReview:
            undoReview
        case .finished, .cancelled:
            EmptyView()
        }
    }

    private var explain: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.tuningExplainHeading).font(.title3.weight(.semibold))
            Text(L10n.tuningExplainBody).fixedSize(horizontal: false, vertical: true)
            Label(L10n.tuningExplainInput, systemImage: "keyboard")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let f = flow.facts { FactsTable(facts: f) }
            if !flow.blockReasons.isEmpty {
                Banner(text: L10n.tuningBlockedHeading + "\n" + flow.blockReasons.map(L10n.tuningBlock).joined(separator: "\n"),
                       color: .orange)
            }
            Text(L10n.tuningItemsHeading).font(.headline)
            ForEach(flow.visibleRecommendations) { r in
                ItemRow(rec: r, selected: flow.selection.contains(r.item), enabled: flow.writable && r.state.canSelect,
                        toggle: { model.choose(.toggle(r.item)) })
            }
            if flow.writable, !flow.visibleRecommendations.contains(where: { $0.state == .recommended }) {
                Text(L10n.tuningAllSet).font(.callout).foregroundStyle(.secondary)
            }
            if flow.kind != .hevc, let f = flow.facts { OtherValues(facts: f) }
        }
    }

    private var confirm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.tuningConfirmHeading).font(.title3.weight(.semibold))
            if let plan = flow.plan {
                ChangeList(changes: plan.changes)
                if plan.changes.contains(where: { $0.item.map { HT.item($0).experimental } ?? false }) {
                    Banner(text: L10n.tuningItemRisk(.hevc), color: .orange)
                }
                Text(L10n.tuningUndoHow).font(.callout).fixedSize(horizontal: false, vertical: true)
                if plan.runLines.first?.elevated == true {
                    Label(L10n.tuningConsentAhead, systemImage: "lock.shield")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                DisclosureGroup(L10n.tuningCommands) {
                    CommandBox(text: plan.commandText + "\n\nWin+R: " + (plan.runLines.first?.text ?? ""), copy: model.copy)
                }
            }
        }
    }

    @ViewBuilder private func consent(_ path: HT.Flow.Path) -> some View {
        if path == .automatic {
            VStack(alignment: .leading, spacing: 12) {
                Label(L10n.tuningPressYes, systemImage: "hand.point.up.left")
                    .font(.title3.weight(.semibold))
                Text(L10n.tuningPressYesBody).fixedSize(horizontal: false, vertical: true)
                ProgressView().controlSize(.small)
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                ManualLine(intro: flow.manualLine?.elevated == true ? L10n.tuningManualWrite : L10n.tuningManualWritePlain,
                           line: flow.manualLine, copy: model.copy)
                if let plan = flow.plan {
                    Text(L10n.tuningManualTerminal).font(.callout)
                    CommandBox(text: plan.regCommands.joined(separator: "\n"), copy: model.copy)
                }
            }
        }
    }

    @ViewBuilder private var result: some View {
        if let r = flow.result {
            VStack(alignment: .leading, spacing: 12) {
                if r.hevcConfirmed == false {
                    Label(L10n.tuningNoEffect, systemImage: "exclamationmark.triangle.fill")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.orange)
                } else {
                    Label(L10n.tuningOutcome(r.outcome), systemImage: icon(r.outcome))
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(color(r.outcome))
                }
                if !r.matched.isEmpty {
                    ItemList(title: L10n.tuningVerifiedItems, items: r.matched, symbol: "checkmark.circle.fill", color: .green)
                }
                if !r.failed.isEmpty {
                    ItemList(title: L10n.tuningFailedItems, items: r.failed, symbol: "xmark.circle.fill", color: .red)
                }
                if !r.restartItems.isEmpty, r.outcome == .applied || r.outcome == .partiallyApplied {
                    Label(L10n.tuningRestartNote, systemImage: "arrow.clockwise.circle")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if let ok = r.hevcConfirmed {
                    Banner(text: ok ? L10n.tuningHEVCWorks : L10n.tuningHEVCNot, color: ok ? .green : .orange)
                } else if r.offersReconnect {
                    Text(L10n.tuningReconnectNote).font(.callout)
                }
                if !r.conflicts.isEmpty { Conflicts(conflicts: r.conflicts) }
            }
        }
    }

    private var undoReview: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.tuningUndoHeading).font(.title3.weight(.semibold))
            if let plan = flow.plan, !plan.changes.isEmpty {
                ChangeList(changes: plan.changes.filter { !$0.ref.name.isEmpty })
                DisclosureGroup(L10n.tuningCommands) { CommandBox(text: plan.commandText, copy: model.copy) }
            }
            if !flow.conflicts.isEmpty { Conflicts(conflicts: flow.conflicts) }
        }
    }

    private func icon(_ o: HT.Flow.Result.Outcome) -> String {
        switch o {
        case .applied, .undone, .checked: return "checkmark.seal.fill"
        case .partiallyApplied, .partiallyUndone: return "exclamationmark.triangle.fill"
        case .notApplied: return "xmark.octagon.fill"
        case .nothingToDo, .readOnly: return "info.circle.fill"
        }
    }

    private func color(_ o: HT.Flow.Result.Outcome) -> Color {
        switch o {
        case .applied, .undone, .checked: return .green
        case .partiallyApplied, .partiallyUndone: return .orange
        case .notApplied: return .red
        case .nothingToDo, .readOnly: return .secondary
        }
    }

    // MARK: Footer buttons

    @ViewBuilder private var footer: some View {
        HStack(spacing: 8) {
            switch flow.step {
            case .idle, .explain:
                Button(L10n.tuningRunMyself) { model.choose(.startManual) }
                Spacer()
                Button(L10n.tuningCancel, role: .cancel) { model.send(.cancel) }.keyboardShortcut(.cancelAction)
                Button(L10n.tuningStart) { model.choose(.startAutomatic) }.keyboardShortcut(.defaultAction)
            case .reading(.automatic), .writing, .verifying, .awaitingReconnect:
                Spacer()
                Button(L10n.tuningCancel, role: .cancel) { model.send(.cancel) }.keyboardShortcut(.cancelAction)
            case .reading(.manual):
                Spacer()
                Button(L10n.tuningCancel, role: .cancel) { model.send(.cancel) }.keyboardShortcut(.cancelAction)
                Button(L10n.tuningIRanIt) { model.choose(.iRanIt) }
            case .readFailed:
                Button(L10n.tuningRunMyself) { model.choose(.useManual) }
                Spacer()
                Button(L10n.tuningClose) { model.choose(.done) }.keyboardShortcut(.cancelAction)
                Button(L10n.tuningTryAgain) { model.choose(.retry) }.keyboardShortcut(.defaultAction)
            case .review:
                Spacer()
                Button(L10n.tuningClose) { model.choose(.done) }.keyboardShortcut(.cancelAction)
                Button(L10n.tuningReviewChanges) { model.choose(.reviewChanges) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!flow.writable || flow.selectedChanges.isEmpty)
            case .confirm:
                Button(L10n.tuningBack) { model.choose(.back) }
                Spacer()
                Button(L10n.tuningCancel, role: .cancel) { model.send(.cancel) }.keyboardShortcut(.cancelAction)
                Button(L10n.tuningApply) { model.choose(.confirm(force: false)) }.keyboardShortcut(.defaultAction)
            case .waitingForConsent(let path, let line):
                if path == .automatic, line == nil {
                    Button(L10n.tuningRunMyself) { model.choose(.useManual) }
                }
                Spacer()
                Button(L10n.tuningCancel, role: .cancel) { model.send(.cancel) }.keyboardShortcut(.cancelAction)
                if path == .manual { Button(L10n.tuningIRanIt) { model.choose(.iRanIt) } }
            case .applyNotConfirmed:
                Button(L10n.tuningRunMyself) { model.choose(.useManual) }
                Button(L10n.tuningDirect) { model.choose(.useDirectLines) }
                Spacer()
                Button(L10n.tuningClose) { model.choose(.done) }.keyboardShortcut(.cancelAction)
                Button(L10n.tuningTryAgain) { model.choose(.retry) }.keyboardShortcut(.defaultAction)
            case .result:
                if let r = flow.result, r.outcome == .partiallyApplied {
                    Button(L10n.tuningUndoButton) { model.choose(.undo) }
                }
                Spacer()
                if flow.result?.offersReconnect == true {
                    Button(L10n.tuningLater) { model.choose(.later) }.keyboardShortcut(.cancelAction)
                    Button(L10n.tuningReconnectNow) { model.choose(.reconnectNow) }.keyboardShortcut(.defaultAction)
                } else if flow.result?.hevcConfirmed == false {
                    Button(L10n.tuningDone) { model.choose(.done) }.keyboardShortcut(.cancelAction)
                    Button(L10n.tuningUndoButton) { model.choose(.undo) }.keyboardShortcut(.defaultAction)
                } else {
                    Button(L10n.tuningDone) { model.choose(.done) }.keyboardShortcut(.defaultAction)
                }
            case .undoReview:
                Spacer()
                Button(L10n.tuningCancel, role: .cancel) { model.choose(.done) }.keyboardShortcut(.cancelAction)
                if !flow.conflicts.isEmpty { Button(L10n.tuningUndoForce) { model.choose(.confirm(force: true)) } }
                Button(L10n.tuningUndoButton) { model.choose(.confirm(force: false)) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(flow.plan?.changes.isEmpty ?? true)
            case .finished, .cancelled:
                Spacer()
                Button(L10n.tuningClose) { model.close?() }.keyboardShortcut(.defaultAction)
            }
        }
    }
}

// MARK: - Pieces

private struct Banner: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(color.opacity(0.35)))
    }
}

private struct Progress: View {
    let text: String
    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(text)
        }
        .padding(.vertical, 20)
    }
}

private struct CommandBox: View {
    let text: String
    let copy: (String) -> Void
    @State private var copied = false
    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            ScrollView(.horizontal) {
                Text(text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
            Button(copied ? L10n.tuningCopied : L10n.tuningCopy) {
                copy(text)
                copied = true
            }
            .controlSize(.small)
        }
    }
}

private struct ManualLine: View {
    let intro: String
    let line: HostTuning.RunLine?
    let copy: (String) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(intro).fixedSize(horizontal: false, vertical: true)
            if let line { CommandBox(text: line.text, copy: copy) }
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.tuningReading).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct FactsTable: View {
    let facts: HostTuning.Facts
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.tuningFactsHeading).font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                row(L10n.tuningWindows, facts.windowsLabel.isEmpty ? "?" : facts.windowsLabel)
                row(L10n.tuningGPU, facts.realGPUs.isEmpty ? L10n.tuningNoGPU : facts.realGPUs.map(\.name).joined(separator: ", "))
                row(L10n.tuningEncoder, facts.hardwareEncoderSeen ? (facts.hardwareEncoderName ?? "?") : L10n.tuningEncoderNone)
                row(L10n.tuningCPU, cpuText)
                row(L10n.tuningAccount, facts.adminMember == true ? L10n.tuningAdmin : facts.adminMember == false ? L10n.tuningNotAdmin : "?")
                if facts.hasBattery == true {
                    row(L10n.tuningPower, facts.onBattery == true ? L10n.tuningOnBattery : L10n.tuningOnAC)
                }
                row(L10n.tuningUDPRule, udpRule)
                row(L10n.tuningClassLabel, L10n.tuningClass(HostTuning.classify(facts)))
            }
            .font(.callout)
        }
    }

    private var cpuText: String {
        var parts: [String] = []
        if let c = facts.cpus.first { parts.append(c.name + (facts.totalCores.map { " · \($0)C" } ?? "")) }
        if let m = facts.memoryGiB { parts.append(String(format: "%.0f GB", m)) }
        return parts.isEmpty ? "?" : parts.joined(separator: " · ")
    }

    private var udpRule: String {
        guard let r = facts.firewall.first(where: { $0.name == "RemoteDesktop-UserMode-In-UDP" }), let on = r.enabled else {
            return L10n.tuningRuleUnknown
        }
        return on ? L10n.tuningRuleOn : L10n.tuningRuleOff
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v).textSelection(.enabled)
        }
    }
}

private struct ItemRow: View {
    let rec: HostTuning.Recommendation
    let selected: Bool
    let enabled: Bool
    let toggle: () -> Void

    var body: some View {
        let item = HostTuning.item(rec.item)
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Toggle("", isOn: Binding(get: { selected }, set: { _ in toggle() }))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .disabled(!enabled)
                Text(L10n.tuningItemTitle(rec.item)).font(.body.weight(.medium))
                StateBadge(state: rec.state)
                if item.experimental {
                    Text(L10n.tuningNote(.experimental)).font(.caption2).foregroundStyle(.orange)
                }
                Spacer()
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.tuningItemSummary(rec.item)).font(.callout)
                if case .notApplicable(let why) = rec.state {
                    Text(L10n.tuningNA(why)).font(.caption).foregroundStyle(.secondary)
                }
                ForEach(rec.notes.filter { $0 != .experimental && $0 != .verifyAfterReconnect }, id: \.self) { n in
                    Text(L10n.tuningNote(n)).font(.caption).foregroundStyle(.secondary)
                }
                Text(current).font(.caption.monospaced()).foregroundStyle(.secondary)
                if rec.state.canSelect {
                    Text(L10n.tuningTakesEffect(item.takesEffect)).font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.tuningRisk + ": " + L10n.tuningItemRisk(rec.item)).font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(HostTuning.applyPlan(changes: rec.changes, share: HostTuning.shareName, practice: false)
                                .regCommands.joined(separator: "\n"))
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                            Text(L10n.tuningSources + ": " + item.sources.map(\.title).joined(separator: "; "))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    } label: {
                        Text(L10n.tuningCommands).font(.caption)
                    }
                }
            }
            .padding(.leading, 26)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
    }

    private var current: String {
        rec.current.sorted { $0.key.name < $1.key.name }
            .map { "\($0.key.name) = \(L10n.tuningValueText($0.value))" }
            .joined(separator: ", ")
    }
}

private struct OtherValues: View {
    let facts: HostTuning.Facts
    var body: some View {
        DisclosureGroup(L10n.tuningOtherValues) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                ForEach(HostTuning.displayOnly) { d in
                    GridRow(alignment: .firstTextBaseline) {
                        Text(L10n.tuningValueTitle(d)).font(.callout)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(L10n.tuningValueMeaning(d, facts.value(d.ref))).font(.callout)
                            Text(L10n.tuningValueReason(d)).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(.top, 6)
        }
    }
}

private struct ChangeList: View {
    let changes: [HostTuning.Change]
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            ForEach(Array(changes.enumerated()), id: \.offset) { _, c in
                GridRow {
                    Text(c.item.map(L10n.tuningItemTitle) ?? "–").font(.callout)
                    Text(c.ref.name).font(.caption.monospaced())
                    Text("\(L10n.tuningValueText(c.from)) → \(L10n.tuningValueText(c.to))").font(.caption.monospaced())
                }
            }
        }
    }
}

private struct ItemList: View {
    let title: String
    let items: [HostTuning.ItemID]
    let symbol: String
    let color: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.subheadline.weight(.semibold))
            ForEach(items, id: \.self) { i in
                Label(L10n.tuningItemTitle(i), systemImage: symbol)
                    .foregroundStyle(color)
                    .font(.callout)
            }
        }
    }
}

private struct Conflicts: View {
    let conflicts: [HostTuning.UndoConflict]
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.tuningConflictsHeading).font(.subheadline.weight(.semibold))
            ForEach(conflicts, id: \.self) { c in
                Text(L10n.tuningConflict(c.ref.name, L10n.tuningValueText(c.found), L10n.tuningValueText(c.expected)))
                    .font(.callout)
            }
        }
    }
}
