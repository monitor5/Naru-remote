import AppKit
import SwiftUI

// MARK: - Connection overlay (connecting / reconnecting / disconnected)

@MainActor
final class OverlayModel: ObservableObject {
    enum Phase: Equatable {
        case hidden
        case connecting(host: String)
        case reconnecting(status: String)
        case disconnected(title: String, message: String, detail: String)
    }

    @Published var phase: Phase = .hidden
    /// The window is in (borderless) full screen: the card offers "Leave Full Screen".
    @Published var isFullScreen = false
    var onCancel: () -> Void = {}
    var onReconnect: () -> Void = {}
    var onClose: () -> Void = {}
    var onLeaveFullScreen: () -> Void = {}
}

/// Hosts the connection overlay. A card that has faded out (or is fading) must never take the
/// mouse: on the real host the hidden overlay swallowed every mouse-up, so buttons stayed down
/// on the remote (2026-12-17). Events pass through unless the card is actually showing.
final class OverlayHostingView: NSHostingView<OverlayView> {
    var isShowingCard: () -> Bool = { false }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01, isShowingCard() else { return nil }
        return super.hitTest(point)
    }
}

struct OverlayView: View {
    @ObservedObject var model: OverlayModel

    var body: some View {
        ZStack {
            Color.black.opacity(0.55)
            card
                .padding(24)
                .frame(maxWidth: 420)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(radius: 20)
                .padding(24)
        }
        .ignoresSafeArea()
    }

    @ViewBuilder private var card: some View {
        switch model.phase {
        case .hidden:
            EmptyView()
        case .connecting(let host):
            VStack(spacing: 14) {
                ProgressView().controlSize(.large)
                Text(L10n.connectingTo(host)).font(.headline).multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    leaveFullScreenButton
                    Button(L10n.cancel, action: model.onCancel).keyboardShortcut(.cancelAction)
                }
            }
        case .reconnecting(let status):
            VStack(spacing: 14) {
                ProgressView().controlSize(.large)
                Text(L10n.reconnecting).font(.headline)
                if !status.isEmpty {
                    Text(status).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                HStack(spacing: 12) {
                    leaveFullScreenButton
                    Button(L10n.cancel, action: model.onCancel).keyboardShortcut(.cancelAction)
                }
            }
        case .disconnected(let title, let message, let detail):
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 30)).foregroundStyle(.yellow)
                Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                Text(message).font(.callout).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 12) {
                    leaveFullScreenButton
                    Button(L10n.close, action: model.onClose).keyboardShortcut(.cancelAction)
                    Button(L10n.reconnect, action: model.onReconnect).keyboardShortcut(.defaultAction)
                }
                .padding(.top, 4)
            }
        }
    }

    @ViewBuilder private var leaveFullScreenButton: some View {
        if model.isFullScreen {
            Button(L10n.leaveFullScreen, action: model.onLeaveFullScreen)
                .help(L10n.leaveFullScreen + "  ⌃⌥⌘F")
        }
    }
}

// MARK: - Notices (non-blocking banners: shared folders, privacy, …)

@MainActor
final class NoticeModel: ObservableObject {
    struct Notice: Identifiable, Equatable {
        let id = UUID()
        var symbol: String
        var text: String
    }
    @Published var notices: [Notice] = []

    /// Adds a banner; it goes away by itself after `duration` seconds or when closed.
    func post(_ text: String, symbol: String = "exclamationmark.triangle.fill", duration: TimeInterval = 12) {
        guard !notices.contains(where: { $0.text == text }) else { return }
        let n = Notice(symbol: symbol, text: text)
        notices.append(n)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in self?.dismiss(n.id) }
    }

    func dismiss(_ id: UUID) { notices.removeAll { $0.id == id } }
}

struct NoticeView: View {
    @ObservedObject var model: NoticeModel

    var body: some View {
        VStack(spacing: 8) {
            ForEach(model.notices) { notice in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: notice.symbol).foregroundStyle(.orange)
                    Text(notice.text).font(.callout).fixedSize(horizontal: false, vertical: true)
                    Button { model.dismiss(notice.id) } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .focusable(false)
                        .help(L10n.dismiss)
                        .accessibilityLabel(L10n.dismiss)
                }
                .padding(10)
                .frame(maxWidth: 560)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(radius: 8)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: model.notices)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Credentials sheet

struct CredentialSheet: View {
    let prompt: CredentialPrompt
    let host: String
    let initialPassword: String
    let finish: (CredentialAnswer?) -> Void

    @State private var username: String
    @State private var domain: String
    @State private var password: String
    @State private var remember = false

    init(prompt: CredentialPrompt, host: String, initialPassword: String = "",
         finish: @escaping (CredentialAnswer?) -> Void) {
        self.prompt = prompt
        self.host = host
        self.initialPassword = initialPassword
        self.finish = finish
        _username = State(initialValue: prompt.username)
        _domain = State(initialValue: prompt.domain)
        _password = State(initialValue: initialPassword)
    }

    private var isPIN: Bool { prompt.kind == .smartcardPIN }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            Text(L10n.credentialsMessage(host)).font(.callout).foregroundStyle(.secondary)
            Form {
                if !isPIN {
                    TextField(L10n.username, text: $username)
                    TextField(L10n.domainOptional, text: $domain)
                }
                SecureField(isPIN ? L10n.pin : L10n.password, text: $password)
                if !isPIN {
                    Toggle(L10n.rememberInKeychain, isOn: $remember)
                }
            }
            .formStyle(.columns)
            HStack {
                Spacer()
                Button(L10n.cancel) { finish(nil) }.keyboardShortcut(.cancelAction)
                Button(L10n.connect) {
                    finish(CredentialAnswer(username: username, domain: domain, password: password,
                                            remember: remember))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!isPIN && username.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    private var title: String {
        switch prompt.kind {
        case .gateway: return L10n.gatewayCredentialsTitle
        case .smartcardPIN: return L10n.smartcardTitle
        default: return L10n.credentialsTitle
        }
    }
}

// MARK: - Certificate sheet

struct CertificateSheet: View {
    let cert: CertificatePrompt
    let finish: (CertDecision) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: cert.changed ? "exclamationmark.shield.fill" : "lock.trianglebadge.exclamationmark")
                    .font(.system(size: 30))
                    .foregroundStyle(cert.changed ? .red : .orange)
                VStack(alignment: .leading, spacing: 6) {
                    Text(cert.changed ? L10n.certChangedTitle : L10n.certTitle).font(.headline)
                    Text(cert.changed ? L10n.certChangedMessage(cert.host) : L10n.certMessage(cert.host))
                        .font(.callout)
                        .foregroundStyle(cert.changed ? Color.red : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 6) {
                row(L10n.certHost, cert.port == 3389 || cert.port == 0 ? cert.host : "\(cert.host):\(cert.port)")
                row(L10n.certSubject, cert.subject)
                row(L10n.certIssuer, cert.issuer)
                row(L10n.certFingerprint, cert.fingerprint, mono: true)
                if cert.changed, !cert.oldFingerprint.isEmpty {
                    row(L10n.certPreviousFingerprint, cert.oldFingerprint, mono: true)
                }
            }
            .padding(10)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Button(L10n.cancel) { finish(.reject) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(L10n.trustOnce) { finish(.trustOnce) }
                Button(L10n.trustAlways) { finish(.trustAlways) }
                    .keyboardShortcut(cert.changed ? nil : .defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    @ViewBuilder private func row(_ label: String, _ value: String, mono: Bool = false) -> some View {
        GridRow {
            Text(label).font(.caption).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value.isEmpty ? "—" : value)
                .font(mono ? .system(.caption, design: .monospaced) : .caption)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Swift-side mirror of `naru_cert_decision`.
enum CertDecision { case reject, trustOnce, trustAlways }

// MARK: - Connection HUD

@MainActor
final class HUDModel: ObservableObject {
    struct Row: Identifiable, Equatable {
        var id: String { key }
        var key: String
        var value: String
    }
    @Published var rows: [Row] = []
    @Published var engineRows: [Row] = []
}

struct HUDView: View {
    @ObservedObject var model: HUDModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(model.rows) { row in line(row) }
            if !model.engineRows.isEmpty {
                Divider().padding(.vertical, 2)
                ForEach(model.engineRows) { row in line(row) }
            }
        }
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(.white)
        .padding(8)
        .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .fixedSize()
        .allowsHitTesting(false)
    }

    private func line(_ row: HUDModel.Row) -> some View {
        HStack(spacing: 8) {
            Text(row.key).foregroundStyle(.white.opacity(0.65)).frame(width: 110, alignment: .leading)
            Text(row.value)
        }
    }
}

// MARK: - Accessibility hint (system shortcut capture)

struct AccessibilityHintView: View {
    let onOpenSettings: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "keyboard.badge.exclamationmark").foregroundStyle(.orange)
            Text(L10n.accessibilityHint).font(.callout).fixedSize(horizontal: false, vertical: true)
            Button(L10n.openSettings, action: onOpenSettings)
            Button(action: onDismiss) { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help(L10n.dismiss)
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .shadow(radius: 8)
        .frame(maxWidth: 560)
    }
}
