import Foundation

/// Strings of the session-side host setup runtime (menu entries, the "sending a command" shield,
/// notices). The flow sheet's own text is the optimizer agent's (NaruLibraryUI/HostTuning).
/// Same lookup as ChromeL10n: Localizable.strings by key, then the built-in Korean table, then
/// English.
enum HostSetupL10n {
    private static let missing = "\u{1}naru-missing\u{1}"

    static func tr(_ key: String, _ english: String) -> String {
        let bundled = Bundle.main.localizedString(forKey: key, value: missing, table: nil)
        if bundled != missing { return bundled }
        if ChromeL10n.prefersKorean, let ko = korean[key] { return ko }
        return english
    }

    static var hudAdjusted: String { tr("hostsetup.hud.adjusted", "Naru adjusted") }
    static var panelTitle: String { tr("hostsetup.panel.title", "Remote PC Optimization") }
    static var sending: String { tr("hostsetup.sending", "Sending a command to the remote PC…") }
    static var sendingDetail: String {
        tr("hostsetup.sending.detail", "Don’t type or click until it’s done. Press Esc to stop before it runs.")
    }
    static var pressYes: String {
        tr("hostsetup.pressYes",
           "Windows is asking for permission on the remote screen. Check the command and click “Yes” there — Naru never answers this prompt.")
    }
    static var notConnected: String {
        tr("hostsetup.notConnected", "Connect to the remote PC first; the optimization runs inside the session.")
    }
    static var reconnecting: String { tr("hostsetup.reconnecting", "Reconnecting to apply the new settings…") }
    static var promptStillOpenTitle: String {
        tr("hostsetup.promptOpen.title", "Was the Windows permission prompt answered?")
    }
    static var promptStillOpenText: String {
        tr("hostsetup.promptOpen.text",
           "A command that needed permission was started earlier and Naru has not seen it finish. Naru types nothing while that prompt may still be on the remote screen.")
    }
    static var promptAnswered: String { tr("hostsetup.promptOpen.answered", "It’s Answered — Continue") }
    static var promptManual: String { tr("hostsetup.promptOpen.manual", "I’ll Run the Commands Myself") }
    static var viewUnavailable: String {
        tr("hostsetup.viewUnavailable", "The optimization view is not available in this build.")
    }
    static var diagnosisGeneric: String {
        tr("hostsetup.diagnosis",
           "This session could run better with different settings on the remote PC. See Session ▸ Remote PC Optimization…")
    }
    static func diagnosisNoHEVC(size: String, codec: String) -> String {
        if ChromeL10n.prefersKorean, korean["hostsetup.diagnosis.nohevc"] != nil,
           Bundle.main.localizedString(forKey: "hostsetup.diagnosis.nohevc", value: missing, table: nil) == missing {
            return "이 화면(\(size))에서 원격 PC가 \(codec)(으)로 보내고 있습니다. H.265(HEVC)를 켜면 더 부드러워질 수 있습니다: 세션 ▸ H.265(HEVC) 설정…"
        }
        return tr("hostsetup.diagnosis.nohevc",
                  "At \(size) the remote PC sends \(codec). Turning on H.265 (HEVC) could make it smoother: Session ▸ H.265 (HEVC) Setup…")
    }

    static let korean: [String: String] = [
        "hostsetup.hud.adjusted": "Naru가 조정함",
        "hostsetup.panel.title": "원격 PC 최적화",
        "hostsetup.sending": "원격 PC에 명령을 보내는 중…",
        "hostsetup.sending.detail": "끝날 때까지 입력하거나 클릭하지 마십시오. 실행되기 전에 멈추려면 Esc를 누르십시오.",
        "hostsetup.pressYes": "원격 화면에서 Windows가 권한을 묻고 있습니다. 명령을 확인하고 그 창에서 ‘예’를 누르십시오. Naru는 이 창에 아무것도 입력하지 않습니다.",
        "hostsetup.notConnected": "먼저 원격 PC에 연결하십시오. 최적화는 연결된 세션 안에서 실행됩니다.",
        "hostsetup.reconnecting": "새 설정을 적용하려고 다시 연결하는 중…",
        "hostsetup.promptOpen.title": "Windows 권한 확인 창에 응답했습니까?",
        "hostsetup.promptOpen.text": "앞서 권한이 필요한 명령을 시작했는데 끝났다는 표시를 아직 받지 못했습니다. 그 확인 창이 원격 화면에 남아 있을 수 있는 동안 Naru는 아무것도 입력하지 않습니다.",
        "hostsetup.promptOpen.answered": "응답했습니다 — 계속",
        "hostsetup.promptOpen.manual": "명령을 직접 실행하겠습니다",
        "hostsetup.viewUnavailable": "이 빌드에서는 최적화 화면을 쓸 수 없습니다.",
        "hostsetup.diagnosis": "원격 PC 설정을 바꾸면 이 세션이 더 잘 돌아갈 수 있습니다. 세션 ▸ 원격 PC 최적화…를 확인하십시오.",
        "hostsetup.diagnosis.nohevc": "(built in diagnosisNoHEVC)",
    ]
}
