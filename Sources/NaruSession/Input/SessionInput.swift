import Foundation

/// A mouse button as the desktop view reports it (the engine's `naru_button` stays behind
/// `SessionInput`; architecture.md §2.5).
enum MouseButton: Sendable {
    case left, right, middle, back, forward
}

/// Where the desktop view sends input: the connected session (RDPSession), or nothing while
/// input must be dropped. Main thread.
@MainActor
protocol SessionInput: AnyObject {
    func send(_ actions: [KeyAction])
    func mouseMove(_ x: Int32, _ y: Int32)
    func mouseButton(_ b: MouseButton, down: Bool, _ x: Int32, _ y: Int32)
    func mouseWheel(_ delta: Int32, horizontal: Bool, _ x: Int32, _ y: Int32)
    /// The view gained keyboard focus; `capsLock`: the remote's Caps Lock LED should be on.
    func focusIn(capsLock: Bool)
    var unicodeInputAvailable: Bool { get }
}
