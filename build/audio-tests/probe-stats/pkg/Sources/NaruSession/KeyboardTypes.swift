import Foundation

// Keyboard layer value types and constant tables.
//
// Scancode constants follow FreeRDP's `include/freerdp/scancode.h` (Apache-2.0):
// low byte = scancode, 0x100 = extended (E0 prefix). Extended1 (E1, bit 0x200) is never
// produced here because `naru_send_scancode` only forwards the extended bit.

/// What to put on the wire.
enum KeyAction: Equatable {
    case scancode(UInt32, down: Bool, isRepeat: Bool)   // → naru_send_scancode
    case unicode(UInt16, down: Bool)                    // → naru_send_unicode
}

/// Kind of key event delivered by `SystemShortcutCapture`.
enum CapturedKeyKind: Equatable {
    case down(isRepeat: Bool)
    case up
    /// Reserved: flag changes are never swallowed, they reach the view normally.
    case flagsChanged
}

// MARK: - RDP scancodes used by the translator

enum RDPScancode {
    static let escape: UInt32 = 0x01
    static let equals: UInt32 = 0x0D
    static let tab: UInt32 = 0x0F
    static let returnKey: UInt32 = 0x1C
    static let lControl: UInt32 = 0x1D
    static let rControl: UInt32 = 0x11D
    static let lShift: UInt32 = 0x2A
    static let rShift: UInt32 = 0x36
    static let lAlt: UInt32 = 0x38
    static let rAlt: UInt32 = 0x138          // AltGr
    static let capsLock: UInt32 = 0x3A
    static let scrollLock: UInt32 = 0x46
    static let f15: UInt32 = 0x66
    static let abntC1: UInt32 = 0x73         // JP "_ / ろ" key
    static let backslashJP: UInt32 = 0x7D    // JP Yen key
    static let hanja: UInt32 = 0x71          // VK_HANJA / VK_KANJI
    static let hangul: UInt32 = 0x72         // VK_HANGUL / VK_KANA
    static let volumeMute: UInt32 = 0x120
    static let volumeDown: UInt32 = 0x12E
    static let volumeUp: UInt32 = 0x130
    static let home: UInt32 = 0x147
    static let end: UInt32 = 0x14F
    static let insert: UInt32 = 0x152
    static let lWin: UInt32 = 0x15B
    static let rWin: UInt32 = 0x15C
    static let apps: UInt32 = 0x15D
}

// MARK: - macOS virtual key codes (Carbon kVK_*)

enum MacKeyCode {
    static let a: UInt16 = 0, s: UInt16 = 1, d: UInt16 = 2, f: UInt16 = 3, h: UInt16 = 4
    static let g: UInt16 = 5, z: UInt16 = 6, x: UInt16 = 7, c: UInt16 = 8, v: UInt16 = 9
    static let isoSection: UInt16 = 10
    static let b: UInt16 = 11, q: UInt16 = 12, w: UInt16 = 13, e: UInt16 = 14, r: UInt16 = 15
    static let y: UInt16 = 16, t: UInt16 = 17
    static let one: UInt16 = 18, two: UInt16 = 19, three: UInt16 = 20, four: UInt16 = 21
    static let six: UInt16 = 22, five: UInt16 = 23, equal: UInt16 = 24, nine: UInt16 = 25
    static let seven: UInt16 = 26, minus: UInt16 = 27, eight: UInt16 = 28, zero: UInt16 = 29
    static let rightBracket: UInt16 = 30, o: UInt16 = 31, u: UInt16 = 32, leftBracket: UInt16 = 33
    static let i: UInt16 = 34, p: UInt16 = 35, returnKey: UInt16 = 36, l: UInt16 = 37
    static let j: UInt16 = 38, quote: UInt16 = 39, k: UInt16 = 40, semicolon: UInt16 = 41
    static let backslash: UInt16 = 42, comma: UInt16 = 43, slash: UInt16 = 44, n: UInt16 = 45
    static let m: UInt16 = 46, period: UInt16 = 47, tab: UInt16 = 48, space: UInt16 = 49
    static let grave: UInt16 = 50, delete: UInt16 = 51, escape: UInt16 = 53
    static let rightCommand: UInt16 = 54, command: UInt16 = 55, shift: UInt16 = 56
    static let capsLock: UInt16 = 57, option: UInt16 = 58, control: UInt16 = 59
    static let rightShift: UInt16 = 60, rightOption: UInt16 = 61, rightControl: UInt16 = 62
    static let function: UInt16 = 63
    static let keypadPlus: UInt16 = 69, keypadClear: UInt16 = 71
    static let volumeUp: UInt16 = 72, volumeDown: UInt16 = 73, mute: UInt16 = 74
    static let keypadEnter: UInt16 = 76, keypadMinus: UInt16 = 78, keypadEquals: UInt16 = 81
    static let jisYen: UInt16 = 93, jisUnderscore: UInt16 = 94, jisKeypadComma: UInt16 = 95
    static let jisEisu: UInt16 = 102, f11: UInt16 = 103, jisKana: UInt16 = 104
    static let f14: UInt16 = 107, contextMenu: UInt16 = 110, f15: UInt16 = 113, help: UInt16 = 114
    static let home: UInt16 = 115, pageUp: UInt16 = 116, forwardDelete: UInt16 = 117
    static let end: UInt16 = 119, pageDown: UInt16 = 121
    static let leftArrow: UInt16 = 123, rightArrow: UInt16 = 124
    static let downArrow: UInt16 = 125, upArrow: UInt16 = 126
}

// MARK: - NSEvent / CGEvent modifier flag bits (same layout in both)

enum ModifierBits {
    // Device independent (NSEvent.ModifierFlags / CGEventFlags).
    static let capsLock: UInt = 1 << 16
    static let shift: UInt = 1 << 17
    static let control: UInt = 1 << 18
    static let option: UInt = 1 << 19
    static let command: UInt = 1 << 20
    static let numericPad: UInt = 1 << 21
    static let function: UInt = 1 << 23
    // Device dependent (IOKit NX_DEVICE*KEYMASK).
    static let lControl: UInt = 0x0001
    static let lShift: UInt = 0x0002
    static let rShift: UInt = 0x0004
    static let lCommand: UInt = 0x0008
    static let rCommand: UInt = 0x0010
    static let lOption: UInt = 0x0020
    static let rOption: UInt = 0x0040
    static let rControl: UInt = 0x2000
}

// MARK: - Key tables

enum KeyboardTables {
    /// Fixes on top of WinPR's Apple keycode table (`naru_scancode_from_mac_keycode`).
    /// A value of 0 suppresses the key.
    static let overrides: [UInt16: UInt32] = [
        MacKeyCode.function: 0,                         // Fn / Globe: never sent (WinPR says RWin)
        MacKeyCode.jisKana: RDPScancode.hangul,         // 한/영 on Korean keyboards, かな on JIS
        MacKeyCode.jisEisu: RDPScancode.hanja,          // 한자 on Korean keyboards, 英数 on JIS
        MacKeyCode.jisYen: RDPScancode.backslashJP,     // ¥ → JP 106 Yen/backslash key
        MacKeyCode.jisUnderscore: RDPScancode.abntC1,   // _ → JP 106 "ろ" key
        MacKeyCode.keypadEquals: RDPScancode.equals,    // no PC keypad '=': main-row '='
        MacKeyCode.f14: RDPScancode.scrollLock,         // F14 → Scroll Lock
        MacKeyCode.f15: RDPScancode.f15,                // unused: the translator sends F15 as Pause (Ctrl+F15 = Break)
        MacKeyCode.contextMenu: RDPScancode.apps,       // context-menu key → Apps
        MacKeyCode.volumeUp: RDPScancode.volumeUp,
        MacKeyCode.volumeDown: RDPScancode.volumeDown,
        MacKeyCode.mute: RDPScancode.volumeMute,
    ]

    /// Smart ⌘ mode: keys sent as Ctrl+key.
    static let smartControlKeys: Set<UInt16> = [
        // letters (E, J → Win; Q, M → local, see `smartLocalKeys`)
        MacKeyCode.a, MacKeyCode.b, MacKeyCode.c, MacKeyCode.d, MacKeyCode.f, MacKeyCode.g,
        MacKeyCode.h, MacKeyCode.i, MacKeyCode.k, MacKeyCode.l, MacKeyCode.n, MacKeyCode.o,
        MacKeyCode.p, MacKeyCode.r, MacKeyCode.s, MacKeyCode.t, MacKeyCode.u, MacKeyCode.v,
        MacKeyCode.w, MacKeyCode.x, MacKeyCode.y, MacKeyCode.z,
        // digits
        MacKeyCode.one, MacKeyCode.two, MacKeyCode.three, MacKeyCode.four, MacKeyCode.five,
        MacKeyCode.six, MacKeyCode.seven, MacKeyCode.eight, MacKeyCode.nine, MacKeyCode.zero,
        // editing
        MacKeyCode.returnKey, MacKeyCode.keypadEnter, MacKeyCode.delete, MacKeyCode.forwardDelete,
        MacKeyCode.leftBracket, MacKeyCode.rightBracket, MacKeyCode.minus, MacKeyCode.equal,
        MacKeyCode.slash, MacKeyCode.comma, MacKeyCode.period,
        MacKeyCode.keypadPlus, MacKeyCode.keypadMinus,
        // navigation (Fn+arrows arrive as these)
        MacKeyCode.home, MacKeyCode.end, MacKeyCode.pageUp, MacKeyCode.pageDown,
    ]

    /// Smart ⌘ mode: ⌘+key stays on the Mac (menu: ⌘Q quit, ⌘M minimise). Never sent.
    static let smartLocalKeys: Set<UInt16> = [MacKeyCode.q, MacKeyCode.m]

    /// ⌃⌥⌘ + key: the app's escape hatches (must equal `ChromeAction.escapeHatchKeyCodes`;
    /// SessionChromeController asserts it). F full screen, W disconnect, L library, I info,
    /// R reconnect, D displays, M minimise, Esc release keyboard.
    static let escapeHatchKeys: Set<UInt16> = [
        MacKeyCode.f, MacKeyCode.w, MacKeyCode.l, MacKeyCode.i, MacKeyCode.r,
        MacKeyCode.d, MacKeyCode.m, MacKeyCode.escape,
    ]

    /// Keys that can produce text when no ⌘/⌃/⌥ is held (main alphanumeric block).
    static let textKeys: Set<UInt16> = {
        var s = Set<UInt16>(0...35)
        s.remove(MacKeyCode.returnKey)            // 36 is outside the range anyway
        for k in 37...47 { s.insert(UInt16(k)) }
        s.insert(MacKeyCode.space)
        s.insert(MacKeyCode.grave)
        s.insert(MacKeyCode.jisYen)
        s.insert(MacKeyCode.jisUnderscore)
        return s
    }()
}
