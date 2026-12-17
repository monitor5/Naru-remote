import Foundation

/// Strings of the session chrome (connection bar, hint, shortcut list), English + Korean.
/// Lookup: the app bundle's Localizable.strings by key, then the built-in Korean table when
/// Korean is preferred, then English (same scheme as the library UI's L10n).
enum ChromeL10n {
    private static let missing = "\u{1}naru-missing\u{1}"

    /// Overridable for screenshots/tests.
    nonisolated(unsafe) static var prefersKoreanOverride: Bool?

    static var prefersKorean: Bool {
        prefersKoreanOverride
            ?? (Bundle.preferredLocalizations(from: ["en", "ko"], forPreferences: Locale.preferredLanguages).first == "ko")
    }

    static func tr(_ key: String, _ english: String) -> String {
        let bundled = Bundle.main.localizedString(forKey: key, value: missing, table: nil)
        if bundled != missing { return bundled }
        if prefersKorean, let ko = korean[key] { return ko }
        return english
    }

    // connection bar
    static var leaveFullScreen: String { tr("chrome.leaveFullScreen", "Leave Full Screen") }
    static var enterFullScreen: String { tr("chrome.enterFullScreen", "Enter Full Screen") }
    static var minimize: String { tr("chrome.minimize", "Minimize") }
    static var displays: String { tr("chrome.displays", "Switch Displays") }
    static var useAllDisplays: String { tr("chrome.useAllDisplays", "Use Monitor Layout") }
    static var useOneWindow: String { tr("chrome.useOneWindow", "Use One Window") }
    static var library: String { tr("chrome.library", "Show Library") }
    static var hud: String { tr("chrome.hud", "Connection Info") }
    static var disconnect: String { tr("chrome.disconnect", "Disconnect") }
    static var more: String { tr("chrome.more", "More") }
    static var reconnect: String { tr("chrome.reconnect", "Reconnect") }
    static var ctrlAltDel: String { tr("chrome.ctrlAltDel", "Send Ctrl+Alt+Del") }
    static var notchArea: String { tr("chrome.notchArea", "Use the Area Beside the Camera") }
    static var captureShortcuts: String { tr("chrome.captureShortcuts", "Send ⌘Tab and Other Mac Shortcuts to the Session") }
    static var releaseKeyboard: String { tr("chrome.releaseKeyboard", "Release Keyboard to the Mac") }
    static var pin: String { tr("chrome.pin", "Keep Bar Visible") }
    static var unpin: String { tr("chrome.unpin", "Hide Bar Automatically") }
    static var barHidden: String { tr("chrome.barHidden", "Hide Connection Bar (Shortcuts Only)") }
    static var remotePCOptimization: String { tr("chrome.remotePCOptimization", "Remote PC Optimization…") }
    static var hevcSetup: String { tr("chrome.hevcSetup", "H.265 (HEVC) Setup…") }
    static var shortcutsTitle: String { tr("chrome.shortcuts", "Session Shortcuts") }

    // quality
    static var qualityGood: String { tr("chrome.quality.good", "Good connection") }
    static var qualityFair: String { tr("chrome.quality.fair", "Fair connection") }
    static var qualityPoor: String { tr("chrome.quality.poor", "Poor connection") }
    static var qualityUnknown: String { tr("chrome.quality.unknown", "Connection quality not known yet") }
    static func qualityDetail(rtt: Int, kbps: Int) -> String {
        if prefersKorean { return "왕복 \(rtt) ms · \(kbps / 1000) Mbit/s" }
        return "\(rtt) ms round trip · \(kbps / 1000) Mbit/s"
    }

    // hint
    static var hint: String {
        tr("chrome.hint", "To leave full screen, push the pointer against the top edge or press ⌃⌥⌘F.")
    }
    static var hintDismiss: String { tr("chrome.hint.dismiss", "Don’t Show Again") }

    // states shown in the bar
    static var stateConnecting: String { tr("chrome.state.connecting", "Connecting…") }
    static var stateReconnecting: String { tr("chrome.state.reconnecting", "Reconnecting…") }
    static var stateDisconnected: String { tr("chrome.state.disconnected", "Disconnected") }

    static func title(_ action: ChromeAction, fullScreen: Bool = true, multi: Bool = false) -> String {
        switch action {
        case .toggleFullScreen: return fullScreen ? leaveFullScreen : enterFullScreen
        case .minimize: return minimize
        case .toggleDisplays: return multi ? useOneWindow : useAllDisplays
        case .showLibrary: return library
        case .toggleHUD: return hud
        case .disconnect: return disconnect
        case .reconnect: return reconnect
        case .releaseKeyboard: return releaseKeyboard
        case .sendCtrlAltDel: return ctrlAltDel
        case .toggleNotchArea: return notchArea
        case .toggleShortcutCapture: return captureShortcuts
        case .togglePin: return pin
        case .hideBar: return barHidden
        case .remotePCOptimization: return remotePCOptimization
        case .hevcSetup: return hevcSetup
        }
    }

    static let korean: [String: String] = [
        "chrome.leaveFullScreen": "전체 화면 나가기",
        "chrome.enterFullScreen": "전체 화면",
        "chrome.minimize": "최소화",
        "chrome.displays": "디스플레이 전환",
        "chrome.useAllDisplays": "모니터 배치 사용",
        "chrome.useOneWindow": "창 하나 사용",
        "chrome.library": "보관함 보기",
        "chrome.hud": "연결 정보",
        "chrome.disconnect": "연결 끊기",
        "chrome.more": "더 보기",
        "chrome.reconnect": "다시 연결",
        "chrome.ctrlAltDel": "Ctrl+Alt+Del 보내기",
        "chrome.notchArea": "카메라 옆 영역 사용",
        "chrome.captureShortcuts": "⌘Tab 등 Mac 단축키를 세션으로 보내기",
        "chrome.releaseKeyboard": "키보드를 Mac으로 돌려주기",
        "chrome.pin": "막대 항상 표시",
        "chrome.unpin": "막대 자동으로 숨기기",
        "chrome.barHidden": "연결 막대 숨기기(단축키만 사용)",
        "chrome.shortcuts": "세션 단축키",
        "chrome.remotePCOptimization": "원격 PC 최적화…",
        "chrome.hevcSetup": "H.265(HEVC) 설정…",
        "chrome.quality.good": "연결 상태 좋음",
        "chrome.quality.fair": "연결 상태 보통",
        "chrome.quality.poor": "연결 상태 나쁨",
        "chrome.quality.unknown": "아직 연결 상태를 알 수 없음",
        "chrome.hint": "전체 화면에서 나가려면 포인터를 화면 위쪽 끝으로 밀거나 ⌃⌥⌘F를 누르십시오.",
        "chrome.hint.dismiss": "다시 보지 않기",
        "chrome.state.connecting": "연결 중…",
        "chrome.state.reconnecting": "다시 연결 중…",
        "chrome.state.disconnected": "연결 끊김",
    ]
}

/// App-wide chrome preferences (a habit of the user, not a property of a server).
@MainActor
final class ChromePreferences {
    enum BarPosition: String { case top, hidden }

    static let shared = ChromePreferences()
    private let defaults: UserDefaults
    static let barKey = "NaruConnectionBarPosition"
    static let pinKey = "NaruConnectionBarPinned"
    static let hintCountKey = "NaruFullScreenHintCount"
    static let hintOffKey = "NaruFullScreenHintOff"
    /// The hint is shown the first `hintLimit` times a session enters full screen.
    static let hintLimit = 3

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var barPosition: BarPosition {
        get { defaults.string(forKey: Self.barKey).flatMap(BarPosition.init(rawValue:)) ?? .top }
        set { defaults.set(newValue.rawValue, forKey: Self.barKey) }
    }
    var pinned: Bool {
        get { defaults.bool(forKey: Self.pinKey) }
        set { defaults.set(newValue, forKey: Self.pinKey) }
    }
    /// Consumes one hint showing; false once shown `hintLimit` times or switched off.
    func takeHint() -> Bool {
        guard !defaults.bool(forKey: Self.hintOffKey) else { return false }
        let n = defaults.integer(forKey: Self.hintCountKey)
        guard n < Self.hintLimit else { return false }
        defaults.set(n + 1, forKey: Self.hintCountKey)
        return true
    }
    func suppressHint() { defaults.set(true, forKey: Self.hintOffKey) }
}
