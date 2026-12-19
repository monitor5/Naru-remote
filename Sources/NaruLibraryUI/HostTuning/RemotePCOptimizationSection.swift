import NaruCore
import NaruHostTuning
import SwiftUI

/// "Remote PC Optimization" in the profile editor's Performance tab (design-rdp-optimizer §2).
/// The buttons work only while a session to this profile is connected (they call the session layer
/// through `SessionHub.shared.hostTuning`); the rest are this profile's Naru-side settings.
struct RemotePCOptimizationSection: View {
    @Binding var profile: ConnectionProfile
    var store: HostTuningStore = .shared
    @ObservedObject private var hub = SessionHub.shared
    /// For previews/screenshots: pretend a session is connected.
    var connectedOverride: Bool?

    private var hostKey: String { HostTuning.hostKey(host: profile.host, port: profile.port) }

    private var connected: Bool {
        if let connectedOverride { return connectedOverride }
        guard let runner = hub.hostTuning else { return false }
        return runner.isConnected(profileID: profile.id)
    }

    var body: some View {
        let file = profile.host.isEmpty ? HostTuningStore.HostFile(hostKey: "") : store.load(hostKey: hostKey)
        Section(L10n.tuningSection) {
            status(file)
            HStack(spacing: 8) {
                Button(L10n.tuningCheckNow) { start(.check) }
                Button(L10n.tuningApplyRecommended) { start(.applyRecommended) }
                Button(L10n.tuningUndo) { start(.undo) }
                    .disabled(file.activeRecords.isEmpty)
            }
            .disabled(!connected)
            HStack(alignment: .firstTextBaseline) {
                Button(L10n.tuningHEVCSetup) { start(.hevc) }
                    .disabled(!connected)
                Spacer()
            }
            Caption(L10n.tuningHEVCSetupCaption)
            if !connected { Caption(L10n.tuningNeedsSession) }

            Picker(L10n.tuningGoal, selection: $profile.optimization.goal) {
                ForEach(OptimizationGoal.allCases, id: \.self) { g in
                    Text(L10n.tuningGoalTitle(g)).tag(g)
                }
            }
            Caption(L10n.tuningGoalCaption(profile.optimization.goal))
            if profile.optimization.goal != .custom {
                HStack {
                    Button(L10n.tuningUsePreset) { usePreset(file) }
                    Spacer()
                }
                Caption(L10n.tuningUsePresetCaption)
            }
            Toggle(isOn: $profile.optimization.notifyOnConnect) {
                Text(L10n.tuningNotify)
                Text(L10n.tuningNotifyCaption)
            }
            Toggle(isOn: $profile.optimization.autoAdjust) {
                Text(L10n.tuningAutoAdjust)
                Text(L10n.tuningAutoAdjustCaption)
            }
            Toggle(isOn: $profile.performance.udpTransport) {
                Text(L10n.tuningUDP)
                Text(L10n.tuningUDPCaption)
            }
        }
    }

    @ViewBuilder private func status(_ file: HostTuningStore.HostFile) -> some View {
        if let facts = file.facts {
            let date = file.factsDate.map { $0.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(L10n.locale)) } ?? "?"
            let gpu = facts.realGPUs.first?.name ?? L10n.tuningNoGPU
            Text(L10n.tuningLastCheck(date, gpu, facts.windowsLabel))
                .font(.callout)
            let recs = HostTuning.recommendations(facts: facts, observation: file.observation, goal: profile.optimization.goal,
                                                  records: file.records)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 3) {
                ForEach(recs) { r in
                    GridRow {
                        Text(L10n.tuningItemTitle(r.item))
                        StateBadge(state: r.state)
                    }
                }
            }
            .font(.callout)
        } else {
            Text(L10n.tuningNotChecked).foregroundStyle(.secondary)
        }
    }

    private func start(_ kind: HostTuning.FlowKind) {
        SessionHub.shared.hostTuning?.start(kind: kind, profileID: profile.id)
    }

    private func usePreset(_ file: HostTuningStore.HostFile) {
        let ctx = NaruOptimizer.Context(hostSendsHEVC: HostCodecMemory.shared.sendsHEVC(host: profile.host, port: profile.port),
                                        hostClass: file.facts.map(HostTuning.hardwareClass),
                                        observation: file.observation)
        let e = NaruOptimizer.preset(profile.optimization.goal, base: profile, context: ctx)
        profile = NaruOptimizer.applying(e, to: profile)
    }
}

/// Coloured state label used in the section and the sheet.
struct StateBadge: View {
    let state: HostTuning.ItemState

    var body: some View {
        Text(L10n.tuningState(state))
            .font(.caption.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    private var color: Color {
        switch state {
        case .applied: return .green
        case .recommended: return .accentColor
        case .optional: return .secondary
        case .notApplicable, .blocked: return .secondary
        case .pendingRestart: return .orange
        }
    }
}
