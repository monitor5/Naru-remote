import Foundation
import NaruCore
import NaruHostTuning

// Strings of the remote PC optimizer (settings section and flow sheet). English here, Korean in
// `HostTuningKorean.table` (consulted by `L10n.tr` after `KoreanStrings.table`).
// Catalog texts: key from `HostTuning.Item.titleKey` etc., English from the catalog itself.

extension L10n {
    typealias HT = HostTuning

    // MARK: Section
    static var tuningSection: String { tr("tuning.section", "Remote PC Optimization") }
    static var tuningNotChecked: String { tr("tuning.notChecked", "This PC has not been checked yet.") }
    static func tuningLastCheck(_ date: String, _ gpu: String, _ windows: String) -> String {
        tr("tuning.lastCheck", "Last check %1$@ · %2$@ · %3$@", date, gpu, windows)
    }
    static var tuningNoGPU: String { tr("tuning.noGPU", "No graphics card") }
    static var tuningCheckNow: String { tr("tuning.checkNow", "Check Now…") }
    static var tuningApplyRecommended: String { tr("tuning.applyRecommended", "Apply Recommended…") }
    static var tuningUndo: String { tr("tuning.undo", "Undo Naru's Changes…") }
    static var tuningHEVCSetup: String { tr("tuning.hevcSetup", "H.265 (HEVC) Setup…") }
    static var tuningHEVCSetupCaption: String {
        tr("tuning.hevcSetup.caption", "Lets this PC send H.265: a hardware video codec even above 4096×2304. Experimental; checked after reconnecting, undo offered if it does not work.")
    }
    static var tuningNeedsSession: String {
        tr("tuning.needsSession", "Connect to this PC first: checking and applying run inside the session (Session menu ▸ Remote PC Optimization…). Nothing on the remote PC changes until you confirm each change, and Windows asks you for permission.")
    }
    static var tuningGoal: String { tr("tuning.goal", "Optimize for") }
    static func tuningGoalTitle(_ g: OptimizationGoal) -> String {
        switch g {
        case .smooth: return tr("tuning.goal.smooth", "Smoothness")
        case .balanced: return tr("tuning.goal.balanced", "Balanced")
        case .sharp: return tr("tuning.goal.sharp", "Sharp text")
        case .lowSpec: return tr("tuning.goal.lowSpec", "Low-spec PC")
        case .custom: return tr("tuning.goal.custom", "My settings")
        }
    }
    static func tuningGoalCaption(_ g: OptimizationGoal) -> String {
        switch g {
        case .smooth: return tr("tuning.goal.smooth.caption", "Bad links: H.264 (HEVC on large screens), no wallpaper or animations, frame interpolation.")
        case .balanced: return tr("tuning.goal.balanced.caption", "H.264 4:4:4 up to 4096×2304, HEVC above when the PC sends it. Follows the PC: a weak PC or a bad link switches to Low-spec / Smoothness.")
        case .sharp: return tr("tuning.goal.sharp.caption", "Good links, documents: H.264 4:4:4, every visual effect, native resolution.")
        case .lowSpec: return tr("tuning.goal.lowSpec.caption", "Weak remote PC: H.264, visual effects off, frame interpolation.")
        case .custom: return tr("tuning.goal.custom.caption", "The settings above are used exactly as set.")
        }
    }
    static var tuningNotify: String { tr("tuning.notify", "When connecting, tell me if something could run better") }
    static var tuningNotifyCaption: String {
        tr("tuning.notify.caption", "Uses the session's statistics only; nothing is sent to the remote PC.")
    }
    static var tuningAutoAdjust: String { tr("tuning.autoAdjust", "Adjust Naru's settings for this PC automatically") }
    static var tuningAutoAdjustCaption: String {
        tr("tuning.autoAdjust.caption", "Changes only Naru's side (codec, large-desktop policy, visual effects, interpolation) when connecting; the connection info shows what was adjusted. Never changes the remote PC.")
    }
    static var tuningUsePreset: String { tr("tuning.usePreset", "Use These Settings Above") }
    static var tuningUsePresetCaption: String {
        tr("tuning.usePreset.caption", "Writes the goal's codec and visual effects into the settings above, once.")
    }
    static var tuningUDP: String { tr("tuning.udp", "Allow UDP transport") }
    static var tuningUDPCaption: String {
        tr("tuning.udp.caption", "Smoother on lossy links; falls back to TCP. Off by default for now: if the UDP path dies mid-session the picture can freeze for about 16 s before reconnecting, and servers without UDP connect 3 s slower. Direct connections only, not through a gateway.")
    }

    // MARK: Item states
    static func tuningState(_ s: HT.ItemState) -> String {
        switch s {
        case .applied: return tr("tuning.state.applied", "In use")
        case .recommended: return tr("tuning.state.recommended", "Recommended")
        case .optional: return tr("tuning.state.optional", "Optional")
        case .notApplicable: return tr("tuning.state.notApplicable", "Not applicable")
        case .pendingRestart: return tr("tuning.state.pendingRestart", "After restart")
        case .blocked: return tr("tuning.state.blocked", "Read only")
        }
    }
    static func tuningNA(_ r: HT.NotApplicableReason) -> String {
        switch r {
        case .noGPU: return tr("tuning.na.noGPU", "No graphics card found.")
        case .buildTooOld: return tr("tuning.na.buildTooOld", "Needs Windows 11 24H2 (build 26100) or later.")
        case .lowSpecHost: return tr("tuning.na.lowSpecHost", "This PC is light on CPU or memory; keep them for work.")
        case .unreadable: return tr("tuning.na.unreadable", "The current value could not be read.")
        }
    }
    static func tuningBlock(_ r: HT.BlockReason) -> String {
        switch r {
        case .domainJoined: return tr("tuning.block.domain", "The PC is joined to a domain: its policies belong to the organisation.")
        case .azureADJoined: return tr("tuning.block.aad", "The PC is joined to Microsoft Entra ID (organisation).")
        case .mdmManaged: return tr("tuning.block.mdm", "The PC is managed by an MDM service (e.g. Intune).")
        case .notAdmin: return tr("tuning.block.notAdmin", "This account is not an administrator: Windows would ask for another account's password, which Naru does not handle.")
        case .homeEdition: return tr("tuning.block.home", "Windows Home has no Remote Desktop host settings.")
        }
    }
    static func tuningNote(_ n: HT.Note) -> String {
        switch n {
        case .onBattery: return tr("tuning.note.onBattery", "Running on battery: optional only.")
        case .encoderUnconfirmed: return tr("tuning.note.encoderUnconfirmed", "Hardware encoder not confirmed yet (Windows logs it after the next connection).")
        case .estimate: return tr("tuning.note.estimate", "Estimate for a PC without a graphics card; not measured.")
        case .experimental: return tr("tuning.note.experimental", "Experimental: not documented by Microsoft.")
        case .largeDesktop: return tr("tuning.note.largeDesktop", "Your display is larger than H.264 allows (4096×2304).")
        case .verifyAfterReconnect: return tr("tuning.note.verifyAfterReconnect", "Checked after reconnecting.")
        }
    }
    static func tuningTakesEffect(_ t: HT.TakesEffect) -> String {
        switch t {
        case .newConnection: return tr("tuning.effect.newConnection", "Takes effect on the next connection.")
        case .restart: return tr("tuning.effect.restart", "Takes effect after the remote PC restarts (Naru never restarts it).")
        case .unknown: return tr("tuning.effect.unknown", "May need a restart of the remote PC.")
        }
    }
    static func tuningClass(_ c: HT.HostClass) -> String {
        switch c {
        case .a: return tr("tuning.class.a", "Hardware encoder in use")
        case .b: return tr("tuning.class.b", "Graphics card, encoder not confirmed")
        case .c: return tr("tuning.class.c", "No graphics card, strong CPU")
        case .d: return tr("tuning.class.d", "No graphics card, light CPU or memory")
        case .e: return tr("tuning.class.e", "Managed PC: read only")
        case .f: return tr("tuning.class.f", "Windows Home")
        }
    }

    static func tuningItemTitle(_ id: HT.ItemID) -> String { let i = HT.item(id); return tr(i.titleKey, i.title) }
    static func tuningItemSummary(_ id: HT.ItemID) -> String { let i = HT.item(id); return tr(i.summaryKey, i.summary) }
    static func tuningItemRisk(_ id: HT.ItemID) -> String { let i = HT.item(id); return tr(i.riskKey, i.risk) }
    static func tuningValueTitle(_ d: HT.DisplayValue) -> String { tr(d.titleKey, d.title) }
    static func tuningValueReason(_ d: HT.DisplayValue) -> String { tr(d.reasonKey, d.reason) }
    static func tuningValueMeaning(_ d: HT.DisplayValue, _ v: HT.ValueState?) -> String {
        switch v {
        case .none: return tr("tuning.value.unknown", "Unknown")
        case .some(.absent): return tr(d.absentKey, d.absentMeaning) + " " + tr("tuning.value.notSet", "(not set)")
        case .some(.dword(let n)):
            if let m = d.meanings[n] { return "\(n) – " + tr(d.meaningKey(n), m) }
            return "\(n)"
        case .some(let other): return other.description
        }
    }

    // MARK: Findings
    static func tuningFinding(_ f: HT.Finding) -> String {
        let v = f.values + ["", ""]
        let core: String
        switch f.id {
        case .noHEVCForLargeDesktop: core = tr("tuning.finding.noHEVC", "At %1$@ this session uses %2$@, not a video codec: the remote PC probably does not send H.265 (HEVC).", v[0], v[1])
        case .avc444Off: core = tr("tuning.finding.avc444Off", "The session uses %@: H.264 4:4:4 may be off on the remote PC.", v[0])
        case .fpsCappedAt30: core = tr("tuning.finding.fps30", "Moving pictures stop near %@ fps: the remote PC may be limited to 30 fps.", v[0])
        case .softwareEncoding: core = tr("tuning.finding.softwareEncoding", "Only %@ fps while decoding here is fast: the remote PC may be encoding in software.", v[0])
        case .poorLink: core = tr("tuning.finding.poorLink", "Round trip %1$@ ms, %2$@ reconnects: the network is the limit. “Smoothness” helps.", v[0], v[1])
        case .udpMayHelp: core = tr("tuning.finding.udp", "TCP with %@ ms round trip: UDP transport may be smoother.", v[0])
        case .softwareDecode: core = tr("tuning.finding.softwareDecode", "This Mac decodes %@ in software.", v[0])
        case .hevcActive: core = tr("tuning.finding.hevcActive", "H.265 (HEVC) in use at %@.", v[0])
        }
        let prefix = f.likelihood == .likely ? tr("tuning.likely", "Likely:") : tr("tuning.possible", "Possibly:")
        return f.actionable ? prefix + " " + core : core
    }

    // MARK: Flow sheet
    static var tuningSheetTitle: String { tr("tuning.sheet.title", "Remote PC Optimization") }
    static var tuningSheetTitleHEVC: String { tr("tuning.sheet.titleHEVC", "H.265 (HEVC) Setup") }
    static var tuningSheetTitleUndo: String { tr("tuning.sheet.titleUndo", "Undo Naru's Changes") }
    static var tuningPractice: String { tr("tuning.practice", "Practice mode: everything goes to HKCU\\Software\\NaruSetupTest, no administrator rights needed.") }
    static var tuningExplainHeading: String { tr("tuning.explain.heading", "Naru will read this PC's Remote Desktop settings") }
    static var tuningExplainBody: String {
        tr("tuning.explain.body", "A PowerShell window opens on the remote screen for about 10 seconds. It only reads: Windows version, graphics card and CPU, whether the PC is managed by an organisation, the Remote Desktop policies, and the last Remote Desktop encoder events. The result travels back through a temporary shared folder (Naru-Setup). Nothing is changed and no administrator rights are used.")
    }
    static var tuningExplainInput: String {
        tr("tuning.explain.input", "Naru types one line into the Run dialog (Win+R) of the remote PC. Don't type on the remote PC for a few seconds.")
    }
    static var tuningStart: String { tr("tuning.start", "Start") }
    static var tuningRunMyself: String { tr("tuning.runMyself", "Run It Myself…") }
    static var tuningClose: String { tr("tuning.close", "Close") }
    static var tuningReading: String { tr("tuning.reading", "Reading the remote PC's settings…") }
    static var tuningManualRead: String {
        tr("tuning.manual.read", "On the remote PC: press Win+R, paste this line, press Enter. Naru continues when the result arrives.")
    }
    static var tuningManualWrite: String {
        tr("tuning.manual.write", "On the remote PC: press Win+R, paste this line, press Ctrl+Shift+Enter (runs as administrator), then answer Yes.")
    }
    static var tuningManualWritePlain: String {
        tr("tuning.manual.writePlain", "On the remote PC: press Win+R, paste this line, press Enter.")
    }
    static var tuningManualTerminal: String {
        tr("tuning.manual.terminal", "Or paste these commands into a terminal opened as administrator:")
    }
    static var tuningCopy: String { tr("tuning.copy", "Copy") }
    static var tuningCopied: String { tr("tuning.copied", "Copied") }
    static var tuningIRanIt: String { tr("tuning.iRanIt", "I Ran It") }
    static func tuningReadFailed(_ r: HT.Flow.FailReason) -> String {
        switch r {
        case .timeout: return tr("tuning.readFailed.timeout", "No result arrived. The Run dialog may not have opened, or the shared folder is not visible on the remote PC.")
        case .badResult: return tr("tuning.readFailed.bad", "The result could not be read.")
        case .cannotType: return tr("tuning.readFailed.cannotType", "Naru could not type into the session.")
        }
    }
    static var tuningTryAgain: String { tr("tuning.tryAgain", "Try Again") }
    static var tuningFactsHeading: String { tr("tuning.facts", "This PC") }
    static var tuningWindows: String { tr("tuning.facts.windows", "Windows") }
    static var tuningGPU: String { tr("tuning.facts.gpu", "Graphics") }
    static var tuningEncoder: String { tr("tuning.facts.encoder", "Encoder in use") }
    static var tuningEncoderNone: String { tr("tuning.facts.encoderNone", "Not seen (software or unknown)") }
    static var tuningCPU: String { tr("tuning.facts.cpu", "CPU / memory") }
    static var tuningAccount: String { tr("tuning.facts.account", "Account") }
    static var tuningAdmin: String { tr("tuning.facts.admin", "Administrator (Windows asks for consent)") }
    static var tuningNotAdmin: String { tr("tuning.facts.notAdmin", "Standard user") }
    static var tuningPower: String { tr("tuning.facts.power", "Power") }
    static var tuningOnBattery: String { tr("tuning.facts.onBattery", "On battery") }
    static var tuningOnAC: String { tr("tuning.facts.onAC", "Plugged in") }
    static var tuningUDPRule: String { tr("tuning.facts.udpRule", "Firewall: Remote Desktop UDP") }
    static var tuningRuleOn: String { tr("tuning.facts.ruleOn", "Allowed") }
    static var tuningRuleOff: String { tr("tuning.facts.ruleOff", "Off — UDP is blocked (Naru does not change the firewall)") }
    static var tuningRuleUnknown: String { tr("tuning.facts.ruleUnknown", "Not readable") }
    static var tuningClassLabel: String { tr("tuning.facts.class", "Profile") }
    static var tuningItemsHeading: String { tr("tuning.items", "Settings") }
    static var tuningCommands: String { tr("tuning.commands", "Exact commands") }
    static var tuningCurrent: String { tr("tuning.current", "Now") }
    static var tuningRisk: String { tr("tuning.risk", "Risk") }
    static var tuningSources: String { tr("tuning.sources", "Sources") }
    static var tuningOtherValues: String { tr("tuning.otherValues", "Other settings found (read only)") }
    static var tuningReviewChanges: String { tr("tuning.reviewChanges", "Review Changes…") }
    static var tuningNothingSelected: String { tr("tuning.nothingSelected", "Nothing selected.") }
    static var tuningAllSet: String { tr("tuning.allSet", "Everything recommended for this PC is already in use.") }
    static var tuningBlockedHeading: String { tr("tuning.blocked", "Naru will not change this PC") }
    static var tuningConfirmHeading: String { tr("tuning.confirm.heading", "These changes will be made") }
    static var tuningUndoHow: String {
        tr("tuning.confirm.undo", "Naru saves the current values first. “Undo Naru's Changes” restores them exactly: values that did not exist are deleted again.")
    }
    static var tuningConsentAhead: String {
        tr("tuning.confirm.consent", "Windows will ask for permission on the remote screen. Naru never answers that prompt: you press Yes.")
    }
    static var tuningApply: String { tr("tuning.apply", "Apply") }
    static var tuningBack: String { tr("tuning.back", "Back") }
    static var tuningPressYes: String { tr("tuning.pressYes", "Press “Yes” on the remote screen") }
    static var tuningPressYesBody: String {
        tr("tuning.pressYes.body", "Windows is asking whether to allow the change (User Account Control). Look at the remote screen and choose Yes, or No to cancel. Naru has stopped typing and waits.")
    }
    static var tuningWriting: String { tr("tuning.writing", "Applying…") }
    static var tuningVerifying: String { tr("tuning.verifying", "Checking the result…") }
    static var tuningNotConfirmedHeading: String { tr("tuning.notConfirmed", "Nothing changed on the remote PC") }
    static var tuningNotConfirmedBody: String {
        tr("tuning.notConfirmed.body", "The permission prompt may have been declined, or the command could not reach the shared folder when run as administrator. You can try again, have Naru type the commands directly (one permission prompt per line), or run them yourself.")
    }
    static var tuningDirect: String { tr("tuning.direct", "Type Commands Directly") }
    static func tuningOutcome(_ o: HT.Flow.Result.Outcome) -> String {
        switch o {
        case .checked: return tr("tuning.outcome.checked", "Checked")
        case .applied: return tr("tuning.outcome.applied", "Applied and verified")
        case .partiallyApplied: return tr("tuning.outcome.partial", "Partly applied")
        case .notApplied: return tr("tuning.outcome.notApplied", "Not applied")
        case .undone: return tr("tuning.outcome.undone", "Undone")
        case .partiallyUndone: return tr("tuning.outcome.partiallyUndone", "Partly undone")
        case .nothingToDo: return tr("tuning.outcome.nothing", "Nothing to undo")
        case .readOnly: return tr("tuning.outcome.readOnly", "Read only")
        }
    }
    static var tuningNoEffect: String { tr("tuning.outcome.noEffect", "Written, but Windows did not use it") }
    static var tuningVerifiedItems: String { tr("tuning.verified", "Verified") }
    static var tuningFailedItems: String { tr("tuning.failed", "Not changed") }
    static var tuningRestartNote: String { tr("tuning.restartNote", "These take effect after the remote PC restarts. Naru does not restart it; restart it when convenient.") }
    static var tuningReconnectNote: String { tr("tuning.reconnectNote", "Takes effect on a new connection. Reconnect now to check it?") }
    static var tuningReconnectNow: String { tr("tuning.reconnectNow", "Reconnect Now") }
    static var tuningLater: String { tr("tuning.later", "Later") }
    static var tuningReconnecting: String { tr("tuning.reconnecting", "Reconnecting and checking the codec…") }
    static var tuningHEVCWorks: String { tr("tuning.hevcWorks", "H.265 (HEVC) is in use: graphics 11.x with HEVC frames.") }
    static var tuningHEVCNot: String {
        tr("tuning.hevcNot", "Windows did not switch to H.265: this PC probably has no hardware HEVC encoder. Undo the two values?")
    }
    static var tuningUndoButton: String { tr("tuning.undoButton", "Undo") }
    static var tuningUndoHeading: String { tr("tuning.undo.heading", "These values go back to what they were") }
    static var tuningConflictsHeading: String { tr("tuning.conflicts", "Changed by someone else since — left alone") }
    static func tuningConflict(_ name: String, _ found: String, _ expected: String) -> String {
        tr("tuning.conflict", "%1$@ is now %2$@ (Naru set %3$@).", name, found, expected)
    }
    static var tuningUndoForce: String { tr("tuning.undoForce", "Undo Those Too") }
    static var tuningDone: String { tr("tuning.done", "Done") }
    static var tuningAbsent: String { tr("tuning.absent", "not set") }
    static var tuningCancel: String { tr("tuning.cancel", "Cancel") }

    static func tuningValueText(_ v: HT.ValueState) -> String {
        if case .absent = v { return tuningAbsent }
        return v.description
    }
}
