import Foundation
import NaruCore
import NaruEngine

/// Pure, UI-free translator from Mac key events to RDP keyboard input.
/// One instance per session view. Main thread only.
///
/// Model
/// - Every scancode on the wire is reference counted (`press` / `release`). A down is emitted
///   on 0→1, an up on 1→0, so a physical Ctrl and the synthetic Ctrl of smart ⌘ share one
///   remote Ctrl without clobbering each other, and nothing is ever released twice.
/// - Every hold has exactly one owner that releases it: a non-modifier key (`keys`), a
///   physical modifier (`modWire`) or the smart-⌘ chord (`chord`).
/// - Modifier state comes from the device-dependent bits of `modifierFlags` (left/right),
///   re-checked on every event, so missed `flagsChanged` events heal on the next event.
/// - macOS drops keyUp for keys released while ⌘ is held: when the last ⌘ key goes up every
///   non-modifier key still marked down is released.
///
/// See `docs/handoff/keyboard.md` for the full design notes.
final class KeyboardTranslator {
    typealias ScancodeLookup = (UInt16) -> UInt32

    /// Setting a different value releases everything first. Because a setter cannot return
    /// actions, those releases are queued and prepended to the next call's result; use
    /// `applySettings(_:)` to get them immediately.
    var settings: KeyboardSettings {
        didSet {
            guard settings != oldValue else { return }
            pending = releaseAll()
        }
    }

    private let lookup: ScancodeLookup
    private var pending: [KeyAction] = []
    private var out: [KeyAction] = []

    // Wire state.
    private var wireCount: [UInt32: Int] = [:]
    private var wireOrder: [UInt32] = []

    // Physical modifier state (tracked) and what each modifier holds on the wire.
    private var modDown: Set<ModKey> = []
    private var modWire: [ModKey: UInt32] = [:]
    private var capsOn = false

    // Non-modifier keys currently down: Mac keyCode → scancodes it holds.
    private var keys: [UInt16: [UInt32]] = [:]
    private var keyOrder: [UInt16] = []
    /// ⌘ class bit of the last event's flags (any ⌘, including an IME-key ⌘).
    private var commandFlagSeen = false

    // Smart ⌘ chord.
    private enum Chord { case none, control, windows, alt }
    private var chord: Chord = .none
    /// False only while a bare ⌘ tap is still possible.
    private var commandUsed = true

    init(settings: KeyboardSettings, scancodeLookup: @escaping ScancodeLookup = { naru_scancode_from_mac_keycode($0) }) {
        self.settings = settings
        self.lookup = scancodeLookup
    }

    // MARK: - Public API

    /// Replace the settings and get the releases this causes right away.
    func applySettings(_ newValue: KeyboardSettings) -> [KeyAction] {
        settings = newValue
        begin()
        return flush()
    }

    func keyDown(keyCode: UInt16, modifierFlags: UInt, isRepeat: Bool) -> [KeyAction] {
        begin()
        noteCommandFlag(modifierFlags)
        reconcile(modifierFlags, allowPress: true)
        if ModKey(keyCode: keyCode) != nil || keyCode == MacKeyCode.capsLock || keyCode == MacKeyCode.function {
            return flush()
        }
        if smartCommandDown { commandUsed = true }

        if let held = keys[keyCode] {
            if isRepeat {
                if let sc = held.last { out.append(.scancode(sc, down: true, isRepeat: true)) }
                return flush()
            }
            releaseKey(keyCode)   // missed keyUp: release before pressing again
        }
        pressKey(keyCode, modifierFlags: modifierFlags)
        return flush()
    }

    func keyUp(keyCode: UInt16, modifierFlags: UInt) -> [KeyAction] {
        begin()
        releaseKey(keyCode)
        noteCommandFlag(modifierFlags)
        reconcile(modifierFlags, allowPress: false)
        return flush()
    }

    func flagsChanged(keyCode: UInt16, modifierFlags: UInt) -> [KeyAction] {
        begin()
        noteCommandFlag(modifierFlags)
        if keyCode == MacKeyCode.capsLock {
            let on = modifierFlags & ModifierBits.capsLock != 0
            if on != capsOn {
                capsOn = on
                if smartCommandDown { commandUsed = true }
                let sc = imeScancode(for: .capsLock) ?? RDPScancode.capsLock
                tap(sc)
            }
        } else if let k = ModKey(keyCode: keyCode) {
            let want = k.flagSaysDown(modifierFlags) ?? !modDown.contains(k)
            setModifier(k, down: want, explicit: true)
        }
        reconcile(modifierFlags, allowPress: true)
        return flush()
    }

    /// Focus lost / window resigned key / disconnect: release everything still held.
    func releaseAll() -> [KeyAction] {
        begin()
        for code in keyOrder.reversed() { releaseKey(code) }
        setChord(.none)
        for k in ModKey.allCases.reversed() {
            if let sc = modWire.removeValue(forKey: k) { release(sc) }
        }
        // Safety net: nothing may survive (should already be empty).
        for sc in wireOrder.reversed() {
            out.append(.scancode(sc, down: false, isRepeat: false))
        }
        wireCount.removeAll()
        wireOrder.removeAll()
        commandUsed = true
        return flush()
    }

    /// Focus gained: align internal modifier state with reality without sending presses.
    /// Modifiers found held are pressed on the wire lazily, with the next key-down.
    func syncModifiers(modifierFlags: UInt) {
        for k in ModKey.allCases where modWire[k] == nil {
            if let want = k.flagSaysDown(modifierFlags) {
                if want { modDown.insert(k) } else { modDown.remove(k) }
            }
        }
        capsOn = modifierFlags & ModifierBits.capsLock != 0
        commandFlagSeen = modifierFlags & ModifierBits.command != 0
        commandUsed = true   // ⌘ still held from ⌘Tab-ing back in must not open Start
    }

    /// Text committed by the Mac input method (only used when settings.useMacInputMethod).
    /// One down+up pair per UTF-16 code unit (a surrogate pair is high down, high up, low
    /// down, low up — like FreeRDP's own unicode injection; Windows turns each down into a
    /// WM_CHAR and apps join the pair). CR, LF and CRLF → Return scancode; tab → Tab scancode.
    func text(_ string: String) -> [KeyAction] {
        begin()
        var afterCR = false
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\r":
                tap(RDPScancode.returnKey)
                afterCR = true
                continue
            case "\n":
                if !afterCR { tap(RDPScancode.returnKey) }
            case "\t":
                tap(RDPScancode.tab)
            default:
                for unit in String(scalar).utf16 {
                    out.append(.unicode(unit, down: true))
                    out.append(.unicode(unit, down: false))
                }
            }
            afterCR = false
        }
        return flush()
    }

    /// True if this key-down should be offered to the Mac input method first
    /// (`TextInputBridge.handle`). Pass `hasMarkedText: bridge.hasMarkedText()`: while the
    /// input method is composing, every key goes to it (Return, Space, arrows, Esc, ⌫ …).
    func shouldUseInputMethod(keyCode: UInt16, modifierFlags: UInt, hasMarkedText: Bool = false) -> Bool {
        guard settings.useMacInputMethod else { return false }
        if hasMarkedText { return true }
        let m = effectiveModifiers(modifierFlags)
        if m.command || m.control || m.option { return false }
        return KeyboardTables.textKeys.contains(keyCode)
    }

    /// True for the app's own shortcuts that must NOT go to the remote: ⌃⌥⌘ + F/W/L/I/R/D/M/Esc in
    /// every mode, and in smart mode ⌘Q / ⌘M (⌘ alone, so the app menu quits / minimises).
    /// A true result also counts as "a key was used with ⌘" (no Win tap on ⌘ release).
    func isLocalShortcut(keyCode: UInt16, modifierFlags: UInt) -> Bool {
        let m = effectiveModifiers(modifierFlags)
        var local = false
        if m.command && m.control && m.option && KeyboardTables.escapeHatchKeys.contains(keyCode) {
            local = true
        } else if isSmartLocalKey(keyCode, m) {
            local = true
        }
        if local { commandUsed = true }
        return local
    }

    /// Smart mode, ⌘ held alone, Q or M: the app's own ⌘Q / ⌘M. With any other modifier
    /// (⌘⇧Q, ⌘⇧M, ⌘⌥Q …) the key is an ordinary smart-⌘ chord key (keyboard.md).
    private func isSmartLocalKey(_ keyCode: UInt16, _ m: Effective) -> Bool {
        settings.commandKey == .smart && m.command && !m.control && !m.option && !m.shift
            && KeyboardTables.smartLocalKeys.contains(keyCode)
    }

    /// The view calls this on every mouse-button down. In smart mode with ⌘ held it cancels
    /// the bare-⌘ Win tap and turns ⌘-click into Ctrl-click (returns the Ctrl press, send it
    /// before the click). Otherwise returns [].
    @discardableResult
    func noteNonKeyActivity() -> [KeyAction] {
        begin()
        if smartCommandDown {
            commandUsed = true
            if chord != .control { setChord(.control) }
        }
        return flush()
    }

    /// Caps Lock state to report in `naru_send_focus_in` (false when Caps Lock is an IME key).
    func remoteCapsLockOn(modifierFlags: UInt) -> Bool {
        imeScancode(for: .capsLock) == nil && modifierFlags & ModifierBits.capsLock != 0
    }

    /// Scancodes the translator believes are down on the remote (for tests / debugging).
    var wireDown: Set<UInt32> { Set(wireOrder) }

    // MARK: - Output helpers

    private func begin() {
        out = pending
        pending = []
    }

    private func flush() -> [KeyAction] {
        defer { out = [] }
        return out
    }

    private func press(_ sc: UInt32) {
        guard sc != 0 else { return }
        let c = wireCount[sc, default: 0]
        wireCount[sc] = c + 1
        if c == 0 {
            wireOrder.append(sc)
            out.append(.scancode(sc, down: true, isRepeat: false))
        }
    }

    private func release(_ sc: UInt32) {
        guard let c = wireCount[sc], c > 0 else { return }
        if c == 1 {
            wireCount[sc] = nil
            wireOrder.removeAll { $0 == sc }
            out.append(.scancode(sc, down: false, isRepeat: false))
        } else {
            wireCount[sc] = c - 1
        }
    }

    /// Press and release (no-op if the scancode is already held by someone).
    private func tap(_ sc: UInt32) {
        guard wireCount[sc, default: 0] == 0 else { return }
        press(sc)
        release(sc)
    }

    // MARK: - Non-modifier keys

    /// `NARU_SCANCODE_PAUSE` (NaruRDP.h): the bridge turns its down into the Pause sequence
    /// (E1 1D 45 …) and ignores its up. Spelled out so the translator builds without the C header.
    static let pauseScancode: UInt32 = 0x21D
    /// Ctrl+Pause on a PC keyboard sends Break, an ordinary extended key (E0 46).
    static let breakScancode: UInt32 = 0x146

    private func baseScancode(_ keyCode: UInt16) -> UInt32 {
        // F15 sits where Pause/Break is on a PC keyboard (F13 = Print Screen, F14 = Scroll Lock).
        if keyCode == MacKeyCode.f15 {
            let ctrl = wireCount[RDPScancode.lControl, default: 0] > 0
                || wireCount[RDPScancode.rControl, default: 0] > 0
            return ctrl ? Self.breakScancode : Self.pauseScancode
        }
        if let o = KeyboardTables.overrides[keyCode] { return o }
        return lookup(keyCode)
    }

    private func pressKey(_ keyCode: UInt16, modifierFlags: UInt) {
        let base = baseScancode(keyCode)
        guard settings.commandKey == .smart, smartCommandDown else {
            if base != 0 { hold(keyCode, base) }
            return
        }
        // Smart ⌘ chord. ⌘Q / ⌘M with ⌘ alone stay local (the menu quits / minimises); the
        // same test as isLocalShortcut, so ⌘⇧Q is Win+Shift+Q.
        if isSmartLocalKey(keyCode, effectiveModifiers(modifierFlags)) { return }
        switch keyCode {
        case MacKeyCode.tab:
            setChord(.alt); hold(keyCode, RDPScancode.tab)              // ⌘Tab → Alt+Tab
        case MacKeyCode.grave:
            setChord(.alt); hold(keyCode, RDPScancode.escape)           // ⌘` → Alt+Esc
        case MacKeyCode.space:
            setChord(.none)                                             // ⌘Space → Win tap
            press(RDPScancode.lWin); release(RDPScancode.lWin)
            keys[keyCode] = []
            keyOrder.append(keyCode)
        case MacKeyCode.leftArrow:
            setChord(.none); hold(keyCode, RDPScancode.home)            // ⌘← → Home
        case MacKeyCode.rightArrow:
            setChord(.none); hold(keyCode, RDPScancode.end)             // ⌘→ → End
        case MacKeyCode.upArrow:
            setChord(.control); hold(keyCode, RDPScancode.home)         // ⌘↑ → Ctrl+Home
        case MacKeyCode.downArrow:
            setChord(.control); hold(keyCode, RDPScancode.end)          // ⌘↓ → Ctrl+End
        default:
            guard base != 0 else { return }
            setChord(KeyboardTables.smartControlKeys.contains(keyCode) ? .control : .windows)
            hold(keyCode, base)
        }
    }

    /// macOS drops the keyUp of keys released while any ⌘ is held. When the flags show ⌘
    /// gone, release every non-modifier key still marked down (before any modifier, so a
    /// Win/Ctrl owned by ⌘ is released after the keys). Flag based, so it also works when a
    /// ⌘ press was never tracked (lost event, IME-key ⌘ held at focus-in).
    private func noteCommandFlag(_ flags: UInt) {
        let now = flags & ModifierBits.command != 0
        if commandFlagSeen && !now {
            for code in keyOrder.reversed() { releaseKey(code) }
        }
        commandFlagSeen = now
    }

    private func hold(_ keyCode: UInt16, _ sc: UInt32) {
        press(sc)
        keys[keyCode] = [sc]
        keyOrder.append(keyCode)
    }

    private func releaseKey(_ keyCode: UInt16) {
        guard let held = keys.removeValue(forKey: keyCode) else { return }
        keyOrder.removeAll { $0 == keyCode }
        for sc in held.reversed() { release(sc) }
    }

    // MARK: - Smart ⌘

    private var smartCommandDown: Bool {
        guard settings.commandKey == .smart else { return false }
        return ModKey.commands.contains { modDown.contains($0) && role($0) == .smartCommand }
    }

    private var anyCommandDown: Bool {
        modDown.contains(.lCmd) || modDown.contains(.rCmd)
    }

    private func setChord(_ new: Chord) {
        guard new != chord else { return }
        if let sc = chordScancode(chord) { release(sc) }
        chord = new
        if let sc = chordScancode(new) { press(sc) }
    }

    private func chordScancode(_ c: Chord) -> UInt32? {
        switch c {
        case .none: return nil
        case .control: return RDPScancode.lControl
        case .windows: return RDPScancode.lWin
        case .alt: return RDPScancode.lAlt
        }
    }

    // MARK: - Modifiers

    private enum Role: Equatable {
        case wire(UInt32)
        case ime(UInt32)
        case smartCommand
    }

    private enum IMESlot { case rightCommand, rightOption, rightControl, capsLock }

    private func imeScancode(for slot: IMESlot) -> UInt32? {
        let source: KeyboardSettings.IMEKeySource
        switch slot {
        case .rightCommand: source = .rightCommand
        case .rightOption: source = .rightOption
        case .rightControl: source = .rightControl
        case .capsLock: source = .capsLock
        }
        if settings.hangulKey == source { return RDPScancode.hangul }
        if settings.hanjaKey == source { return RDPScancode.hanja }
        return nil
    }

    private func imeSlot(_ k: ModKey) -> IMESlot? {
        switch k {
        case .rCmd: return .rightCommand
        case .rAlt: return .rightOption
        case .rCtrl: return .rightControl
        default: return nil
        }
    }

    private func role(_ k: ModKey) -> Role {
        if let slot = imeSlot(k), let sc = imeScancode(for: slot) { return .ime(sc) }
        switch k {
        case .lShift: return .wire(RDPScancode.lShift)
        case .rShift: return .wire(RDPScancode.rShift)
        case .lCtrl: return .wire(RDPScancode.lControl)
        case .rCtrl: return .wire(RDPScancode.rControl)
        case .lAlt: return .wire(RDPScancode.lAlt)
        case .rAlt: return .wire(RDPScancode.rAlt)
        case .lCmd, .rCmd:
            switch settings.commandKey {
            case .control: return .wire(k == .lCmd ? RDPScancode.lControl : RDPScancode.rControl)
            case .windows: return .wire(k == .lCmd ? RDPScancode.lWin : RDPScancode.rWin)
            case .smart: return .smartCommand
            }
        }
    }

    /// `explicit`: this key's own flagsChanged (only then does an IME key fire).
    private func setModifier(_ k: ModKey, down: Bool, explicit: Bool) {
        let r = role(k)
        if down {
            guard !modDown.contains(k) else { return }
            let smartBefore = smartCommandDown
            modDown.insert(k)
            if r == .smartCommand && !smartBefore {
                // A bare ⌘ tap is only possible if ⌘ is pressed alone.
                let othersHeld = !keys.isEmpty || modDown.contains { $0 != k }
                commandUsed = !explicit || othersHeld
            } else if smartBefore {
                commandUsed = true
            }
            switch r {
            case .wire(let sc):
                press(sc); modWire[k] = sc
            case .ime(let sc):
                if explicit { press(sc); modWire[k] = sc }
            case .smartCommand:
                break
            }
        } else {
            guard modDown.contains(k) else { return }
            let anyCommandBefore = anyCommandDown
            let smartBefore = smartCommandDown
            modDown.remove(k)
            if anyCommandBefore && !anyCommandDown {
                // macOS dropped the keyUps of keys released while ⌘ was down.
                for code in keyOrder.reversed() { releaseKey(code) }
            }
            if let sc = modWire.removeValue(forKey: k) { release(sc) }
            if smartBefore && !smartCommandDown {
                setChord(.none)
                if !commandUsed { press(RDPScancode.lWin); release(RDPScancode.lWin) }
                commandUsed = true
            }
        }
    }

    /// Align tracked modifiers with the flags of any event. Releases always; presses only
    /// when `allowPress` (key-down / flagsChanged). Also presses modifiers that are known
    /// to be held but are not on the wire yet (after `syncModifiers` / `releaseAll` /
    /// a settings change). IME keys never fire from here.
    private func reconcile(_ flags: UInt, allowPress: Bool) {
        for k in ModKey.allCases {
            guard let want = k.flagSaysDown(flags) else { continue }
            if !want {
                setModifier(k, down: false, explicit: false)
            } else if allowPress {
                if case .ime = role(k) {
                    continue   // only its own flagsChanged may fire an IME key
                }
                if !modDown.contains(k) {
                    setModifier(k, down: true, explicit: false)
                } else if modWire[k] == nil, case .wire(let sc) = role(k) {
                    press(sc); modWire[k] = sc
                }
            }
        }
    }

    private struct Effective { var shift, control, option, command: Bool }

    /// Modifiers held from flags alone, ignoring keys that are nominated IME keys.
    private func effectiveModifiers(_ flags: UInt) -> Effective {
        func held(_ pair: [ModKey]) -> Bool {
            let first = pair[0]
            if flags & first.classBit == 0 { return false }
            if flags & first.classDeviceMask == 0 { return true }   // no side info
            return pair.contains { k in
                flags & k.deviceBit != 0 && !(imeSlot(k).flatMap { imeScancode(for: $0) } != nil)
            }
        }
        return Effective(shift: held([.lShift, .rShift]), control: held([.lCtrl, .rCtrl]),
                         option: held([.lAlt, .rAlt]), command: held([.lCmd, .rCmd]))
    }
}

/// A physical modifier key (side-specific).
enum ModKey: CaseIterable, Hashable {
    case lShift, rShift, lCtrl, rCtrl, lAlt, rAlt, lCmd, rCmd

    static let commands: [ModKey] = [.lCmd, .rCmd]

    init?(keyCode: UInt16) {
        switch keyCode {
        case MacKeyCode.shift: self = .lShift
        case MacKeyCode.rightShift: self = .rShift
        case MacKeyCode.control: self = .lCtrl
        case MacKeyCode.rightControl: self = .rCtrl
        case MacKeyCode.option: self = .lAlt
        case MacKeyCode.rightOption: self = .rAlt
        case MacKeyCode.command: self = .lCmd
        case MacKeyCode.rightCommand: self = .rCmd
        default: return nil
        }
    }

    var deviceBit: UInt {
        switch self {
        case .lShift: return ModifierBits.lShift
        case .rShift: return ModifierBits.rShift
        case .lCtrl: return ModifierBits.lControl
        case .rCtrl: return ModifierBits.rControl
        case .lAlt: return ModifierBits.lOption
        case .rAlt: return ModifierBits.rOption
        case .lCmd: return ModifierBits.lCommand
        case .rCmd: return ModifierBits.rCommand
        }
    }

    var classBit: UInt {
        switch self {
        case .lShift, .rShift: return ModifierBits.shift
        case .lCtrl, .rCtrl: return ModifierBits.control
        case .lAlt, .rAlt: return ModifierBits.option
        case .lCmd, .rCmd: return ModifierBits.command
        }
    }

    var classDeviceMask: UInt {
        switch self {
        case .lShift, .rShift: return ModifierBits.lShift | ModifierBits.rShift
        case .lCtrl, .rCtrl: return ModifierBits.lControl | ModifierBits.rControl
        case .lAlt, .rAlt: return ModifierBits.lOption | ModifierBits.rOption
        case .lCmd, .rCmd: return ModifierBits.lCommand | ModifierBits.rCommand
        }
    }

    /// Down/up according to the flags; nil when the flags carry no side information
    /// (class bit set, no device bits — e.g. some synthetic events).
    func flagSaysDown(_ flags: UInt) -> Bool? {
        if flags & classBit == 0 { return false }
        if flags & classDeviceMask == 0 { return nil }
        return flags & deviceBit != 0
    }
}
