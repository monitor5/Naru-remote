import Foundation

/// Which typed credentials may be written to the Keychain (architecture.md §6 latent bug 1).
///
/// A save is queued per prompt answer, in one slot per credential (session or gateway), and is
/// written only once a connection succeeds — so only the answer actually used by that connection
/// is saved, with that answer's own "remember" choice:
/// - a new answer for a slot replaces the slot's earlier answer (a re-prompt means the earlier
///   one did not work); with "remember" off, or a cancelled prompt, the slot is left empty;
/// - an authentication failure discards every queued answer (the attempt that used them failed);
/// - a failure that is not about credentials (network, certificate) keeps them: the controller
///   keeps those credentials in memory and uses them again on the retry;
/// - a successful connect hands out the queued answers once and empties the queue, so an
///   automatic reconnect afterwards saves nothing again.
///
/// Pure value type (no Keychain access); `SessionWindowController` owns one per window.
public struct CredentialSaveQueue: Sendable {
    public enum Slot: Hashable, Sendable, CaseIterable {
        case session, gateway

        /// The slot a prompt kind fills; nil for kinds that are never saved (smartcard PIN).
        public init?(_ kind: CredentialKind) {
            switch kind {
            case .gateway: self = .gateway
            case .smartcardPIN: return nil
            case .server, .other: self = .session
            }
        }
    }

    private var pending: [Slot: CredentialsToSave] = [:]

    public init() {}

    /// Slots that currently hold an answer waiting for a successful connect.
    public var queuedSlots: Set<Slot> { Set(pending.keys) }

    /// A prompt of `kind` was answered (`answer == nil`: the user cancelled it).
    public mutating func answered(_ kind: CredentialKind, _ answer: CredentialAnswer?, profileID: UUID) {
        guard let slot = Slot(kind) else { return }
        guard let answer, answer.remember else {
            pending[slot] = nil
            return
        }
        pending[slot] = CredentialsToSave(profileID: profileID, username: answer.username, domain: answer.domain,
                                          password: answer.password, isGateway: slot == .gateway)
    }

    /// The connection failed authentication: drops every queued answer and returns the slots
    /// that had one (their in-memory credentials are unproven and should be asked for again).
    @discardableResult
    public mutating func authenticationFailed() -> Set<Slot> {
        let dropped = queuedSlots
        pending.removeAll()
        return dropped
    }

    /// The connection succeeded: the answers to save now (session first, then gateway). Empties the queue.
    public mutating func connected() -> [CredentialsToSave] {
        let out = Slot.allCases.compactMap { pending[$0] }
        pending.removeAll()
        return out
    }
}
