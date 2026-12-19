import Foundation

/// One prompt sheet at a time, the rest wait in arrival order (architecture.md §6 latent bug 12:
/// a certificate prompt that arrived while a credential sheet was up used to be rejected at once,
/// failing the connection).
///
/// `offer` says whether the prompt can be shown now; `finished` (the shown prompt ended) hands
/// out the next one to show; `abortAll` (reconnect, teardown) returns the waiting prompts so the
/// caller can answer each with its abort reply. Pure value type; the sheets stay in
/// `SessionWindowController`.
public struct PromptQueue<Item> {
    private var waiting: [Item] = []
    /// A prompt is being shown (or is about to be, after `finished` handed it out).
    public private(set) var isShowing = false
    /// Bumped by `abortAll`: a prompt handed out by `finished` before an abort, but shown later
    /// (after a run-loop hop), compares this to know it is stale and must only be aborted.
    public private(set) var generation = 0

    public init() {}

    public var waitingCount: Int { waiting.count }

    /// A prompt arrived: true when it should be shown now, false when it was queued.
    public mutating func offer(_ item: Item) -> Bool {
        if isShowing {
            waiting.append(item)
            return false
        }
        isShowing = true
        return true
    }

    /// The shown prompt ended: the next one to show (now counted as shown), or nil when none wait.
    public mutating func finished() -> Item? {
        guard isShowing else { return nil }
        if waiting.isEmpty {
            isShowing = false
            return nil
        }
        return waiting.removeFirst()
    }

    /// Everything is being torn down: the waiting prompts (not the shown one), oldest first.
    public mutating func abortAll() -> [Item] {
        let out = waiting
        waiting.removeAll()
        isShowing = false
        generation &+= 1
        return out
    }
}

extension PromptQueue: Sendable where Item: Sendable {}
