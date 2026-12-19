import NaruEngine

/// What the Windows session may still hold down (keys, mouse buttons) when the window replaces
/// its engine session: quiet reconnect, display-mode switch, host setup reconnect, Reconnect,
/// network retry (architecture.md §6 latent bug 2).
///
/// The engine is the one owner of "what the server was told is held" (naru_input.c, sent
/// state): it releases it after its own auto-reconnect. A new engine session starts empty, so
/// a release the old one never sent (the view drops input while there is no connected
/// session; queued input is dropped on close) would leave the button or key down on the host.
/// One carry per window: `RDPSession.close()` stores the old session's held input here,
/// `RDPSession.start()` hands it to the next session, which releases it once connected.
/// Main thread.
final class HeldInputCarry {
    /// naru_held_input (owned), or nil when nothing is held.
    private var held: OpaquePointer?

    init() {}

    deinit { naru_held_input_free(held) }

    /// Holds of the session just disconnected (replaces any older ones: the session they were
    /// handed to inherited them, so its own copy includes them).
    func store(from handle: OpaquePointer) {
        let copy = naru_session_copy_held_input(handle)
        naru_held_input_free(held)
        held = copy
    }

    /// Before connecting: the new session releases what is held once it is connected.
    func hand(to handle: OpaquePointer) {
        guard let h = held else { return }
        naru_session_inherit_held_input(handle, h)
        naru_held_input_free(h)
        held = nil
    }

    /// Something is waiting for the next session (tests).
    var isHoldingForTest: Bool { held != nil }
}
