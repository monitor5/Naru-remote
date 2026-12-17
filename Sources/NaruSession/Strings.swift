import Foundation

/// Every user-visible string of the session layer, in one place (Korean is added later
/// through the app's string catalog; keys are the English text).
enum L10n {
    // Window title / phases
    static let connecting = String(localized: "Connecting…")
    static let reconnecting = String(localized: "Reconnecting…")
    static let disconnected = String(localized: "Disconnected")
    static func connectingTo(_ host: String) -> String { String(localized: "Connecting to \(host)…") }
    static func titleWithState(_ name: String, _ state: String) -> String { "\(name) — \(state)" }

    // Overlay buttons
    static let cancel = String(localized: "Cancel")
    static let close = String(localized: "Close")
    static let reconnect = String(localized: "Reconnect")
    static let connect = String(localized: "Connect")

    // Disconnect reasons
    static let authFailedTitle = String(localized: "Sign-in failed")
    static let authFailedMessage = String(localized: "The user name or password was not accepted by the remote computer.")
    static let accessDeniedMessage = String(localized: "Your account is not allowed to sign in to this computer remotely.")
    static let passwordExpiredMessage = String(localized: "The password has expired or must be changed before signing in.")
    static let networkTitle = String(localized: "Can’t reach the remote computer")
    static func networkMessage(_ host: String) -> String {
        String(localized: "Check that \(host) is turned on, reachable on the network and that remote access is enabled.")
    }
    static let dnsMessage = String(localized: "The computer name could not be found.")
    static let tlsMessage = String(localized: "A secure connection could not be established (the certificate was rejected or TLS failed).")
    static let connectionLostTitle = String(localized: "Connection lost")
    static let connectionLostMessage = String(localized: "The connection to the remote computer ended unexpectedly.")
    static let otherUserTitle = String(localized: "Another user connected")
    static let otherUserMessage = String(localized: "Someone signed in to the remote computer from another device, which ended this session.")
    static let loggedOffTitle = String(localized: "Signed out")
    static let loggedOffMessage = String(localized: "The session was signed out on the remote computer.")
    static let adminDisconnectTitle = String(localized: "Disconnected by the server")
    static let adminDisconnectMessage = String(localized: "An administrator or the remote computer ended the session.")
    static let idleTitle = String(localized: "Session timed out")
    static let idleMessage = String(localized: "The session was idle for too long and the server disconnected it.")
    static let serverDeniedTitle = String(localized: "Connection refused")
    static let serverDeniedMessage = String(localized: "The remote computer refused the connection.")
    static let bootingMessage = String(localized: "The remote computer is still starting up. Try again in a moment.")
    static let genericTitle = String(localized: "Disconnected")
    static let startFailed = String(localized: "The connection could not be started.")
    static func technicalDetail(_ text: String) -> String { String(localized: "Details: \(text)") }

    // Credentials sheet
    static let credentialsTitle = String(localized: "Sign in")
    static func credentialsMessage(_ host: String) -> String { String(localized: "Enter your credentials for \(host).") }
    static let gatewayCredentialsTitle = String(localized: "Sign in to the Remote Desktop Gateway")
    static let smartcardTitle = String(localized: "Smart card PIN")
    static let username = String(localized: "User name")
    static let domain = String(localized: "Domain")
    static let domainOptional = String(localized: "Domain (optional)")
    static let password = String(localized: "Password")
    static let pin = String(localized: "PIN")
    static let rememberInKeychain = String(localized: "Remember in Keychain")

    // Certificate sheet
    static let certTitle = String(localized: "Verify the remote computer’s identity")
    static func certMessage(_ host: String) -> String {
        String(localized: "The certificate of \(host) could not be verified. Only continue if you trust this computer.")
    }
    static let certChangedTitle = String(localized: "The certificate has changed")
    static func certChangedMessage(_ host: String) -> String {
        String(localized: "\(host) presented a different certificate than the one you trusted before. This can mean the server was reinstalled — or that someone is intercepting the connection.")
    }
    static let certHost = String(localized: "Host")
    static let certSubject = String(localized: "Subject")
    static let certIssuer = String(localized: "Issuer")
    static let certFingerprint = String(localized: "SHA-256")
    static let certPreviousFingerprint = String(localized: "Previous SHA-256")
    static let trustAlways = String(localized: "Trust Always")
    static let trustOnce = String(localized: "Trust Once")

    // Actions menu (title bar)
    static let actionsMenu = String(localized: "Session")
    static let toggleFullScreen = String(localized: "Toggle Full Screen")
    static let disconnect = String(localized: "Disconnect")
    static let showLibrary = String(localized: "Show Connections")
    static let toggleHUD = String(localized: "Show Connection Info")
    static let reconnectNow = String(localized: "Reconnect")

    // Unstable connection (reconnect storm)
    static let unstableTitle = String(localized: "The connection keeps dropping")
    static let unstableMessage = String(localized: "The connection keeps closing right after it reconnects. Someone may be signing in to this account from another device.")
    static let unstableReconnecting = String(localized: "The connection is unstable. Reconnecting…")
    static func unstableRetry(_ seconds: Int) -> String {
        String(localized: "The connection was closed again right after reconnecting. Retrying in \(seconds) s.")
    }
    // link liveness (liveness.md): the engine's reconnect statuses
    static let waitingForNetwork = String(localized: "No network. Waiting for it to come back…")
    static func reconnectAttempt(_ n: Int) -> String {
        String(localized: "Reconnecting… (attempt \(n))")
    }
    static func reconnectNextAttempt(_ seconds: Int) -> String {
        String(localized: "Reconnecting… Next attempt in \(seconds) s.")
    }
    static let hudLink = String(localized: "Link")

    // Full screen / connection bar / pre-connect notices
    static let leaveFullScreen = String(localized: "Leave Full Screen")
    static func folderNotShared(_ name: String, _ reason: String) -> String {
        String(localized: "Not shared: \(name) — \(reason)")
    }
    static let folderMissing = String(localized: "folder not found")
    static let folderNotAFolder = String(localized: "not a folder")
    static let folderUnsupportedPath = String(localized: "the path contains a double quote")
    static let microphoneDenied = String(localized: "Microphone access is off for Naru, so the remote computer can’t use your microphone. Turn it on in System Settings › Privacy & Security › Microphone.")
    static let cameraDenied = String(localized: "Camera access is off for Naru, so the remote computer can’t use your camera. Turn it on in System Settings › Privacy & Security › Camera.")
    static let monitorLayoutUnavailable = String(localized: "This connection uses one window. Choose a monitor layout in the connection’s Display settings.")
    static let keyboardReleased = String(localized: "⌘Tab and other Mac shortcuts stay on this Mac until you click the session.")

    // Multi-monitor and display-mode switches
    static let switchingDisplayMode = String(localized: "Switching display mode…")
    /// Codec recovery: the picture stopped (graphics channel closed / decoding kept failing).
    static let pictureStalledReconnecting = String(localized: "Picture stalled — reconnecting…")
    static let serverSingleMonitor = String(localized: "The remote computer shows only one display, so the session uses one window.")
    static let multiNeedsDisplays = String(localized: "The monitor layout needs at least two of its displays. Connect a display or change the layout in the connection’s Display settings.")
    static let displaysChangedOneWindow = String(localized: "Displays changed: fewer than two displays of the monitor layout are left, so the session uses one window.")
    static let monitorLayoutRefused = String(localized: "The monitor layout could not be applied.")
    static func monitorNumber(_ n: Int) -> String { String(localized: "Monitor \(n)") }
    static func monitorDisplayAbsent(_ name: String) -> String {
        String(localized: "\(name) is not connected — its monitor is left out until it is back.")
    }
    static func monitorWindowMovedToMain(_ name: String) -> String {
        String(localized: "\(name) is not connected — its window opens on the main display.")
    }
    static func monitorsTruncated(_ n: Int) -> String {
        String(localized: "The remote computer allows \(n) monitors; the other windows were closed.")
    }

    // Accessibility hint
    static let accessibilityHint = String(localized: "To send ⌘Tab, ⌘Space and other system shortcuts to the remote computer, allow Naru in Accessibility settings.")
    static let openSettings = String(localized: "Open Settings…")
    static let dismiss = String(localized: "Dismiss")

    // HUD
    static let hudPresented = String(localized: "Presented")
    static let hudRemoteUpdates = String(localized: "Remote updates")
    static let hudResolution = String(localized: "Remote size")
    static let hudLastFrame = String(localized: "Last frame")
    static let hudUpload = String(localized: "Upload")
    static let hudDrawable = String(localized: "View")
    static let hudDisplay = String(localized: "Display")
    static let hudState = String(localized: "State")
    static let hudNever = String(localized: "never")
    static let hudTransport = String(localized: "Transport")
    static let hudCodec = String(localized: "Graphics")
    static let hudHardwareDecode = String(localized: "HW decode")
    static let hudRTT = String(localized: "RTT")
    static let hudBandwidth = String(localized: "Bandwidth")
    static let hudReceived = String(localized: "Received")
    static let hudFramesDecoded = String(localized: "Frames decoded")
    static let hudSecurity = String(localized: "Security")
    static let hudDecodeRate = String(localized: "Decode")
    static let hudBitrate = String(localized: "Bitrate")
    static let hudReconnects = String(localized: "Reconnects")
    static let hudAudio = String(localized: "Audio")
    static let hudServer = String(localized: "Server")
    static let hudNoH264AtThisSize = String(localized: "H.264 unavailable at this size (above 4096×2304)")
    static let hudPerViewFPS = String(localized: "Per window fps/Hz")
    static let hudDisplays = String(localized: "Monitors")
    static let hudLayout = String(localized: "Layout")
    static let hudDesktopTextures = String(localized: "Desktop")
    static let hudColour = String(localized: "Colour")
    static let hudHDRDisplay = String(localized: "HDR display")
    static let yes = String(localized: "Yes")
    static let no = String(localized: "No")
}
