import AppKit
import SwiftUI

/// What the connection bar shows. Owned by SessionChromeController, shared by every window of
/// a session (each full-screen window has its own bar view on the same model).
@MainActor
final class ConnectionBarModel: ObservableObject {
    enum Phase: Equatable { case connecting, connected, reconnecting, disconnected }

    @Published var host = ""
    @Published var phase: Phase = .connecting
    @Published var grade: LinkGrade = .unknown
    @Published var qualityDetail = ""
    @Published var pinned = false
    @Published var isFullScreen = true
    @Published var multiMonitorAvailable = false
    @Published var multiMonitorActive = false
    @Published var notchAvailable = false
    @Published var notchOn = false
    @Published var captureOn = false
    /// A bar menu is open: keeps the bar up.
    @Published var menuOpen = false
    /// Bar position preference is "hidden" (shortcuts only).
    @Published var barHidden = false

    /// Whether an action is offered right now (one rule for the bar and the title-bar menu).
    func isAvailable(_ action: ChromeAction) -> Bool {
        switch action {
        case .toggleDisplays: return multiMonitorAvailable
        case .toggleNotchArea: return notchAvailable
        default: return true
        }
    }

    /// Check-mark state of a toggle action.
    func isOn(_ action: ChromeAction) -> Bool {
        switch action {
        case .toggleNotchArea: return notchOn
        case .toggleShortcutCapture: return captureOn
        case .hideBar: return barHidden
        case .togglePin: return pinned
        default: return false
        }
    }

    var perform: (ChromeAction) -> Void = { _ in }
}

/// The bar itself: a small capsule at the top centre. Never takes keyboard focus (all controls
/// are .focusable(false); the hosting view refuses first responder).
struct ConnectionBarView: View {
    @ObservedObject var model: ConnectionBarModel

    var body: some View {
        HStack(spacing: 2) {
            status
            Divider().frame(height: 18).padding(.horizontal, 4)
            button(.toggleFullScreen, model.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            button(.minimize, "minus")
            if model.multiMonitorAvailable {
                button(.toggleDisplays, model.multiMonitorActive ? "rectangle" : "rectangle.split.2x1")
            }
            button(.showLibrary, "books.vertical")
            button(.toggleHUD, "info.circle")
            button(.disconnect, "xmark.circle")
            moreMenu
            Divider().frame(height: 18).padding(.horizontal, 2)
            Button { model.perform(.togglePin) } label: {
                Image(systemName: model.pinned ? "pin.fill" : "pin").frame(width: 26, height: 24)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help(model.pinned ? ChromeL10n.unpin : ChromeL10n.pin)
            .accessibilityLabel(model.pinned ? ChromeL10n.unpin : ChromeL10n.pin)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background {
            // The whole capsule is the bar's own surface: a click between buttons must not fall
            // through to the session view (NSHostingView passes clicks on content without a
            // gesture to the view behind — measured).
            Capsule().fill(.regularMaterial)
        }
        .contentShape(Capsule())
        .onTapGesture {} // ancestor of everything: a click anywhere on the bar is the bar's
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5).allowsHitTesting(false))
        .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
        .fixedSize()
    }

    private var status: some View {
        HStack(spacing: 6) {
            Circle().fill(dotColor).frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Text(model.host).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                .frame(maxWidth: 220)
            if let state = stateText {
                Text(state).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .help(qualityHelp)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(model.host), \(stateText ?? qualityHelp)")
    }

    private var stateText: String? {
        switch model.phase {
        case .connecting: return ChromeL10n.stateConnecting
        case .reconnecting: return ChromeL10n.stateReconnecting
        case .disconnected: return ChromeL10n.stateDisconnected
        case .connected: return nil
        }
    }

    private var dotColor: Color {
        switch (model.phase, model.grade) {
        case (.connected, .good): return .green
        case (.connected, .fair): return .yellow
        case (.connected, .poor): return .red
        case (.disconnected, _): return .red
        case (.reconnecting, _): return .orange
        default: return .gray
        }
    }

    private var qualityHelp: String {
        let base: String
        switch model.grade {
        case .good: base = ChromeL10n.qualityGood
        case .fair: base = ChromeL10n.qualityFair
        case .poor: base = ChromeL10n.qualityPoor
        case .unknown: base = ChromeL10n.qualityUnknown
        }
        return model.qualityDetail.isEmpty ? base : "\(base) — \(model.qualityDetail)"
    }

    private func button(_ action: ChromeAction, _ symbol: String) -> some View {
        let title = ChromeL10n.title(action, fullScreen: model.isFullScreen, multi: model.multiMonitorActive)
        return Button { model.perform(action) } label: {
            Image(systemName: symbol).frame(width: 28, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(action.keyLabel.map { "\(title)  ⌃⌥⌘\($0)" } ?? title)
        .accessibilityLabel(title)
    }

    private var moreMenu: some View {
        Menu {
            // Same list as the title-bar menu (ChromeAction.moreMenuSections).
            ForEach(Array(ChromeAction.moreMenuSections.enumerated()), id: \.offset) { index, section in
                if index > 0 { Divider() }
                ForEach(section.filter(model.isAvailable), id: \.self) { action in
                    if action.isToggle {
                        Toggle(ChromeL10n.title(action),
                               isOn: Binding(get: { model.isOn(action) }, set: { _ in model.perform(action) }))
                    } else {
                        item(action)
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle").frame(width: 28, height: 24)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .focusable(false)
        .help(ChromeL10n.more)
        .accessibilityLabel(ChromeL10n.more)
    }

    private func item(_ action: ChromeAction) -> some View {
        Button(action.keyLabel.map { "\(ChromeL10n.title(action))\t⌃⌥⌘\($0)" } ?? ChromeL10n.title(action)) {
            model.perform(action)
        }
    }
}

/// The first-full-screen hint (non-blocking, auto-hides).
struct FullScreenHintView: View {
    var onDismissForever: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.up.to.line").font(.system(size: 15, weight: .semibold))
            Text(ChromeL10n.hint).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            Button(ChromeL10n.hintDismiss, action: onDismissForever)
                .buttonStyle(.link)
                .focusable(false)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .frame(maxWidth: 560)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.regularMaterial)
        }
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture {}
        .shadow(color: .black.opacity(0.25), radius: 8, y: 2)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// NSHostingView that can never become first responder (the session view keeps the keyboard).
final class NonFocusingHostingView<Content: View>: NSHostingView<Content> {
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { false }
}
