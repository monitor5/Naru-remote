import Foundation
import NaruCore
import XCTest
@testable import NaruSession

// Rebuild of the standalone keyboard test package described in docs/handoff/keyboard.md
// ("Tests (standalone package)"): scenario tests for KeyboardTranslator plus a seeded fuzz that
// replays every action into a wire model. Pure: no NSApplication, no event tap, no input method.
//
// The scenarios use a stub scancode lookup (the PC set-1 values WinPR produces for the Apple
// keycodes used here); `testStubMatchesWinPRLookup` checks the stub against the real
// `naru_scancode_from_mac_keycode`. Fuzz size: FUZZ_SEEDS (default 1000) × FUZZ_EVENTS (default 300).

// MARK: - Helpers

private func down(_ sc: UInt32, repeat r: Bool = false) -> KeyAction { .scancode(sc, down: true, isRepeat: r) }
private func up(_ sc: UInt32) -> KeyAction { .scancode(sc, down: false, isRepeat: false) }
private func tap(_ sc: UInt32) -> [KeyAction] { [down(sc), up(sc)] }

/// PC scancodes (low byte = set 1, 0x100 = E0) for the Mac keys the tests use.
private let stubTable: [UInt16: UInt32] = [
    MacKeyCode.a: 0x1E, MacKeyCode.s: 0x1F, MacKeyCode.d: 0x20, MacKeyCode.f: 0x21, MacKeyCode.h: 0x23,
    MacKeyCode.g: 0x22, MacKeyCode.z: 0x2C, MacKeyCode.x: 0x2D, MacKeyCode.c: 0x2E, MacKeyCode.v: 0x2F,
    MacKeyCode.b: 0x30, MacKeyCode.q: 0x10, MacKeyCode.w: 0x11, MacKeyCode.e: 0x12, MacKeyCode.r: 0x13,
    MacKeyCode.y: 0x15, MacKeyCode.t: 0x14, MacKeyCode.one: 0x02, MacKeyCode.two: 0x03,
    MacKeyCode.five: 0x06, MacKeyCode.zero: 0x0B, MacKeyCode.equal: 0x0D, MacKeyCode.minus: 0x0C,
    MacKeyCode.o: 0x18, MacKeyCode.u: 0x16, MacKeyCode.i: 0x17, MacKeyCode.p: 0x19, MacKeyCode.l: 0x26,
    MacKeyCode.j: 0x24, MacKeyCode.k: 0x25, MacKeyCode.n: 0x31, MacKeyCode.m: 0x32,
    MacKeyCode.comma: 0x33, MacKeyCode.period: 0x34, MacKeyCode.slash: 0x35,
    MacKeyCode.leftBracket: 0x1A, MacKeyCode.rightBracket: 0x1B,
    MacKeyCode.returnKey: 0x1C, MacKeyCode.tab: 0x0F, MacKeyCode.space: 0x39, MacKeyCode.grave: 0x29,
    MacKeyCode.delete: 0x0E, MacKeyCode.escape: 0x01, MacKeyCode.forwardDelete: 0x153,
    MacKeyCode.home: 0x147, MacKeyCode.end: 0x14F, MacKeyCode.pageUp: 0x149, MacKeyCode.pageDown: 0x151,
    MacKeyCode.leftArrow: 0x14B, MacKeyCode.rightArrow: 0x14D, MacKeyCode.downArrow: 0x150,
    MacKeyCode.upArrow: 0x148, MacKeyCode.keypadPlus: 0x4E, MacKeyCode.keypadMinus: 0x4A,
    MacKeyCode.keypadEnter: 0x11C, MacKeyCode.help: 0x152,
]
private let stubLookup: KeyboardTranslator.ScancodeLookup = { stubTable[$0] ?? 0 }

private enum SC {
    static let a: UInt32 = 0x1E, b: UInt32 = 0x30, c: UInt32 = 0x2E, e: UInt32 = 0x12
    static let q: UInt32 = 0x10, backspace: UInt32 = 0x0E
}

extension ModKey {
    var macKeyCode: UInt16 {
        switch self {
        case .lShift: return MacKeyCode.shift
        case .rShift: return MacKeyCode.rightShift
        case .lCtrl: return MacKeyCode.control
        case .rCtrl: return MacKeyCode.rightControl
        case .lAlt: return MacKeyCode.option
        case .rAlt: return MacKeyCode.rightOption
        case .lCmd: return MacKeyCode.command
        case .rCmd: return MacKeyCode.rightCommand
        }
    }
}

private func makeFlags(_ held: Set<ModKey>, caps: Bool = false, deviceBits: Bool = true) -> UInt {
    var f: UInt = 0
    for k in held {
        f |= k.classBit
        if deviceBits { f |= k.deviceBit }
    }
    if caps { f |= ModifierBits.capsLock }
    return f
}

private func settings(_ cmd: KeyboardSettings.CommandKey = .smart,
                      hangul: KeyboardSettings.IMEKeySource = .none,
                      hanja: KeyboardSettings.IMEKeySource = .none,
                      ime: Bool = false) -> KeyboardSettings {
    var s = KeyboardSettings()
    s.commandKey = cmd
    s.hangulKey = hangul
    s.hanjaKey = hanja
    s.useMacInputMethod = ime
    return s
}

/// Replays actions and checks the wire invariants of keyboard.md "Tests".
final class WireModel {
    private(set) var down: Set<UInt32> = []
    private var unicodeDown: Set<UInt16> = []
    private(set) var checks = 0
    private(set) var failures: [String] = []

    private func check(_ ok: Bool, _ msg: @autoclosure () -> String) {
        checks += 1
        if !ok { failures.append(msg()) }
    }

    func expect(_ ok: Bool, _ msg: @autoclosure () -> String) { check(ok, msg()) }

    func apply(_ actions: [KeyAction]) {
        for a in actions {
            switch a {
            case let .scancode(sc, isDown, isRepeat):
                check(sc != 0, "scancode 0")
                // Low byte non-zero, only the extended bit above it (Pause is the one E1 code).
                check(sc & 0xFF != 0 && (sc & ~UInt32(0x1FF) == 0 || sc == KeyboardTranslator.pauseScancode),
                      String(format: "scancode out of range 0x%X", sc))
                if isDown {
                    if down.contains(sc) {
                        check(isRepeat, String(format: "double press 0x%X", sc))
                    } else {
                        check(!isRepeat, String(format: "repeat for key not down 0x%X", sc))
                        down.insert(sc)
                    }
                } else {
                    check(!isRepeat, "up marked repeat")
                    check(down.remove(sc) != nil, String(format: "release of key not down 0x%X", sc))
                }
            case let .unicode(u, isDown):
                if isDown {
                    check(unicodeDown.insert(u).inserted, "unicode double down")
                } else {
                    check(unicodeDown.remove(u) != nil, "unicode up without down")
                }
            }
        }
        check(unicodeDown.isEmpty, "unicode events not balanced within one call")
    }

    func compare(_ t: KeyboardTranslator) {
        check(t.wireDown == down, "wireDown \(t.wireDown.map { String($0, radix: 16) }) != model \(down.map { String($0, radix: 16) })")
    }
}

/// A translator plus the physical keyboard state a view would see.
private final class Rig {
    let t: KeyboardTranslator
    let model = WireModel()
    var held: Set<ModKey> = []
    var caps = false
    private var reported = 0

    init(_ s: KeyboardSettings = settings(), lookup: @escaping KeyboardTranslator.ScancodeLookup = stubLookup) {
        t = KeyboardTranslator(settings: s, scancodeLookup: lookup)
    }

    var flags: UInt { makeFlags(held, caps: caps) }

    @discardableResult
    func run(_ a: [KeyAction], file: StaticString = #filePath, line: UInt = #line) -> [KeyAction] {
        model.apply(a)
        model.compare(t)
        for f in model.failures.dropFirst(reported) { XCTFail(f, file: file, line: line) }
        reported = model.failures.count
        return a
    }

    @discardableResult
    func mod(_ k: ModKey, _ isDown: Bool) -> [KeyAction] {
        if isDown { held.insert(k) } else { held.remove(k) }
        return run(t.flagsChanged(keyCode: k.macKeyCode, modifierFlags: flags))
    }

    @discardableResult
    func key(_ code: UInt16, repeat r: Bool = false) -> [KeyAction] {
        run(t.keyDown(keyCode: code, modifierFlags: flags, isRepeat: r))
    }

    @discardableResult
    func keyUp(_ code: UInt16) -> [KeyAction] {
        run(t.keyUp(keyCode: code, modifierFlags: flags))
    }

    @discardableResult
    func toggleCaps() -> [KeyAction] {
        caps.toggle()
        return run(t.flagsChanged(keyCode: MacKeyCode.capsLock, modifierFlags: flags))
    }

    /// After every scenario: releaseAll leaves nothing down, a second releaseAll returns nothing.
    func finish(file: StaticString = #filePath, line: UInt = #line) {
        run(t.releaseAll(), file: file, line: line)
        XCTAssertTrue(t.wireDown.isEmpty, "releaseAll left keys down", file: file, line: line)
        XCTAssertEqual(t.releaseAll(), [], "second releaseAll not empty", file: file, line: line)
    }
}

// MARK: - Scenarios

final class KeyboardTranslatorTests: XCTestCase {

    // Plain keys and modifiers

    func testPlainKeyDownUp() {
        let r = Rig()
        XCTAssertEqual(r.key(MacKeyCode.a), [down(SC.a)])
        XCTAssertEqual(r.keyUp(MacKeyCode.a), [up(SC.a)])
        r.finish()
    }

    func testModifierMappingLeftAndRight() {
        let r = Rig()
        XCTAssertEqual(r.mod(.lShift, true), [down(RDPScancode.lShift)])
        XCTAssertEqual(r.mod(.rShift, true), [down(RDPScancode.rShift)])
        XCTAssertEqual(r.mod(.lCtrl, true), [down(RDPScancode.lControl)])
        XCTAssertEqual(r.mod(.rCtrl, true), [down(RDPScancode.rControl)])
        XCTAssertEqual(r.mod(.lAlt, true), [down(RDPScancode.lAlt)])
        XCTAssertEqual(r.mod(.rAlt, true), [down(RDPScancode.rAlt)], "right ⌥ is AltGr")
        XCTAssertEqual(r.key(MacKeyCode.a), [down(SC.a)])
        XCTAssertEqual(r.keyUp(MacKeyCode.a), [up(SC.a)])
        XCTAssertEqual(r.mod(.rAlt, false), [up(RDPScancode.rAlt)])
        XCTAssertEqual(r.mod(.lShift, false), [up(RDPScancode.lShift)])
        r.finish()
    }

    func testCommandAsControlAndAsWindows() {
        let c = Rig(settings(.control))
        XCTAssertEqual(c.mod(.lCmd, true), [down(RDPScancode.lControl)])
        XCTAssertEqual(c.mod(.rCmd, true), [down(RDPScancode.rControl)])
        XCTAssertEqual(c.key(MacKeyCode.tab), [down(RDPScancode.tab)], "control mode: ⌘Tab is literal Ctrl+Tab")
        XCTAssertFalse(c.t.isLocalShortcut(keyCode: MacKeyCode.q, modifierFlags: c.flags), "⌘Q is an ordinary key in control mode")
        c.finish()

        let w = Rig(settings(.windows))
        XCTAssertEqual(w.mod(.lCmd, true), [down(RDPScancode.lWin)])
        XCTAssertEqual(w.mod(.rCmd, true), [down(RDPScancode.rWin)])
        XCTAssertEqual(w.key(MacKeyCode.q), [down(SC.q)], "windows mode: Q is an ordinary key")
        w.finish()
    }

    func testOptionIsAlwaysAlt() {
        let r = Rig()
        XCTAssertEqual(r.mod(.lAlt, true), [down(RDPScancode.lAlt)])
        XCTAssertEqual(r.key(MacKeyCode.leftArrow), [down(0x14B)], "⌥← is Alt+← (no word-jump idiom)")
        r.finish()
    }

    // Smart ⌘

    func testSmartCommandCopyIsCtrlC() {
        let r = Rig()
        XCTAssertEqual(r.mod(.lCmd, true), [])
        XCTAssertEqual(r.key(MacKeyCode.c), [down(RDPScancode.lControl), down(SC.c)])
        XCTAssertEqual(r.keyUp(MacKeyCode.c), [up(SC.c)])
        XCTAssertEqual(r.mod(.lCmd, false), [up(RDPScancode.lControl)], "no Win tap after a used ⌘")
        r.finish()
    }

    func testSmartControlSetCoversDocumentedKeys() {
        let ctrlKeys: [UInt16] = [MacKeyCode.a, MacKeyCode.z, MacKeyCode.one, MacKeyCode.zero, MacKeyCode.returnKey,
                                  MacKeyCode.keypadEnter, MacKeyCode.delete, MacKeyCode.forwardDelete,
                                  MacKeyCode.leftBracket, MacKeyCode.rightBracket, MacKeyCode.minus, MacKeyCode.equal,
                                  MacKeyCode.slash, MacKeyCode.comma, MacKeyCode.period, MacKeyCode.keypadPlus,
                                  MacKeyCode.keypadMinus, MacKeyCode.home, MacKeyCode.end, MacKeyCode.pageUp, MacKeyCode.pageDown]
        for k in ctrlKeys {
            let r = Rig()
            r.mod(.lCmd, true)
            XCTAssertEqual(r.key(k), [down(RDPScancode.lControl), down(stubTable[k]!)], "⌘ keyCode \(k) → Ctrl")
            r.keyUp(k)
            r.mod(.lCmd, false)
            r.finish()
        }
        for k in [MacKeyCode.e, MacKeyCode.j] {
            let r = Rig()
            r.mod(.lCmd, true)
            XCTAssertEqual(r.key(k), [down(RDPScancode.lWin), down(stubTable[k]!)], "⌘ keyCode \(k) → Win")
            r.finish()
        }
    }

    func testSmartCommandOtherKeysAreWinKey() {
        let r = Rig()
        r.mod(.lCmd, true)
        XCTAssertEqual(r.key(MacKeyCode.e), [down(RDPScancode.lWin), down(SC.e)])
        XCTAssertEqual(r.keyUp(MacKeyCode.e), [up(SC.e)])
        XCTAssertEqual(r.mod(.lCmd, false), [up(RDPScancode.lWin)])
        r.finish()
    }

    func testSmartChordSwitchesFromCtrlToWin() {
        let r = Rig()
        r.mod(.lCmd, true)
        XCTAssertEqual(r.key(MacKeyCode.c), [down(RDPScancode.lControl), down(SC.c)])
        XCTAssertEqual(r.key(MacKeyCode.e), [up(RDPScancode.lControl), down(RDPScancode.lWin), down(SC.e)])
        XCTAssertEqual(r.mod(.lCmd, false), [up(SC.e), up(SC.c), up(RDPScancode.lWin)],
                       "keys without keyUp are released before the chord modifier")
        r.finish()
    }

    func testCmdQAndCmdMStayLocalInSmartMode() {
        let r = Rig()
        r.mod(.lCmd, true)
        XCTAssertTrue(r.t.isLocalShortcut(keyCode: MacKeyCode.q, modifierFlags: r.flags))
        XCTAssertTrue(r.t.isLocalShortcut(keyCode: MacKeyCode.m, modifierFlags: r.flags))
        XCTAssertEqual(r.key(MacKeyCode.q), [], "⌘Q is never sent")
        XCTAssertEqual(r.mod(.lCmd, false), [], "a local shortcut counts as ⌘ used: no Win tap")
        r.finish()
    }

    /// keyboard.md: "This applies only when ⌘ is held alone (⌘⇧Q is Win+Shift+Q)".
    func testCmdShiftQIsWinShiftQ() {
        let r = Rig()
        XCTAssertEqual(r.mod(.lShift, true), [down(RDPScancode.lShift)])
        r.mod(.lCmd, true)
        XCTAssertFalse(r.t.isLocalShortcut(keyCode: MacKeyCode.q, modifierFlags: r.flags), "not local: the view sends keyDown")
        XCTAssertEqual(r.key(MacKeyCode.q), [down(RDPScancode.lWin), down(SC.q)], "⌘⇧Q → Win+Shift+Q")
        XCTAssertEqual(r.keyUp(MacKeyCode.q), [up(SC.q)])
        r.finish()
    }

    /// The other ⌘-not-alone forms of the local keys reach the host too: ⌘⇧M, ⌘⌥Q.
    func testCmdWithOtherModifiersSendsQAndM() {
        let r = Rig()
        r.mod(.lShift, true)
        r.mod(.lCmd, true)
        XCTAssertFalse(r.t.isLocalShortcut(keyCode: MacKeyCode.m, modifierFlags: r.flags))
        XCTAssertEqual(r.key(MacKeyCode.m), [down(RDPScancode.lWin), down(0x32)], "⌘⇧M → Win+Shift+M")
        r.finish()

        let a = Rig()
        XCTAssertEqual(a.mod(.lAlt, true), [down(RDPScancode.lAlt)])
        a.mod(.lCmd, true)
        XCTAssertFalse(a.t.isLocalShortcut(keyCode: MacKeyCode.q, modifierFlags: a.flags))
        XCTAssertEqual(a.key(MacKeyCode.q), [down(RDPScancode.lWin), down(SC.q)], "⌘⌥Q → Win+Alt+Q")
        a.finish()

        // ⌘ alone again after the others went up: local, nothing sent (as before)
        let b = Rig()
        b.mod(.lShift, true)
        b.mod(.lCmd, true)
        b.mod(.lShift, false)
        XCTAssertTrue(b.t.isLocalShortcut(keyCode: MacKeyCode.q, modifierFlags: b.flags))
        XCTAssertEqual(b.key(MacKeyCode.q), [], "⌘Q (⌘ alone) is never sent")
        b.finish()
    }

    func testEscapeHatchesAreLocalInEveryMode() {
        for mode in KeyboardSettings.CommandKey.allCases {
            let t = KeyboardTranslator(settings: settings(mode), scancodeLookup: stubLookup)
            let f = makeFlags([.lCmd, .lCtrl, .lAlt])
            for k in [MacKeyCode.f, MacKeyCode.w, MacKeyCode.l, MacKeyCode.i, MacKeyCode.r, MacKeyCode.d,
                      MacKeyCode.m, MacKeyCode.escape] {
                XCTAssertTrue(t.isLocalShortcut(keyCode: k, modifierFlags: f), "⌃⌥⌘ \(k) in \(mode)")
            }
            XCTAssertFalse(t.isLocalShortcut(keyCode: MacKeyCode.a, modifierFlags: f))
            XCTAssertFalse(t.isLocalShortcut(keyCode: MacKeyCode.f, modifierFlags: makeFlags([.lCmd, .lCtrl])))
        }
    }

    func testBareCommandTapIsWinTap() {
        let r = Rig()
        XCTAssertEqual(r.mod(.lCmd, true), [])
        XCTAssertEqual(r.mod(.lCmd, false), tap(RDPScancode.lWin))
        // Right ⌘ too.
        r.mod(.rCmd, true)
        XCTAssertEqual(r.mod(.rCmd, false), tap(RDPScancode.lWin))
        r.finish()
    }

    func testCommandTapCancelledByOtherActivity() {
        // Another modifier during the hold.
        let r = Rig()
        r.mod(.lCmd, true)
        r.mod(.lShift, true)
        r.mod(.lShift, false)
        XCTAssertEqual(r.mod(.lCmd, false), [])
        // ⌘ pressed while another modifier is held.
        r.mod(.lAlt, true)
        r.mod(.lCmd, true)
        r.mod(.lAlt, false)
        XCTAssertEqual(r.mod(.lCmd, false), [])
        // Caps Lock during the hold.
        r.mod(.lCmd, true)
        r.toggleCaps()
        XCTAssertEqual(r.mod(.lCmd, false), [])
        r.finish()
    }

    func testCommandHeldAtFocusInNeverTaps() {
        let r = Rig()
        r.held = [.lCmd]
        r.t.syncModifiers(modifierFlags: r.flags)
        XCTAssertEqual(r.mod(.lCmd, false), [], "⌘Tab-ing back in must not open Start")
        r.finish()
    }

    func testCommandClickBecomesCtrlClick() {
        let r = Rig()
        XCTAssertEqual(r.run(r.t.noteNonKeyActivity()), [], "no ⌘: nothing")
        r.mod(.lCmd, true)
        XCTAssertEqual(r.run(r.t.noteNonKeyActivity()), [down(RDPScancode.lControl)])
        XCTAssertEqual(r.run(r.t.noteNonKeyActivity()), [], "already Ctrl")
        XCTAssertEqual(r.mod(.lCmd, false), [up(RDPScancode.lControl)], "click cancelled the Win tap")
        r.finish()
    }

    func testNavigationIdioms() {
        func check(_ key: UInt16, _ expected: [KeyAction], shift: Bool = false, line: UInt = #line) {
            let r = Rig()
            if shift { XCTAssertEqual(r.mod(.lShift, true), [down(RDPScancode.lShift)], line: line) }
            r.mod(.lCmd, true)
            XCTAssertEqual(r.key(key), expected, line: line)
            r.finish()
        }
        check(MacKeyCode.leftArrow, [down(RDPScancode.home)])
        check(MacKeyCode.rightArrow, [down(RDPScancode.end)])
        check(MacKeyCode.upArrow, [down(RDPScancode.lControl), down(RDPScancode.home)])
        check(MacKeyCode.downArrow, [down(RDPScancode.lControl), down(RDPScancode.end)])
        check(MacKeyCode.delete, [down(RDPScancode.lControl), down(SC.backspace)])   // ⌘⌫ = Ctrl+Backspace
        check(MacKeyCode.rightArrow, [down(RDPScancode.end)], shift: true)   // ⌘⇧→ = Shift+End
    }

    func testCommandArrowReleasesSyntheticCtrlFirst() {
        let r = Rig()
        r.mod(.lCmd, true)
        r.key(MacKeyCode.c)
        r.keyUp(MacKeyCode.c)
        XCTAssertEqual(r.key(MacKeyCode.leftArrow), [up(RDPScancode.lControl), down(RDPScancode.home)])
        r.finish()
    }

    func testCommandTabIsAltTabWithAltHeldUntilCommandUp() {
        let r = Rig()
        r.mod(.lCmd, true)
        XCTAssertEqual(r.key(MacKeyCode.tab), [down(RDPScancode.lAlt), down(RDPScancode.tab)])
        XCTAssertEqual(r.key(MacKeyCode.tab, repeat: true), [down(RDPScancode.tab, repeat: true)])
        XCTAssertEqual(r.keyUp(MacKeyCode.tab), [up(RDPScancode.tab)])
        XCTAssertEqual(r.key(MacKeyCode.tab), [down(RDPScancode.tab)], "Alt stays held")
        r.keyUp(MacKeyCode.tab)
        XCTAssertEqual(r.mod(.lShift, true), [down(RDPScancode.lShift)])
        XCTAssertEqual(r.key(MacKeyCode.tab), [down(RDPScancode.tab)], "⌘⇧Tab = Alt+Shift+Tab")
        r.keyUp(MacKeyCode.tab)
        r.mod(.lShift, false)
        XCTAssertEqual(r.mod(.lCmd, false), [up(RDPScancode.lAlt)])
        r.finish()
    }

    func testCommandGraveIsAltEscAndCommandSpaceIsWinTap() {
        let r = Rig()
        r.mod(.lCmd, true)
        XCTAssertEqual(r.key(MacKeyCode.grave), [down(RDPScancode.lAlt), down(RDPScancode.escape)])
        r.keyUp(MacKeyCode.grave)
        XCTAssertEqual(r.mod(.lCmd, false), [up(RDPScancode.lAlt)])

        r.mod(.lCmd, true)
        XCTAssertEqual(r.key(MacKeyCode.space), tap(RDPScancode.lWin))
        XCTAssertEqual(r.keyUp(MacKeyCode.space), [])
        XCTAssertEqual(r.mod(.lCmd, false), [], "⌘Space already tapped Win")
        r.finish()
    }

    // Korean / IME keys

    func testHangulOnRightCommandIsDedicatedKey() {
        let r = Rig(settings(.smart, hangul: .rightCommand))
        XCTAssertEqual(r.mod(.rCmd, true), [down(RDPScancode.hangul)])
        XCTAssertEqual(r.mod(.rCmd, false), [up(RDPScancode.hangul)])
        // While held it is not ⌘: right-⌘ + C is a plain C, never Ctrl+C.
        r.mod(.rCmd, true)
        XCTAssertEqual(r.key(MacKeyCode.c), [down(SC.c)])
        // Rollover: the ⌘ flag going away releases the key (keyUp may be lost under any ⌘).
        XCTAssertEqual(r.mod(.rCmd, false), [up(SC.c), up(RDPScancode.hangul)])
        // Left ⌘ is still smart.
        r.mod(.lCmd, true)
        XCTAssertEqual(r.key(MacKeyCode.c), [down(RDPScancode.lControl), down(SC.c)])
        r.finish()
    }

    func testHanjaOnRightOptionAndHangulWinsSharedSource() {
        let r = Rig(settings(.smart, hanja: .rightOption))
        XCTAssertEqual(r.mod(.rAlt, true), [down(RDPScancode.hanja)])
        XCTAssertEqual(r.mod(.rAlt, false), [up(RDPScancode.hanja)])
        r.finish()

        let both = Rig(settings(.smart, hangul: .rightControl, hanja: .rightControl))
        XCTAssertEqual(both.mod(.rCtrl, true), [down(RDPScancode.hangul)], "Hangul wins")
        both.finish()
    }

    func testImeKeyHeldAtFocusInNeverFires() {
        let r = Rig(settings(.smart, hangul: .rightCommand))
        r.held = [.rCmd]
        r.t.syncModifiers(modifierFlags: r.flags)
        XCTAssertEqual(r.key(MacKeyCode.a), [down(SC.a)], "no Hangul from flags alone")
        XCTAssertEqual(r.keyUp(MacKeyCode.a), [up(SC.a)])
        // Also from a reconcile on someone else's flagsChanged.
        XCTAssertEqual(r.mod(.lShift, true), [down(RDPScancode.lShift)])
        XCTAssertEqual(r.mod(.rCmd, false), [])
        r.finish()
    }

    func testCapsLockAsHangulSource() {
        let r = Rig(settings(.smart, hangul: .capsLock))
        XCTAssertEqual(r.toggleCaps(), tap(RDPScancode.hangul))
        XCTAssertFalse(r.t.remoteCapsLockOn(modifierFlags: r.flags))
        XCTAssertEqual(r.toggleCaps(), tap(RDPScancode.hangul), "each lock change is one Hangul tap, never 0x3A")
        r.finish()
    }

    func testCapsLockNormal() {
        let r = Rig()
        XCTAssertEqual(r.toggleCaps(), tap(RDPScancode.capsLock))
        XCTAssertTrue(r.t.remoteCapsLockOn(modifierFlags: r.flags))
        XCTAssertEqual(r.run(r.t.flagsChanged(keyCode: MacKeyCode.capsLock, modifierFlags: r.flags)), [], "no change, nothing sent")
        XCTAssertEqual(r.toggleCaps(), tap(RDPScancode.capsLock))
        XCTAssertFalse(r.t.remoteCapsLockOn(modifierFlags: r.flags))
        // syncModifiers records the state without sending.
        r.caps = true
        r.t.syncModifiers(modifierFlags: r.flags)
        XCTAssertEqual(r.run(r.t.flagsChanged(keyCode: MacKeyCode.capsLock, modifierFlags: r.flags)), [])
        r.finish()
    }

    // Key table

    func testKeyTableOverrides() {
        let cases: [(UInt16, UInt32)] = [
            (MacKeyCode.jisKana, 0x72), (MacKeyCode.jisEisu, 0x71), (MacKeyCode.jisYen, 0x7D),
            (MacKeyCode.jisUnderscore, 0x73), (MacKeyCode.keypadEquals, 0x0D), (MacKeyCode.f14, 0x46),
            (MacKeyCode.contextMenu, 0x15D), (MacKeyCode.volumeUp, 0x130), (MacKeyCode.volumeDown, 0x12E),
            (MacKeyCode.mute, 0x120),
        ]
        for (k, sc) in cases {
            let r = Rig()
            XCTAssertEqual(r.key(k), [down(sc)], "keyCode \(k)")
            XCTAssertEqual(r.keyUp(k), [up(sc)])
            r.finish()
        }
        let r = Rig()
        XCTAssertEqual(r.key(MacKeyCode.function), [], "Fn is never sent")
        XCTAssertEqual(r.run(r.t.flagsChanged(keyCode: MacKeyCode.function, modifierFlags: ModifierBits.function)), [])
        r.finish()
    }

    func testF15IsPauseAndCtrlF15IsBreak() {
        let r = Rig()
        XCTAssertEqual(r.key(MacKeyCode.f15), [down(KeyboardTranslator.pauseScancode)])
        XCTAssertEqual(r.keyUp(MacKeyCode.f15), [up(KeyboardTranslator.pauseScancode)])
        r.mod(.lCtrl, true)
        XCTAssertEqual(r.key(MacKeyCode.f15), [down(KeyboardTranslator.breakScancode)])
        // The up releases what the down pressed, even if Ctrl went away in between.
        r.mod(.lCtrl, false)
        XCTAssertEqual(r.keyUp(MacKeyCode.f15), [up(KeyboardTranslator.breakScancode)])
        r.mod(.rCtrl, true)
        XCTAssertEqual(r.key(MacKeyCode.f15), [down(KeyboardTranslator.breakScancode)], "right Ctrl too")
        r.finish()
    }

    // Repeats and stray events

    func testRepeatsAndStrayEvents() {
        let r = Rig()
        r.key(MacKeyCode.a)
        XCTAssertEqual(r.key(MacKeyCode.a, repeat: true), [down(SC.a, repeat: true)])
        XCTAssertEqual(r.key(MacKeyCode.a), [up(SC.a), down(SC.a)], "missed keyUp: release then press")
        XCTAssertEqual(r.key(MacKeyCode.b, repeat: true), [down(SC.b)], "repeat for unknown key = fresh press")
        XCTAssertEqual(r.keyUp(MacKeyCode.c), [], "keyUp for unknown key ignored")
        r.keyUp(MacKeyCode.a)
        XCTAssertEqual(r.keyUp(MacKeyCode.a), [], "second keyUp ignored")
        r.finish()
    }

    func testMissingKeyUpUnderCommandIsReleasedOnCommandUp() {
        let r = Rig()
        r.mod(.lCmd, true)
        r.key(MacKeyCode.c)
        // macOS drops C's keyUp while ⌘ is held.
        XCTAssertEqual(r.mod(.lCmd, false), [up(SC.c), up(RDPScancode.lControl)])

        let c = Rig(settings(.control))
        c.mod(.lCmd, true)
        c.key(MacKeyCode.a)
        XCTAssertEqual(c.mod(.lCmd, false), [up(SC.a), up(RDPScancode.lControl)])
        c.finish()
        r.finish()
    }

    func testMissingKeyUpHealsFromFlagsWhenCommandUpWasLost() {
        let r = Rig()
        r.mod(.lCmd, true)
        r.key(MacKeyCode.c)
        r.held.remove(.lCmd)   // ⌘ flagsChanged lost; the next event's flags show ⌘ gone
        XCTAssertEqual(r.key(MacKeyCode.a), [up(SC.c), up(RDPScancode.lControl), down(SC.a)])
        r.finish()
    }

    // Reconcile

    func testLostFlagsChangedHealsOnNextEvent() {
        let r = Rig()
        r.held = [.lShift]   // Shift press never delivered
        XCTAssertEqual(r.key(MacKeyCode.a), [down(RDPScancode.lShift), down(SC.a)])
        r.held = []          // Shift release never delivered
        XCTAssertEqual(r.keyUp(MacKeyCode.a), [up(SC.a), up(RDPScancode.lShift)])
        r.finish()
    }

    func testKeyUpNeverPressesModifiers() {
        let r = Rig()
        r.key(MacKeyCode.a)
        r.held = [.lShift]
        XCTAssertEqual(r.keyUp(MacKeyCode.a), [up(SC.a)], "releases only on keyUp")
        XCTAssertEqual(r.key(MacKeyCode.b), [down(RDPScancode.lShift), down(SC.b)], "pressed with the next keyDown")
        r.finish()
    }

    func testClassBitWithoutDeviceBitsToggles() {
        let r = Rig()
        let f = ModifierBits.shift   // no side information
        XCTAssertEqual(r.run(r.t.flagsChanged(keyCode: MacKeyCode.shift, modifierFlags: f)), [down(RDPScancode.lShift)])
        XCTAssertEqual(r.run(r.t.flagsChanged(keyCode: MacKeyCode.shift, modifierFlags: f)), [up(RDPScancode.lShift)])
        r.finish()
    }

    func testPhysicalCtrlAndSmartCtrlShareOneWireCtrl() {
        let r = Rig()
        XCTAssertEqual(r.mod(.lCtrl, true), [down(RDPScancode.lControl)])
        r.mod(.lCmd, true)
        XCTAssertEqual(r.key(MacKeyCode.c), [down(SC.c)], "Ctrl already down: no second press")
        r.keyUp(MacKeyCode.c)
        XCTAssertEqual(r.mod(.lCmd, false), [], "physical Ctrl still holds it")
        XCTAssertEqual(r.mod(.lCtrl, false), [up(RDPScancode.lControl)])
        r.finish()
    }

    func testLazyRepressAfterReleaseAll() {
        let r = Rig()
        r.mod(.lShift, true)
        r.key(MacKeyCode.a)
        XCTAssertEqual(r.run(r.t.releaseAll()), [up(SC.a), up(RDPScancode.lShift)])
        XCTAssertEqual(r.run(r.t.releaseAll()), [])
        XCTAssertEqual(r.key(MacKeyCode.b), [down(RDPScancode.lShift), down(SC.b)])
        r.finish()
    }

    func testFocusInSyncThenLazyPress() {
        let r = Rig()
        r.held = [.lAlt]
        r.t.syncModifiers(modifierFlags: r.flags)
        XCTAssertTrue(r.t.wireDown.isEmpty, "syncModifiers sends nothing")
        XCTAssertEqual(r.key(MacKeyCode.a), [down(RDPScancode.lAlt), down(SC.a)])
        r.finish()
    }

    // Settings

    func testSettingsSetterQueuesReleases() {
        let r = Rig()
        r.mod(.lShift, true)
        r.key(MacKeyCode.a)
        r.t.settings = settings(.control)
        XCTAssertTrue(r.t.wireDown.isEmpty)
        XCTAssertEqual(r.keyUp(MacKeyCode.a), [up(SC.a), up(RDPScancode.lShift)], "queued releases prepended")
        XCTAssertEqual(r.key(MacKeyCode.b), [down(RDPScancode.lShift), down(SC.b)])
        r.finish()
    }

    func testApplySettingsReturnsReleasesAtOnce() {
        let r = Rig()
        r.mod(.lCmd, true)
        r.key(MacKeyCode.c)
        XCTAssertEqual(r.run(r.t.applySettings(settings(.windows))), [up(SC.c), up(RDPScancode.lControl)])
        XCTAssertEqual(r.run(r.t.applySettings(settings(.windows))), [], "same settings: nothing")
        // ⌘ is still physically held: it is re-pressed as Win lazily.
        XCTAssertEqual(r.key(MacKeyCode.a), [down(RDPScancode.lWin), down(SC.a)])
        r.finish()
    }

    // Text

    func testTextInjection() {
        let r = Rig(settings(ime: true))
        XCTAssertEqual(r.run(r.t.text("a")), [.unicode(0x61, down: true), .unicode(0x61, down: false)])
        XCTAssertEqual(r.run(r.t.text("한")), [.unicode(0xD55C, down: true), .unicode(0xD55C, down: false)])
        XCTAssertEqual(r.run(r.t.text("😀")), [.unicode(0xD83D, down: true), .unicode(0xD83D, down: false),
                                                  .unicode(0xDE00, down: true), .unicode(0xDE00, down: false)])
        XCTAssertEqual(r.run(r.t.text("\r\n")), tap(RDPScancode.returnKey), "CRLF is one Return")
        XCTAssertEqual(r.run(r.t.text("\n")), tap(RDPScancode.returnKey))
        XCTAssertEqual(r.run(r.t.text("\r\r")), tap(RDPScancode.returnKey) + tap(RDPScancode.returnKey))
        XCTAssertEqual(r.run(r.t.text("\t")), tap(RDPScancode.tab))
        XCTAssertEqual(r.run(r.t.text("a\nb")),
                       [.unicode(0x61, down: true), .unicode(0x61, down: false)] + tap(RDPScancode.returnKey)
                       + [.unicode(0x62, down: true), .unicode(0x62, down: false)])
        r.finish()
    }

    func testShouldUseInputMethod() {
        let off = KeyboardTranslator(settings: settings(), scancodeLookup: stubLookup)
        XCTAssertFalse(off.shouldUseInputMethod(keyCode: MacKeyCode.a, modifierFlags: 0, hasMarkedText: true))

        let t = KeyboardTranslator(settings: settings(.smart, hangul: .rightOption, ime: true), scancodeLookup: stubLookup)
        XCTAssertTrue(t.shouldUseInputMethod(keyCode: MacKeyCode.a, modifierFlags: 0))
        XCTAssertTrue(t.shouldUseInputMethod(keyCode: MacKeyCode.space, modifierFlags: 0))
        XCTAssertTrue(t.shouldUseInputMethod(keyCode: MacKeyCode.a, modifierFlags: makeFlags([.lShift])), "Shift is fine")
        XCTAssertFalse(t.shouldUseInputMethod(keyCode: MacKeyCode.returnKey, modifierFlags: 0), "not a text key")
        XCTAssertFalse(t.shouldUseInputMethod(keyCode: MacKeyCode.leftArrow, modifierFlags: 0))
        XCTAssertTrue(t.shouldUseInputMethod(keyCode: MacKeyCode.returnKey, modifierFlags: 0, hasMarkedText: true),
                      "while composing every key goes to the input method")
        XCTAssertFalse(t.shouldUseInputMethod(keyCode: MacKeyCode.a, modifierFlags: makeFlags([.lCmd])))
        XCTAssertFalse(t.shouldUseInputMethod(keyCode: MacKeyCode.a, modifierFlags: makeFlags([.lCtrl])))
        XCTAssertFalse(t.shouldUseInputMethod(keyCode: MacKeyCode.a, modifierFlags: makeFlags([.lAlt])))
        XCTAssertTrue(t.shouldUseInputMethod(keyCode: MacKeyCode.a, modifierFlags: makeFlags([.rAlt])),
                      "right ⌥ is the Hangul key, not an effective ⌥")
        XCTAssertFalse(t.shouldUseInputMethod(keyCode: MacKeyCode.a, modifierFlags: ModifierBits.option),
                       "class bit without side info counts as held")
    }

    // Real lookup

    func testStubMatchesWinPRLookup() {
        let t = KeyboardTranslator(settings: settings())
        for (k, sc) in stubTable.sorted(by: { $0.key < $1.key }) {
            XCTAssertEqual(t.keyDown(keyCode: k, modifierFlags: 0, isRepeat: false), [down(sc)],
                           String(format: "WinPR scancode for Mac keyCode %d", k))
            _ = t.keyUp(keyCode: k, modifierFlags: 0)
        }
        // Kept from WinPR (keyboard.md "Key table").
        let kept: [(UInt16, UInt32, String)] = [(105, 0x137, "F13 → PrintScreen"), (MacKeyCode.help, 0x152, "Help → Insert"),
                                                (MacKeyCode.isoSection, 0x56, "ISO § → 0x56"),
                                                (MacKeyCode.keypadClear, 0x45, "Clear → NumLock")]
        for (k, sc, what) in kept {
            XCTAssertEqual(t.keyDown(keyCode: k, modifierFlags: 0, isRepeat: false), [down(sc)], what)
            _ = t.keyUp(keyCode: k, modifierFlags: 0)
        }
        XCTAssertTrue(t.wireDown.isEmpty)
    }

    // MARK: - Seeded fuzz

    func testSeededFuzz() {
        let env = ProcessInfo.processInfo.environment
        let seeds = env["FUZZ_SEEDS"].flatMap(Int.init) ?? 1000
        let events = env["FUZZ_EVENTS"].flatMap(Int.init) ?? 300
        var checks = 0
        var skippedFinal = 0
        var firstFailures: [String] = []
        for seed in 0..<seeds {
            var fz = Fuzzer(seed: UInt64(seed))
            fz.run(events: events)
            checks += fz.model.checks
            if fz.undetectable { skippedFinal += 1 }
            if !fz.model.failures.isEmpty && firstFailures.count < 5 {
                firstFailures.append("seed \(seed): \(fz.model.failures.prefix(3).joined(separator: "; ")) | last: \(fz.log.suffix(6).joined(separator: " / "))")
            }
        }
        for f in firstFailures { XCTFail(f) }
        print("KeyboardTranslator fuzz: \(seeds) seeds × \(events) events, \(checks) checks, final-release check skipped for \(skippedFinal) seeds")
    }
}

// MARK: - Fuzzer

private struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ n: Int) -> Int { Int(next() % UInt64(n)) }
    mutating func chance(_ p: Double) -> Bool { Double(next() >> 11) / Double(1 << 53) < p }
    mutating func pick<T>(_ a: [T]) -> T { a[int(a.count)] }
}

private let fuzzKeys: [UInt16] = [
    MacKeyCode.a, MacKeyCode.c, MacKeyCode.e, MacKeyCode.j, MacKeyCode.q, MacKeyCode.m, MacKeyCode.v, MacKeyCode.one,
    MacKeyCode.returnKey, MacKeyCode.delete, MacKeyCode.tab, MacKeyCode.space, MacKeyCode.grave, MacKeyCode.escape,
    MacKeyCode.leftArrow, MacKeyCode.rightArrow, MacKeyCode.upArrow, MacKeyCode.downArrow, MacKeyCode.home,
    MacKeyCode.end, MacKeyCode.f15, MacKeyCode.f14, MacKeyCode.jisKana, MacKeyCode.jisEisu, MacKeyCode.jisYen,
    MacKeyCode.keypadEquals, MacKeyCode.function, MacKeyCode.contextMenu, MacKeyCode.volumeUp, MacKeyCode.f,
    MacKeyCode.w, MacKeyCode.comma, MacKeyCode.keypadEnter,
]
private let fuzzTexts = ["a", "한", "😀", "\r\n", "\n", "\t", "x\ry", "가나"]

private struct Fuzzer {
    var rng: SplitMix64
    let model = WireModel()
    var t: KeyboardTranslator
    var mods: Set<ModKey> = []
    var keys: Set<UInt16> = []
    var caps = false
    var comparePending = false
    var log: [String] = []
    // ⌘ episode bookkeeping for the one undetectable case (keyboard.md "Tests").
    var episodeSeen = false
    var episodeDropped = false
    var undetectable = false

    init(seed: UInt64) {
        rng = SplitMix64(state: seed &* 0x2545_F491_4F6C_DD1D &+ 1)
        t = KeyboardTranslator(settings: KeyboardSettings(), scancodeLookup: stubLookup)
        t.settings = randomSettings()   // nothing held yet: nothing queued
    }

    mutating func randomSettings() -> KeyboardSettings {
        var s = KeyboardSettings()
        s.commandKey = rng.pick(KeyboardSettings.CommandKey.allCases)
        s.hangulKey = rng.chance(0.5) ? rng.pick(KeyboardSettings.IMEKeySource.allCases) : .none
        s.hanjaKey = rng.chance(0.3) ? rng.pick(KeyboardSettings.IMEKeySource.allCases) : .none
        s.useMacInputMethod = rng.chance(0.3)
        return s
    }

    var cmdHeld: Bool { mods.contains(.lCmd) || mods.contains(.rCmd) }

    mutating func flags() -> UInt {
        makeFlags(mods, caps: caps, deviceBits: !rng.chance(0.04))
    }

    mutating func deliver(_ a: [KeyAction], _ what: String) {
        log.append(what)
        if log.count > 12 { log.removeFirst() }
        model.apply(a)
        model.compare(t)
        comparePending = false
    }

    /// A delivered event carried this physical ⌘ state.
    mutating func sawFlags() { if cmdHeld { episodeSeen = true } }

    mutating func setMod(_ k: ModKey, _ isDown: Bool) {
        let before = cmdHeld
        if isDown { mods.insert(k) } else { mods.remove(k) }
        if !before && cmdHeld { episodeSeen = false; episodeDropped = false }
        if before && !cmdHeld && episodeDropped && !episodeSeen { undetectable = true }
    }

    mutating func run(events: Int) {
        for _ in 0..<events { step() }
        finalRelease()
    }

    mutating func step() {
        let roll = rng.int(100)
        switch roll {
        case 0..<30:   // modifier toggle
            let k = rng.pick(ModKey.allCases)
            setMod(k, !mods.contains(k))
            if rng.chance(0.05) { log.append("lost flagsChanged \(k)"); return }
            let f = flags()
            sawFlags()
            deliver(t.flagsChanged(keyCode: k.macKeyCode, modifierFlags: f), "flags \(k) \(mods.contains(k))")
        case 30..<56:  // key down / repeat
            let k = rng.pick(fuzzKeys)
            let f = flags()
            if keys.contains(k) {
                sawFlags()
                deliver(t.keyDown(keyCode: k, modifierFlags: f, isRepeat: true), "repeat \(k)")
                return
            }
            keys.insert(k)
            if t.isLocalShortcut(keyCode: k, modifierFlags: f) { log.append("local \(k)"); return }
            if t.shouldUseInputMethod(keyCode: k, modifierFlags: f, hasMarkedText: rng.chance(0.1)), rng.chance(0.5) {
                deliver(t.text(rng.pick(fuzzTexts)), "ime consumed \(k)")
                return
            }
            sawFlags()
            deliver(t.keyDown(keyCode: k, modifierFlags: f, isRepeat: false), "down \(k)")
        case 56..<76:  // key up (dropped by macOS while ⌘ is held)
            guard !keys.isEmpty else { return }
            let k = rng.pick(keys.sorted())   // sorted: Set order is not stable across runs
            keys.remove(k)
            if cmdHeld && rng.chance(0.5) { episodeDropped = true; log.append("dropped up \(k)"); return }
            let f = flags()
            sawFlags()
            deliver(t.keyUp(keyCode: k, modifierFlags: f), "up \(k)")
        case 76..<79:
            caps.toggle()
            let f = flags()
            sawFlags()
            deliver(t.flagsChanged(keyCode: MacKeyCode.capsLock, modifierFlags: f), "caps")
        case 79..<82:
            deliver(t.noteNonKeyActivity(), "click")
        case 82..<85:
            deliver(t.text(rng.pick(fuzzTexts)), "text")
        case 85..<88:  // focus out, maybe some changes while away, focus in
            deliver(t.releaseAll(), "focus out")
            if rng.chance(0.5) {
                let k = rng.pick(ModKey.allCases)
                setMod(k, !mods.contains(k))
            }
            let f = flags()
            sawFlags()
            t.syncModifiers(modifierFlags: f)
        case 88..<91:
            let s = randomSettings()
            if rng.chance(0.5) {
                t.settings = s
                comparePending = true   // releases are queued for the next call
                log.append("settings setter")
            } else {
                deliver(t.applySettings(s), "applySettings")
            }
        case 91..<95:
            let f = flags()
            _ = t.isLocalShortcut(keyCode: rng.pick(fuzzKeys), modifierFlags: f)
        case 95..<97:   // stray keyUp for an unknown key
            let k = rng.pick(fuzzKeys)
            if !keys.contains(k) {
                let f = flags()
                sawFlags()
                deliver(t.keyUp(keyCode: k, modifierFlags: f), "stray up \(k)")
            }
        default:        // repeat for a key whose down the translator never saw
            let k = rng.pick(fuzzKeys)
            if !keys.contains(k), !t.isLocalShortcut(keyCode: k, modifierFlags: makeFlags(mods, caps: caps)) {
                keys.insert(k)
                let f = flags()
                sawFlags()
                deliver(t.keyDown(keyCode: k, modifierFlags: f, isRepeat: true), "orphan repeat \(k)")
            }
        }
    }

    /// Release every physical key with all events delivered: nothing may stay down.
    mutating func finalRelease() {
        for k in keys.sorted() {
            keys.remove(k)
            deliver(t.keyUp(keyCode: k, modifierFlags: makeFlags(mods, caps: caps)), "final up \(k)")
        }
        for k in ModKey.allCases where mods.contains(k) {
            setMod(k, false)
            deliver(t.flagsChanged(keyCode: k.macKeyCode, modifierFlags: makeFlags(mods, caps: caps)), "final flags \(k)")
        }
        if !undetectable {
            model.expect(t.wireDown.isEmpty, "stuck after releasing every key: \(t.wireDown.map { String($0, radix: 16) })")
        }
        deliver(t.releaseAll(), "releaseAll")
        model.expect(t.wireDown.isEmpty, "releaseAll left keys down")
        model.expect(t.releaseAll().isEmpty, "second releaseAll not empty")
    }
}

