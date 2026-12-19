// Pure parts of the session chrome (escape UI): the actions and their ⌃⌥⌘ shortcuts, the
// top-edge reveal logic, the link-quality grade and the full-screen recovery rule.
// No AppKit, no engine: unit-tested in build/multimon-tests.

import CoreGraphics
import Foundation
import NaruModel

// MARK: - actions and shortcuts

/// Everything the connection bar, its "…" menu, the app menu and the ⌃⌥⌘ shortcuts can do.
enum ChromeAction: String, CaseIterable, Sendable {
    case toggleFullScreen      // ⌃⌥⌘F  leave full screen (to a window) / enter it
    case minimize              // ⌃⌥⌘M
    case toggleDisplays        // ⌃⌥⌘D  one window ↔ the profile's multi-monitor layout
    case showLibrary           // ⌃⌥⌘L
    case toggleHUD             // ⌃⌥⌘I
    case disconnect            // ⌃⌥⌘W
    case reconnect             // ⌃⌥⌘R
    case releaseKeyboard       // ⌃⌥⌘Esc  stop capturing system shortcuts until the session is clicked
    case sendCtrlAltDel        // menu only
    case toggleNotchArea       // menu only (built-in display)
    case toggleShortcutCapture // menu only
    case togglePin             // bar only
    case hideBar               // menu only: bar position "hidden" (shortcuts only), app-wide
    case remotePCOptimization  // menu only: check / tune the remote PC (HostSetup/)
    case hevcSetup             // menu only: the same flow, HEVC item only

    /// macOS virtual key code of the ⌃⌥⌘ shortcut, if the action has one.
    var keyCode: UInt16? {
        switch self {
        case .toggleFullScreen: return 3     // F
        case .minimize: return 46            // M
        case .toggleDisplays: return 2       // D
        case .showLibrary: return 37         // L
        case .toggleHUD: return 34           // I
        case .disconnect: return 13          // W
        case .reconnect: return 15           // R
        case .releaseKeyboard: return 53     // Escape
        default: return nil
        }
    }

    /// The key as shown in menus (with ⌃⌥⌘ in front).
    var keyLabel: String? {
        switch self {
        case .toggleFullScreen: return "F"
        case .minimize: return "M"
        case .toggleDisplays: return "D"
        case .showLibrary: return "L"
        case .toggleHUD: return "I"
        case .disconnect: return "W"
        case .reconnect: return "R"
        case .releaseKeyboard: return "⎋"
        default: return nil
        }
    }

    /// NSMenuItem.keyEquivalent for the shortcut (used with [.control, .option, .command]).
    var keyEquivalent: String? {
        switch self {
        case .releaseKeyboard: return "\u{1B}"
        default: return keyLabel?.lowercased()
        }
    }

    /// The action for a ⌃⌥⌘ + key press, if any. Called on the main thread from
    /// performKeyEquivalent, before anything reaches the engine.
    static func forShortcut(keyCode: UInt16) -> ChromeAction? {
        allCases.first { $0.keyCode == keyCode }
    }

    /// Key codes that must be in KeyboardTables.escapeHatchKeys (local, never sent).
    static var escapeHatchKeyCodes: Set<UInt16> { Set(allCases.compactMap(\.keyCode)) }
}

extension ChromeAction {
    /// The bar's buttons, left to right (toggleDisplays only with a multi-monitor profile).
    static let barButtons: [ChromeAction] = [.toggleFullScreen, .minimize, .toggleDisplays, .showLibrary,
                                             .toggleHUD, .disconnect]
    /// The bar's "…" menu, in sections. The title-bar "⋯" menu of a windowed session is
    /// `barButtons` followed by these sections: one list, so both menus always agree.
    static let moreMenuSections: [[ChromeAction]] = [
        [.reconnect, .sendCtrlAltDel],
        [.toggleNotchArea, .toggleShortcutCapture, .releaseKeyboard],
        [.remotePCOptimization, .hevcSetup],
        [.hideBar],
    ]
    /// Shown with a check mark (state lives in ConnectionBarModel / ChromePreferences).
    var isToggle: Bool { self == .toggleNotchArea || self == .toggleShortcutCapture }
}

/// ⌃⌥⌘ combinations macOS itself uses (System Settings ▸ Keyboard ▸ Shortcuts, Accessibility):
/// the chrome must not take these. Checked by the tests against ChromeAction.
enum SystemControlOptionCommandShortcuts {
    /// ⌃⌥⌘8 invert colours (older systems), ⌃⌥⌘, / . contrast, ⌃⌥⌘T show/hide toolbar in
    /// some apps is app-level only. Key codes: 8 = 28, comma = 43, period = 47.
    static let keyCodes: Set<UInt16> = [28, 43, 47]
}

// MARK: - top-edge reveal

/// When the connection bar of a full-screen session appears and disappears.
///
/// Reveal: the pointer rests against the top edge of the display, inside a centred span, for
/// `dwell` seconds — or pushes upwards against the edge by `pushDistance` points (a deliberate
/// "shove"). Why these numbers:
///  - The top edge of a maximised remote window is the busiest target on the remote screen
///    (title bar, browser tabs, close/minimise at the top right). Users throw the pointer up and
///    click within ~0.2–0.35 s; a 0.45 s dwell stays out of that, while a real "I want the bar"
///    gesture (pointer parked at the edge) reveals it in under half a second.
///  - Only the centre 40 % of the width (320…720 pt) counts: the corners hold Windows' caption
///    buttons and the start of tab strips; the mstsc bar also sits in the centre.
///  - The edge band is 2 pt: the pointer can only be there when it is pressed against the edge.
/// Hide: the pointer has been away from the bar (beyond `hideMargin`) for `hideDelay` seconds,
/// unless pinned or a menu of the bar is open.
struct EdgeRevealConfig: Equatable, Sendable {
    var edgeBand: CGFloat = 2
    var spanFraction: CGFloat = 0.4
    var minSpan: CGFloat = 320
    var maxSpan: CGFloat = 720
    var dwell: TimeInterval = 0.45
    var pushDistance: CGFloat = 24
    var hideDelay: TimeInterval = 0.8
    var hideMargin: CGFloat = 24
}

struct EdgeRevealDetector: Sendable {
    enum Change: Equatable, Sendable { case reveal, hide }

    var config = EdgeRevealConfig()
    private(set) var revealed = false
    var pinned = false
    private var dwellStart: TimeInterval?
    private var pushed: CGFloat = 0
    private var awaySince: TimeInterval?

    init(config: EdgeRevealConfig = .init()) { self.config = config }

    /// The hot zone of a display (Cocoa global coordinates: y up, top edge = maxY).
    static func hotZone(screenFrame f: CGRect, config c: EdgeRevealConfig = .init()) -> CGRect {
        let span = min(c.maxSpan, max(c.minSpan, f.width * c.spanFraction))
        return CGRect(x: f.midX - span / 2, y: f.maxY - c.edgeBand, width: span, height: c.edgeBand)
    }

    /// Feed one pointer sample.
    /// - Parameters:
    ///   - pointer: Cocoa global coordinates.
    ///   - screenFrame: the display the pointer is on (its full frame: the edge the pointer
    ///     is pressed against, also on a notched panel).
    ///   - upwardDelta: how far the pointer tried to move up since the last sample (from mouse
    ///     events' deltaY; 0 when unknown, e.g. polled samples).
    ///   - overBar: the pointer is over the bar (plus `hideMargin`).
    ///   - holdOpen: a bar menu is open, or the session is not connected (bar stays).
    mutating func update(time: TimeInterval, pointer: CGPoint, screenFrame: CGRect, upwardDelta: CGFloat = 0,
                         overBar: Bool, holdOpen: Bool = false) -> Change? {
        if revealed {
            if pinned || holdOpen || overBar {
                awaySince = nil
                return nil
            }
            if awaySince == nil { awaySince = time }
            if time - awaySince! >= config.hideDelay {
                revealed = false
                awaySince = nil
                resetGesture()
                return .hide
            }
            return nil
        }
        let zone = Self.hotZone(screenFrame: screenFrame, config: config)
        // the pointer is clamped at the top edge: maxY (or maxY - 1 on some systems)
        let inZone = pointer.x >= zone.minX && pointer.x <= zone.maxX && pointer.y >= zone.minY - 0.5
        guard inZone else {
            resetGesture()
            return nil
        }
        if dwellStart == nil { dwellStart = time }
        pushed += max(0, upwardDelta)
        if time - dwellStart! >= config.dwell || pushed >= config.pushDistance {
            revealed = true
            awaySince = nil
            resetGesture()
            return .reveal
        }
        return nil
    }

    /// Show now (shortcut, connection trouble, first full screen).
    mutating func forceReveal() -> Change? {
        guard !revealed else { return nil }
        revealed = true
        awaySince = nil
        resetGesture()
        return .reveal
    }

    mutating func forceHide() -> Change? {
        guard revealed else { return nil }
        revealed = false
        awaySince = nil
        resetGesture()
        return .hide
    }

    private mutating func resetGesture() {
        dwellStart = nil
        pushed = 0
    }
}

// MARK: - link quality

enum LinkGrade: String, Sendable {
    case good, fair, poor, unknown

    /// Same thresholds as adaptive Retina: both use NaruModel.LinkPolicy.
    static func grade(rttMs: Int?, bandwidthKbps: Int?, fps: Double?, decodeMs: Double?) -> LinkGrade {
        guard rttMs != nil || bandwidthKbps != nil || fps != nil else { return .unknown }
        switch LinkPolicy.grade(rttMs: rttMs ?? 0, bandwidthKbps: bandwidthKbps ?? 0, fps: fps ?? 0, decodeMs: decodeMs ?? 0) {
        case .good: return .good
        case .fair: return .fair
        case .poor: return .poor
        }
    }
}

// MARK: - full-screen recovery

enum FullScreenRecovery {
    enum Decision: Equatable, Sendable {
        case stay
        /// The display is gone: leave full screen and put the window, windowed, on this display.
        case leaveFullScreen(onDisplay: UInt32)
        /// No display at all (lid closed, nothing attached): keep state, wait.
        case wait
    }

    /// - Parameters:
    ///   - windowDisplayUUID: the display the full-screen window was made for.
    ///   - connected: the displays now (uuid, id, isMain).
    static func decide(windowDisplayUUID: String, connected: [(uuid: String, id: UInt32, isMain: Bool)]) -> Decision {
        if connected.contains(where: { $0.uuid == windowDisplayUUID }) { return .stay }
        guard let target = connected.first(where: \.isMain) ?? connected.first else { return .wait }
        return .leaveFullScreen(onDisplay: target.id)
    }
}
