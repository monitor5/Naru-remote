import AppKit
import ApplicationServices
import CoreGraphics

/// Captures the key combinations macOS would otherwise consume before the session view
/// sees them (⌘Tab, ⌘Space, ⌘`, ⌃arrows, F11) with a session-level `CGEventTap`, and hands
/// them to the view instead. Needs the Accessibility permission.
///
/// Safety rules (a stuck or over-eager tap freezes the keyboard system-wide):
/// - The callback is tiny: a few integer tests and one handler call on the main thread.
/// - Anything not explicitly listed passes through untouched, as do all flagsChanged events.
/// - Nothing is swallowed unless Naru is the active app; ⌃⌥⌘ combos and ⌘⌥Esc
///   (Force Quit) are never swallowed.
/// - A key-up is swallowed only if its key-down was, so pairs stay consistent.
/// - The tap is re-enabled if macOS disables it for a timeout, and is always torn down by
///   `stop()` (idempotent) or when the owning handle is deallocated.
/// - Secure Input (password fields anywhere) silently stops delivery; nothing breaks.
///
/// Usage: `start` when the session view becomes first responder in the key window (and
/// `settings.captureSystemShortcuts` is on), `stop` when it resigns / the window resigns
/// key / the session closes.
@MainActor final class SystemShortcutCapture {
    static let shared = SystemShortcutCapture()

    typealias Handler = (_ keyCode: UInt16, _ modifierFlags: UInt, _ kind: CapturedKeyKind) -> Void

    private var handle: TapHandle?
    private var handler: Handler?
    private var swallowedDown: Set<UInt16> = []

    private init() {}

    var isTrusted: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt that sends the user to Privacy & Security → Accessibility.
    func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    var isRunning: Bool { handle != nil }

    /// Installs the tap (or replaces the handler of a running one). Returns false when the
    /// app is not trusted for Accessibility or the tap cannot be created.
    @discardableResult
    func start(handler: @escaping Handler) -> Bool {
        if handle != nil {
            self.handler = handler
            return true
        }
        guard AXIsProcessTrusted() else { return false }
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                           place: .headInsertEventTap,
                                           options: .defaultTap,
                                           eventsOfInterest: mask,
                                           callback: systemShortcutTapCallback,
                                           userInfo: nil)
        else { return false }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            return false
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        self.handler = handler
        swallowedDown.removeAll()
        handle = TapHandle(port: port, source: source)
        return true
    }

    /// Removes the tap. Safe to call any number of times, also after a failed `start`.
    func stop() {
        handle?.invalidate()
        handle = nil
        handler = nil
        swallowedDown.removeAll()
    }

    // MARK: - Callback side (main thread)

    fileprivate func reenable() {
        if let port = handle?.port { CGEvent.tapEnable(tap: port, enable: true) }
    }

    /// Returns true if the event must be swallowed.
    fileprivate func process(type: CGEventType, event: CGEvent) -> Bool {
        guard let handler else { return false }
        switch type {
        case .keyDown:
            let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            let flags = UInt(event.flags.rawValue)
            guard NSApplication.shared.isActive, Self.shouldCapture(keyCode: keyCode, flags: flags) else {
                return false
            }
            swallowedDown.insert(keyCode)
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            handler(keyCode, flags, .down(isRepeat: isRepeat))
            return true
        case .keyUp:
            let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            guard swallowedDown.remove(keyCode) != nil else { return false }
            handler(keyCode, UInt(event.flags.rawValue), .up)
            return true
        default:
            return false   // flagsChanged and anything else: always through
        }
    }

    /// The combinations taken away from macOS. Pure; exposed for tests.
    nonisolated static func shouldCapture(keyCode: UInt16, flags: UInt) -> Bool {
        let cmd = flags & ModifierBits.command != 0
        let ctrl = flags & ModifierBits.control != 0
        let opt = flags & ModifierBits.option != 0
        if cmd && ctrl && opt { return false }                        // escape hatches
        if cmd && opt && keyCode == MacKeyCode.escape { return false } // Force Quit
        switch keyCode {
        case MacKeyCode.tab, MacKeyCode.grave:
            return cmd                                     // ⌘Tab, ⌘⇧Tab, ⌘`
        case MacKeyCode.space:
            return cmd                                     // ⌘Space, ⌘⌥Space (not ⌃Space)
        case MacKeyCode.leftArrow, MacKeyCode.rightArrow, MacKeyCode.upArrow, MacKeyCode.downArrow:
            return ctrl && !cmd                            // Mission Control / Spaces
        case MacKeyCode.f11:
            return !cmd && !ctrl && !opt                   // Show Desktop
        default:
            return false
        }
    }
}

/// Owns the mach port + run loop source; invalidating on deinit guarantees the system is
/// never left hooked even if the owner goes away.
private final class TapHandle {
    let port: CFMachPort
    private let source: CFRunLoopSource
    private var valid = true

    init(port: CFMachPort, source: CFRunLoopSource) {
        self.port = port
        self.source = source
    }

    func invalidate() {
        guard valid else { return }
        valid = false
        CGEvent.tapEnable(tap: port, enable: false)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        CFMachPortInvalidate(port)
    }

    deinit { invalidate() }
}

private func systemShortcutTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                       refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    // The run loop source lives on the main run loop; anything else: pass through.
    guard Thread.isMainThread else { return Unmanaged.passUnretained(event) }
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        MainActor.assumeIsolated { SystemShortcutCapture.shared.reenable() }
        return Unmanaged.passUnretained(event)
    }
    let swallow = MainActor.assumeIsolated {
        SystemShortcutCapture.shared.process(type: type, event: event)
    }
    return swallow ? nil : Unmanaged.passUnretained(event)
}
