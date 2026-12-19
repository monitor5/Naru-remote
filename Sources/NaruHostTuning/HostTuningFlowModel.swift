import AppKit
import Combine
import Foundation
import NaruCore

/// Observable wrapper around `HostTuning.Flow` shared by the session layer (which executes the effects)
/// and the SwiftUI views in NaruLibraryUI (which show `flow` and send the user's choices).
@MainActor
public final class HostTuningFlowModel: ObservableObject, Identifiable {
    public nonisolated let id = UUID()
    @Published public private(set) var flow: HostTuning.Flow
    /// Profile / host shown in the sheet title.
    public let title: String
    /// Executes effects (set by the session layer). Called after every event, in order.
    public var execute: (([HostTuning.Flow.Effect]) -> Void)?
    /// Closes the sheet (set by the session layer).
    public var close: (() -> Void)?
    /// Copies text to the Mac clipboard (manual path). Default: the general pasteboard.
    public var copy: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    public init(flow: HostTuning.Flow, title: String) {
        self.flow = flow
        self.title = title
    }

    /// Feeds an event; effects go to `execute`. `.finished` also calls `close`.
    public func send(_ event: HostTuning.Flow.Event) {
        let fx = flow.handle(event)
        objectWillChange.send()
        execute?(fx)
        if fx.contains(.finished) { close?() }
    }

    public func choose(_ c: HostTuning.Flow.Choice) { send(.userChose(c)) }
}

/// The view factory for the flow sheet. NaruLibraryUI installs it (`HostTuningViews.install()`), the
/// session layer calls it to present the sheet in its window — neither imports the other.
@MainActor
public enum HostTuningUI {
    public static var makeView: ((HostTuningFlowModel) -> NSView)?
}
