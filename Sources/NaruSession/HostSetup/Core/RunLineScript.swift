// Host setup runtime (build/handoff/hostsetup-runtime.md), pure part: what is typed into the
// remote Run dialog and in which order. No AppKit, no engine: unit-tested in
// build/hostsetup-tests (the folder is symlinked there as its own module).

import Foundation

/// RDP scancodes the runner uses (set 1; 0x100 = extended / E0 prefix, as naru_send_scancode).
enum HostKeyCode {
    static let leftWin: UInt32 = 0x15B
    static let r: UInt32 = 0x13
    static let enter: UInt32 = 0x1C
    static let leftCtrl: UInt32 = 0x1D
    static let leftShift: UInt32 = 0x2A
    static let escape: UInt32 = 0x01
}

/// One input event as it goes to the engine.
enum InjectionEvent: Equatable, Sendable {
    case key(UInt32, down: Bool)       // → naru_send_scancode
    case unicode(UInt16, down: Bool)   // → naru_send_unicode
}

/// One step of an injection. The runner checks its preconditions before every step.
enum InjectionStep: Equatable, Sendable {
    case send([InjectionEvent])
    case wait(TimeInterval)
    /// The last check: everything before it can still be withdrawn (Escape closes the Run
    /// dialog), everything after it (Enter) runs the line and is sent without interruption.
    case commit
}

/// Timings and limits of the automatic path (design-host-setup.md §2, §6.1; values from the
/// manual run on the real host: 40 ms between key events, 12 ms per character).
struct RunnerConfig: Equatable, Sendable {
    /// After the first frame of the connection was drawn (a Win+R sent 0.6 s after connecting
    /// was lost on the real host; ~3 s worked).
    var minimumSettledTime: TimeInterval = 3.0
    /// After Win+R, for the Run dialog to open and take the focus.
    var runDialogDelay: TimeInterval = 1.5
    var keyGap: TimeInterval = 0.04
    var characterGap: TimeInterval = 0.012
    /// The Run dialog's limit (characters, UTF-16 units).
    var maximumLineLength = 259

    static let standard = RunnerConfig()
}

enum RunLineScript {
    /// Why a line cannot be typed into the Run dialog at all.
    enum LineProblem: Equatable, Sendable {
        case empty
        case tooLong(Int)
        case controlCharacter
    }

    static func check(_ line: String, config: RunnerConfig = .standard) -> LineProblem? {
        if line.isEmpty { return .empty }
        let units = line.utf16.count
        if units > config.maximumLineLength { return .tooLong(units) }
        if line.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) { return .controlCharacter }
        return nil
    }

    /// Win down, R down, R up, Win up.
    static func winR(_ c: RunnerConfig) -> [InjectionStep] {
        [.send([.key(HostKeyCode.leftWin, down: true)]), .wait(c.keyGap),
         .send([.key(HostKeyCode.r, down: true)]), .wait(c.keyGap),
         .send([.key(HostKeyCode.r, down: false)]), .wait(c.keyGap),
         .send([.key(HostKeyCode.leftWin, down: false)])]
    }

    /// Each UTF-16 unit as a down/up pair (a surrogate pair: high↓ high↑ low↓ low↑, as FreeRDP's
    /// own unicode injection and KeyboardTranslator.text do). The Run dialog opens with the
    /// previous command selected, so the first character replaces it.
    static func typing(_ line: String, _ c: RunnerConfig) -> [InjectionStep] {
        var steps: [InjectionStep] = []
        for unit in line.utf16 {
            steps.append(.send([.unicode(unit, down: true), .unicode(unit, down: false)]))
            steps.append(.wait(c.characterGap))
        }
        return steps
    }

    /// Enter, or Ctrl+Shift+Enter (run as administrator: Windows shows the UAC prompt).
    static func enter(elevated: Bool, _ c: RunnerConfig) -> [InjectionStep] {
        if !elevated {
            return [.send([.key(HostKeyCode.enter, down: true)]), .wait(c.keyGap),
                    .send([.key(HostKeyCode.enter, down: false)])]
        }
        return [.send([.key(HostKeyCode.leftCtrl, down: true)]), .wait(c.keyGap),
                .send([.key(HostKeyCode.leftShift, down: true)]), .wait(c.keyGap),
                .send([.key(HostKeyCode.enter, down: true)]), .wait(c.keyGap),
                .send([.key(HostKeyCode.enter, down: false)]), .wait(c.keyGap),
                .send([.key(HostKeyCode.leftShift, down: false)]), .wait(c.keyGap),
                .send([.key(HostKeyCode.leftCtrl, down: false)])]
    }

    /// The whole injection for one line.
    static func steps(line: String, elevated: Bool, config c: RunnerConfig = .standard) -> [InjectionStep] {
        winR(c) + [.wait(c.runDialogDelay)] + typing(line, c) + [.commit] + enter(elevated: elevated, c)
    }

    /// Only the events, in order (tests, logs).
    static func events(_ steps: [InjectionStep]) -> [InjectionEvent] {
        steps.flatMap { step -> [InjectionEvent] in
            if case let .send(e) = step { return e }
            return []
        }
    }

    /// The text a sequence of unicode events spells (tests: what the server received).
    static func typedText(_ events: [InjectionEvent]) -> String {
        let units = events.compactMap { e -> UInt16? in
            if case let .unicode(u, down) = e, down { return u }
            return nil
        }
        return String(decoding: units, as: UTF16.self)
    }
}
