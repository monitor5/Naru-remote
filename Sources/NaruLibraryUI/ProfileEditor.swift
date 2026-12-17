import AppKit
import NaruModel
import SwiftUI
import VideoToolbox

enum EditorTab: String, CaseIterable, Identifiable {
    case general, display, devices, keyboard, performance, gateway, advanced
    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return L10n.tabGeneral
        case .display: return L10n.tabDisplay
        case .devices: return L10n.tabDevices
        case .keyboard: return L10n.tabKeyboard
        case .performance: return L10n.tabPerformance
        case .gateway: return L10n.tabGateway
        case .advanced: return L10n.tabAdvanced
        }
    }
}

/// Editable password that lives in the Keychain. The secret is never read to show it:
/// the field only says whether one is saved.
struct PasswordDraft {
    var hasSaved: Bool
    var typed = ""
    var cleared = false

    var change: PasswordChange {
        if !typed.isEmpty { return .set(typed) }
        if cleared { return .remove }
        return .keep
    }
}

/// The connection editor (a sheet on the library window). Works on a copy; Save commits.
struct ProfileEditorView: View {
    @ObservedObject var model: LibraryViewModel
    let request: EditorRequest

    @State private var profile: ConnectionProfile
    @State private var password: PasswordDraft
    @State private var gatewayPassword: PasswordDraft
    @State private var tagsText: String
    @State private var tab: EditorTab
    @State private var creatingGroup = false
    @State private var layoutIsCustom: Bool
    @State private var layoutHex: String
    @FocusState private var hostFocused: Bool

    init(model: LibraryViewModel, request: EditorRequest) {
        self.model = model
        self.request = request
        let profile = request.profile
        _profile = State(initialValue: profile)
        let saved = !request.isNew || model.store.contains(profile.id)
        _password = State(initialValue: PasswordDraft(
            hasSaved: saved && model.credentials.hasPassword(for: profile.id, kind: .desktop)))
        _gatewayPassword = State(initialValue: PasswordDraft(
            hasSaved: saved && model.credentials.hasPassword(for: profile.id, kind: .gateway)))
        _tagsText = State(initialValue: profile.tags.joined(separator: ", "))
        _tab = State(initialValue: request.tab)
        let preset = KeyboardLayouts.presets.contains { $0.id == profile.keyboard.remoteLayout }
        _layoutIsCustom = State(initialValue: !preset)
        _layoutHex = State(initialValue: preset ? "" : String(profile.keyboard.remoteLayout, radix: 16))
    }

    // MARK: Validation

    private var validationMessage: String? {
        if profile.host.trimmingCharacters(in: .whitespaces).isEmpty { return L10n.validationHost }
        if !QuickConnectParser.portRange.contains(profile.port) { return L10n.validationPort }
        if profile.display.sizing == .fixed,
           !(200...8192).contains(profile.display.fixedWidth) || !(200...8192).contains(profile.display.fixedHeight) {
            return L10n.validationSize
        }
        if layoutIsCustom, parsedLayout == nil { return L10n.validationLayout }
        if profile.display.monitorMode == .multi, profile.display.sizing == .followWindow,
           profile.display.monitors.isEmpty {
            return L10n.validationDisplays
        }
        if profile.gateway.enabled {
            if profile.gateway.host.trimmingCharacters(in: .whitespaces).isEmpty { return L10n.validationGatewayHost }
            if !QuickConnectParser.portRange.contains(profile.gateway.port) { return L10n.validationGatewayPort }
        }
        if creatingGroup, profile.group.trimmingCharacters(in: .whitespaces).isEmpty { return L10n.validationGroup }
        return nil
    }

    private var parsedLayout: UInt32? {
        var text = layoutHex.trimmingCharacters(in: .whitespaces).lowercased()
        if text.hasPrefix("0x") { text.removeFirst(2) }
        guard !text.isEmpty, text.count <= 8, let value = UInt32(text, radix: 16) else { return nil }
        return value
    }

    /// The profile as it would be saved.
    private var finalProfile: ConnectionProfile {
        var result = profile
        result.host = result.host.trimmingCharacters(in: .whitespacesAndNewlines)
        result.gateway.host = result.gateway.host.trimmingCharacters(in: .whitespacesAndNewlines)
        result.name = result.name.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<String>()
        result.tags = tagsText.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        if layoutIsCustom, let parsed = parsedLayout { result.keyboard.remoteLayout = parsed }
        result.redirection.folders = result.redirection.folders.filter { !$0.path.isEmpty }
        return result
    }

    // MARK: Body

    var body: some View {
        VStack(spacing: 0) {
            Picker(L10n.editorSection, selection: $tab) {
                ForEach(EditorTab.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 4)

            Group {
                switch tab {
                case .general: generalTab
                case .display: displayTab
                case .devices: devicesTab
                case .keyboard: keyboardTab
                case .performance: performanceTab
                case .gateway: gatewayTab
                case .advanced: advancedTab
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            HStack(spacing: 10) {
                if let message = validationMessage {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(message)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button(L10n.actionCancel, role: .cancel) { model.editor = nil }
                    .keyboardShortcut(.cancelAction)
                Button(request.isNew ? L10n.actionAdd : L10n.actionSave) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(validationMessage != nil)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(width: 660, height: 540)
        .onAppear {
            // A new connection starts at the address, not the (optional) name.
            guard request.isNew, request.profile.host.isEmpty else { return }
            DispatchQueue.main.async { hostFocused = true }
        }
    }

    private func save() {
        guard validationMessage == nil else { return }
        let result = finalProfile
        let gatewayChange: PasswordChange =
            result.gateway.useSessionCredentials && gatewayPassword.typed.isEmpty ? .keep : gatewayPassword.change
        model.commitEditor(result, password: password.change, gatewayPassword: gatewayChange)
    }

    // MARK: General

    private var groupChoices: [String] {
        var groups = model.store.groups
        let current = ConnectionStore.cleanGroup(request.profile.group)
        if !current.isEmpty, !groups.contains(current) { groups.append(current) }
        return groups
    }

    private static let newGroupTag = "\u{0}new-group"

    private var groupSelection: Binding<String> {
        Binding(
            get: { creatingGroup ? Self.newGroupTag : profile.group },
            set: { value in
                if value == Self.newGroupTag {
                    creatingGroup = true
                    profile.group = ""
                } else {
                    creatingGroup = false
                    profile.group = value
                }
            })
    }

    private var generalTab: some View {
        Form {
            Section {
                TextField(L10n.fieldName, text: $profile.name, prompt: Text(profile.host.isEmpty ? L10n.fieldNamePrompt : profile.host))
                TextField(L10n.fieldHost, text: $profile.host, prompt: Text(L10n.fieldHostPrompt))
                    .focused($hostFocused)
                PortField(title: L10n.fieldPort, value: $profile.port)
            }
            Section(L10n.sectionAccount) {
                TextField(L10n.fieldUsername, text: $profile.username, prompt: Text(L10n.fieldUsernamePrompt))
                TextField(L10n.fieldDomain, text: $profile.domain, prompt: Text(L10n.fieldOptional))
                PasswordRow(title: L10n.fieldPassword, draft: $password)
            }
            Section(L10n.sectionOrganise) {
                Picker(L10n.fieldGroup, selection: groupSelection) {
                    Text(L10n.groupNone).tag("")
                    ForEach(groupChoices, id: \.self) { group in
                        Text(group).tag(group)
                    }
                    Divider()
                    Text(L10n.actionNewGroupEllipsis).tag(Self.newGroupTag)
                }
                if creatingGroup {
                    TextField(L10n.fieldNewGroup, text: $profile.group, prompt: Text(L10n.groupNamePlaceholder))
                }
                TextField(L10n.fieldTags, text: $tagsText, prompt: Text(L10n.fieldTagsPrompt))
                Toggle(L10n.fieldFavorite, isOn: $profile.isFavorite)
            }
            Section(L10n.fieldNotes) {
                TextEditor(text: $profile.notes)
                    .font(.body)
                    .frame(minHeight: 54)
                    .accessibilityLabel(L10n.fieldNotes)
            }
        }
    }

    // MARK: Display

    private var displayTab: some View {
        Form {
            Section {
                Picker(L10n.fieldResolution, selection: $profile.display.sizing) {
                    Text(L10n.sizingFollow).tag(DisplaySettings.Sizing.followWindow)
                    Text(L10n.sizingFixed).tag(DisplaySettings.Sizing.fixed)
                }
                .pickerStyle(.radioGroup)
                if profile.display.sizing == .fixed {
                    Picker(L10n.fieldPreset, selection: Binding(
                        get: { DisplayPresets.id(profile.display.fixedWidth, profile.display.fixedHeight) },
                        set: { id in
                            if let size = DisplayPresets.size(id) {
                                profile.display.fixedWidth = size.0
                                profile.display.fixedHeight = size.1
                            }
                        })) {
                        ForEach(DisplayPresets.sizes, id: \.0) { width, height in
                            Text("\(String(width)) × \(String(height))").tag(DisplayPresets.id(width, height))
                        }
                        if DisplayPresets.size(DisplayPresets.id(profile.display.fixedWidth, profile.display.fixedHeight)) == nil {
                            Text(L10n.presetCustom).tag(DisplayPresets.id(profile.display.fixedWidth, profile.display.fixedHeight))
                        }
                    }
                    PortField(title: L10n.fieldWidth, value: $profile.display.fixedWidth)
                    PortField(title: L10n.fieldHeight, value: $profile.display.fixedHeight)
                } else {
                    Caption(L10n.sizingFollowCaption)
                }
                Toggle(L10n.fieldStartFullScreen, isOn: $profile.display.startFullScreen)
            }
            DisplaysSection(display: $profile.display, connectedOverride: DisplayInventory.override)
            Section {
                Toggle(isOn: $profile.display.useRetinaResolution) {
                    Text(L10n.fieldRetina)
                    Text(L10n.fieldRetinaCaption)
                }
                Toggle(isOn: $profile.display.adaptiveRetina) {
                    Text(L10n.fieldAdaptiveRetina)
                    Text(L10n.fieldAdaptiveRetinaCaption)
                }
                .disabled(!profile.display.useRetinaResolution || profile.display.sizing != .followWindow)
                Picker(L10n.fieldRemoteScale, selection: $profile.display.remoteScalePercent) {
                    Text(L10n.scaleAutomatic).tag(0)
                    ForEach(DisplayPresets.scales(including: profile.display.remoteScalePercent), id: \.self) { percent in
                        Text("\(percent) %").tag(percent)
                    }
                }
                Toggle(isOn: $profile.display.smoothScaling) {
                    Text(L10n.fieldSmoothScaling)
                    Text(L10n.fieldSmoothScalingCaption)
                }
                Picker(selection: $profile.display.largeDesktopPolicy) {
                    Text(L10n.largeDesktopNative).tag(DisplaySettings.LargeDesktopPolicy.nativeResolution)
                    Text(L10n.largeDesktopPreferH264).tag(DisplaySettings.LargeDesktopPolicy.preferH264)
                } label: {
                    Text(L10n.fieldLargeDesktop)
                    Text(L10n.fieldLargeDesktopCaption)
                }
            }
        }
    }

    // MARK: Devices & Audio

    private var devicesTab: some View {
        Form {
            Section {
                Toggle(L10n.fieldClipboard, isOn: $profile.redirection.clipboard)
                Toggle(L10n.fieldClipboardFiles, isOn: $profile.redirection.clipboardFiles)
                    .disabled(!profile.redirection.clipboard)
                Picker(L10n.fieldAudioOutput, selection: $profile.redirection.audioOutput) {
                    Text(L10n.audioLocal).tag(RedirectionSettings.AudioOutput.local)
                    Text(L10n.audioRemote).tag(RedirectionSettings.AudioOutput.remote)
                    Text(L10n.audioOff).tag(RedirectionSettings.AudioOutput.off)
                }
                Toggle(L10n.fieldMicrophone, isOn: $profile.redirection.microphone)
                Toggle(isOn: $profile.redirection.uncompressedAudio) {
                    Text(L10n.fieldUncompressedAudio)
                    Text(L10n.fieldUncompressedAudioCaption)
                }
                .disabled(profile.redirection.audioOutput != .local && !profile.redirection.microphone)
                Toggle(L10n.fieldCamera, isOn: $profile.redirection.camera)
                Toggle(L10n.fieldPrinters, isOn: $profile.redirection.printers)
                Toggle(L10n.fieldSmartCards, isOn: $profile.redirection.smartCards)
            }
            Section {
                if profile.redirection.folders.isEmpty {
                    Caption(L10n.foldersEmpty)
                }
                let windowsNames = ConnectionArguments.driveNames(for: profile.redirection.folders)
                ForEach(Array($profile.redirection.folders.enumerated()), id: \.element.id) { index, $folder in
                    let problem = ConnectionArguments.problem(with: folder)
                    HStack(spacing: 8) {
                        Image(systemName: problem == nil ? "folder" : "exclamationmark.triangle.fill")
                            .foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.yellow))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            TextField(L10n.fieldFolderName, text: $folder.name)
                                .labelsHidden()
                                .textFieldStyle(.plain)
                            Text((folder.path as NSString).abbreviatingWithTildeInPath)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let problem {
                                Text(Self.folderProblemText(problem))
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            } else if index < windowsNames.count, windowsNames[index] != folder.name {
                                Text(L10n.folderWindowsName(windowsNames[index]))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button {
                            profile.redirection.folders.removeAll { $0.id == folder.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help(L10n.actionRemoveFolder)
                        .accessibilityLabel(L10n.actionRemoveFolder)
                    }
                }
                HStack {
                    Spacer()
                    Menu {
                        Button(L10n.folderQuickHome) { addSharedFolder(FileManager.default.homeDirectoryForCurrentUser) }
                        Button(L10n.folderQuickDesktop) { addKnownDirectory(FileManager.SearchPathDirectory.desktopDirectory) }
                        Button(L10n.folderQuickDocuments) { addKnownDirectory(FileManager.SearchPathDirectory.documentDirectory) }
                        Button(L10n.folderQuickDownloads) { addKnownDirectory(FileManager.SearchPathDirectory.downloadsDirectory) }
                    } label: {
                        Text(L10n.actionAddFolderEllipsis)
                    } primaryAction: {
                        addFolders()
                    }
                    .fixedSize()
                }
                Toggle(L10n.fieldExternalDrives, isOn: $profile.redirection.externalDrives)
                    .help(L10n.externalDrivesHelp)
            } header: {
                Text(L10n.sectionSharedFolders)
            } footer: {
                Caption(L10n.foldersCaption, footer: true)
            }
            USBRedirectionSection(settings: $profile.usb)
        }
    }

    private func addFolders() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = L10n.actionShare
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            addSharedFolder(url)
        }
    }

    private func addKnownDirectory(_ directory: FileManager.SearchPathDirectory) {
        guard let url = FileManager.default.urls(for: directory, in: .userDomainMask).first else { return }
        addSharedFolder(url)
    }

    private func addSharedFolder(_ url: URL) {
        let path = url.standardizedFileURL.path
        guard !profile.redirection.folders.contains(where: { $0.path == path }) else { return }
        let name = ConnectionArguments.sanitizedDriveName(url.lastPathComponent)
        profile.redirection.folders.append(SharedFolder(name: name.isEmpty ? "Mac" : name, path: path))
        // Read the folder once now: if macOS protects it (Desktop, Documents, Downloads, external
        // or network volumes), its privacy prompt appears here, next to the choice, instead of
        // later in the middle of a remote session when the server first opens the drive.
        DispatchQueue.global(qos: .userInitiated).async {
            _ = try? FileManager.default.contentsOfDirectory(atPath: path)
        }
    }

    private static func folderProblemText(_ problem: ConnectionArguments.SharedFolderProblem) -> String {
        switch problem {
        case .missing: return L10n.folderMissing
        case .notAFolder: return L10n.folderNotAFolder
        case .unsupportedPath: return L10n.folderUnsupportedPath
        }
    }

    // MARK: Keyboard

    private var keyboardTab: some View {
        Form {
            Section {
                Picker(L10n.fieldCommandKey, selection: $profile.keyboard.commandKey) {
                    ForEach(KeyboardSettings.CommandKey.allCases, id: \.self) { mode in
                        Text(L10n.commandKeyTitle(mode)).tag(mode)
                    }
                }
                Caption(L10n.commandKeyCaption(profile.keyboard.commandKey))
            }
            Section(L10n.sectionKorean) {
                Picker(L10n.fieldHangulKey, selection: $profile.keyboard.hangulKey) {
                    ForEach(KeyboardSettings.IMEKeySource.allCases, id: \.self) { source in
                        Text(L10n.imeSourceTitle(source)).tag(source)
                    }
                }
                Picker(L10n.fieldHanjaKey, selection: $profile.keyboard.hanjaKey) {
                    ForEach(KeyboardSettings.IMEKeySource.allCases, id: \.self) { source in
                        Text(L10n.imeSourceTitle(source)).tag(source)
                    }
                }
                Toggle(isOn: $profile.keyboard.koreanKeyboardType) {
                    Text(L10n.fieldKoreanKeyboard)
                    Text(L10n.fieldKoreanKeyboardCaption)
                }
                Toggle(isOn: $profile.keyboard.useMacInputMethod) {
                    Text(L10n.fieldMacInputMethod)
                    Text(L10n.fieldMacInputMethodCaption)
                }
            }
            Section {
                Toggle(isOn: $profile.keyboard.captureSystemShortcuts) {
                    Text(L10n.fieldCaptureShortcuts)
                    Text(L10n.fieldCaptureShortcutsCaption)
                }
                Picker(L10n.fieldRemoteLayout, selection: Binding(
                    get: { layoutIsCustom ? KeyboardLayouts.customTag : Int64(profile.keyboard.remoteLayout) },
                    set: { tag in
                        if tag == KeyboardLayouts.customTag {
                            layoutIsCustom = true
                            if layoutHex.isEmpty, profile.keyboard.remoteLayout != 0 {
                                layoutHex = String(profile.keyboard.remoteLayout, radix: 16)
                            }
                        } else {
                            layoutIsCustom = false
                            profile.keyboard.remoteLayout = UInt32(tag)
                        }
                    })) {
                    ForEach(KeyboardLayouts.presets) { preset in
                        Text(preset.title).tag(Int64(preset.id))
                    }
                    Divider()
                    Text(L10n.layoutCustom).tag(KeyboardLayouts.customTag)
                }
                if layoutIsCustom {
                    TextField(L10n.fieldLayoutHex, text: $layoutHex, prompt: Text("0x412"))
                        .font(.body.monospaced())
                }
            }
        }
    }

    // MARK: Performance

    private var performanceTab: some View {
        Form {
            Section {
                Picker(L10n.fieldCodec, selection: $profile.performance.codec) {
                    ForEach(PerformanceSettings.Codec.allCases, id: \.self) { codec in
                        Text(L10n.codecTitle(codec)).tag(codec)
                    }
                }
                Picker(L10n.fieldNetwork, selection: $profile.performance.network) {
                    ForEach(PerformanceSettings.Network.allCases, id: \.self) { network in
                        Text(L10n.networkTitle(network)).tag(network)
                    }
                }
            }
            Section(L10n.sectionExperience) {
                Toggle(L10n.fieldWallpaper, isOn: $profile.performance.wallpaper)
                Toggle(L10n.fieldFontSmoothing, isOn: $profile.performance.fontSmoothing)
                Toggle(L10n.fieldThemes, isOn: $profile.performance.themes)
                Toggle(L10n.fieldMenuAnimations, isOn: $profile.performance.menuAnimations)
                Toggle(L10n.fieldWindowDrag, isOn: $profile.performance.windowDrag)
                Toggle(L10n.fieldDesktopComposition, isOn: $profile.performance.desktopComposition)
            }
            Section {
                Picker(selection: $profile.performance.frameInterpolation) {
                    Text(L10n.interpolationOff).tag(PerformanceSettings.FrameInterpolation.off)
                    Text(L10n.interpolationAuto).tag(PerformanceSettings.FrameInterpolation.auto)
                    Text("2×").tag(PerformanceSettings.FrameInterpolation.x2)
                    Text("3×").tag(PerformanceSettings.FrameInterpolation.x3)
                    Text("4×").tag(PerformanceSettings.FrameInterpolation.x4)
                } label: {
                    Text(L10n.fieldInterpolation)
                    Text(L10n.fieldInterpolationCaption)
                }
                if let note = frameInterpolationUnavailableNote { Caption(note) }
            }
            // UDP toggle lives in this section now, with its caveat (optimizer.md).
            RemotePCOptimizationSection(profile: $profile)
        }
    }

    // MARK: Gateway

    private var gatewayTab: some View {
        Form {
            Section {
                Toggle(L10n.fieldUseGateway, isOn: $profile.gateway.enabled)
            }
            Section {
                TextField(L10n.fieldGatewayHost, text: $profile.gateway.host, prompt: Text(L10n.fieldGatewayHostPrompt))
                PortField(title: L10n.fieldPort, value: $profile.gateway.port)
                Picker(L10n.fieldTransport, selection: $profile.gateway.transport) {
                    Text(L10n.transportAuto).tag(GatewaySettings.Transport.auto)
                    Text("HTTP").tag(GatewaySettings.Transport.http)
                    Text("RPC").tag(GatewaySettings.Transport.rpc)
                }
                Toggle(isOn: $profile.gateway.bypassWhenDirect) {
                    Text(L10n.fieldBypassGateway)
                    Text(L10n.fieldBypassGatewayCaption)
                }
            }
            .disabled(!profile.gateway.enabled)
            Section(L10n.sectionGatewayAccount) {
                Toggle(L10n.fieldGatewaySameCredentials, isOn: $profile.gateway.useSessionCredentials)
                if !profile.gateway.useSessionCredentials {
                    TextField(L10n.fieldUsername, text: $profile.gateway.username)
                    TextField(L10n.fieldDomain, text: $profile.gateway.domain, prompt: Text(L10n.fieldOptional))
                    PasswordRow(title: L10n.fieldPassword, draft: $gatewayPassword)
                }
            }
            .disabled(!profile.gateway.enabled)
        }
    }

    // MARK: Advanced

    private var advancedTab: some View {
        Form {
            Section {
                Picker(L10n.fieldCertificate, selection: $profile.security.certificatePolicy) {
                    Text(L10n.certificateAsk).tag(SecuritySettings.CertificatePolicy.ask)
                    Text(L10n.certificateIgnore).tag(SecuritySettings.CertificatePolicy.ignore)
                }
                if profile.security.certificatePolicy == .ignore {
                    Label(L10n.certificateIgnoreWarning, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.callout)
                }
                Toggle(isOn: $profile.security.adminSession) {
                    Text(L10n.fieldAdminSession)
                    Text(L10n.fieldAdminSessionCaption)
                }
                Toggle(isOn: $profile.security.restrictedAdmin) {
                    Text(L10n.fieldRestrictedAdmin)
                    Text(L10n.fieldRestrictedAdminCaption)
                }
            }
            Section {
                Toggle(L10n.fieldAutoReconnect, isOn: $profile.security.autoReconnect)
                LabeledContent(L10n.fieldMaxRetries) {
                    HStack(spacing: 6) {
                        Text(String(profile.security.autoReconnectMaxRetries))
                            .monospacedDigit()
                        Stepper(L10n.fieldMaxRetries, value: $profile.security.autoReconnectMaxRetries, in: 1...100)
                            .labelsHidden()
                    }
                }
                .disabled(!profile.security.autoReconnect)
            }
            Section { // colour (hdr.md 3.4): never changes anything against Windows today
                Picker(selection: $profile.display.hdr) {
                    Text(L10n.hdrAuto).tag(DisplaySettings.HDRMode.auto)
                    Text(L10n.hdrOff).tag(DisplaySettings.HDRMode.off)
                } label: {
                    Text(L10n.fieldHDR)
                    Text(DisplaySettings.HDRMode.presentationAvailable
                         ? L10n.fieldHDRCaptionEDR : L10n.fieldHDRCaptionSDROnly)
                }
            }
            Section {
                TextEditor(text: $profile.extraArguments)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    .frame(minHeight: 48)
                    .accessibilityLabel(L10n.sectionExtraArguments)
            } header: {
                Text(L10n.sectionExtraArguments)
            } footer: {
                Caption(L10n.extraArgumentsCaption, footer: true)
            }
            Section(L10n.sectionEffectiveOptions) {
                Text(ConnectionArguments.build(for: finalProfile).joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

// MARK: - Small pieces

/// Frame interpolation uses VideoToolbox low-latency frame interpolation (macOS 26+, Apple
/// silicon): nil when available, else the note shown under the setting.
var frameInterpolationUnavailableNote: String? {
    if #available(macOS 26.0, *) {
        return VTLowLatencyFrameInterpolationConfiguration.isSupported ? nil : L10n.interpolationUnsupported
    }
    return L10n.interpolationNeedsOS
}

struct Caption: View {
    let text: String
    /// Section footers are inset to line up with the section header and row content.
    var footer = false
    init(_ text: String, footer: Bool = false) {
        self.text = text
        self.footer = footer
    }

    var body: some View {
        // Leading-aligned like System Settings (grouped-form footers default to trailing).
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, footer ? 10 : 0)
    }
}

/// A number field without grouping separators ("3389", not "3,389").
struct PortField: View {
    let title: String
    @Binding var value: Int

    var body: some View {
        TextField(title, value: $value, format: .number.grouping(.never))
            .monospacedDigit()
    }
}

struct PasswordRow: View {
    let title: String
    @Binding var draft: PasswordDraft

    private var prompt: String {
        if draft.hasSaved && !draft.cleared { return L10n.passwordSavedPrompt }
        if draft.cleared { return L10n.passwordWillRemovePrompt }
        return L10n.passwordAskPrompt
    }

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                SecureField(title, text: $draft.typed, prompt: Text(prompt))
                    .labelsHidden()
                if draft.hasSaved && !draft.cleared && draft.typed.isEmpty {
                    Label(L10n.passwordSaved, systemImage: "checkmark.seal.fill")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.green)
                        .help(L10n.passwordSavedHelp)
                        .accessibilityLabel(L10n.passwordSavedHelp)
                }
                if (draft.hasSaved && !draft.cleared) || !draft.typed.isEmpty {
                    Button(L10n.actionClear) {
                        draft.typed = ""
                        draft.cleared = draft.hasSaved
                    }
                    .help(L10n.passwordClearHelp)
                } else if draft.cleared {
                    Button(L10n.actionUndo) { draft.cleared = false }
                }
            }
        }
    }
}

enum DisplayPresets {
    static let sizes: [(Int, Int)] = [
        (1280, 720), (1280, 800), (1366, 768), (1440, 900), (1600, 900), (1680, 1050),
        (1920, 1080), (1920, 1200), (2560, 1440), (2560, 1600), (3440, 1440), (3840, 2160),
    ]

    static func id(_ width: Int, _ height: Int) -> Int { width * 100_000 + height }

    static func size(_ id: Int) -> (Int, Int)? {
        sizes.first { Self.id($0.0, $0.1) == id }
    }

    static func scales(including current: Int) -> [Int] {
        var values = [100, 125, 150, 175, 200, 250, 300]
        if current != 0, !values.contains(current) {
            values.append(current)
            values.sort()
        }
        return values
    }
}

struct KeyboardLayoutPreset: Identifiable {
    let id: UInt32
    let title: String
}

enum KeyboardLayouts {
    static let customTag: Int64 = -1

    static var presets: [KeyboardLayoutPreset] {
        [
            KeyboardLayoutPreset(id: 0, title: L10n.layoutAutomatic),
            KeyboardLayoutPreset(id: 0x412, title: L10n.layoutNamed("Korean", 0x412)),
            KeyboardLayoutPreset(id: 0x409, title: L10n.layoutNamed("US", 0x409)),
            KeyboardLayoutPreset(id: 0x411, title: L10n.layoutNamed("Japanese", 0x411)),
            KeyboardLayoutPreset(id: 0x809, title: L10n.layoutNamed("UK", 0x809)),
            KeyboardLayoutPreset(id: 0x407, title: L10n.layoutNamed("German", 0x407)),
            KeyboardLayoutPreset(id: 0x40C, title: L10n.layoutNamed("French", 0x40C)),
        ]
    }
}

extension ConnectionArguments {
    /// Same rule FreeRDP's drive names follow (see `sanitizedDriveName`), reachable here.
    static func sanitizedName(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        let cleaned = name.unicodeScalars.filter { allowed.contains($0) }
        return String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespaces)
    }
}
