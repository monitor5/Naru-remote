import Foundation
import NaruCore

/// Every user-visible string of the library UI, in one place. English is the built-in
/// value. Lookup order: a `Localizable.strings` in the app bundle (e.g. `ko.lproj`) by key,
/// then the built-in Korean table (`KoreanStrings`) when Korean is the user's preferred
/// language, then English.
enum L10n {
    private static let missing = "\u{1}naru-missing\u{1}"

    /// True when the user prefers Korean over English (System Settings ▸ Language, or
    /// `-AppleLanguages (ko)` on the command line).
    static let prefersKorean: Bool = {
        Bundle.preferredLocalizations(from: ["en", "ko"], forPreferences: Locale.preferredLanguages).first == "ko"
    }()

    /// Locale for dates and numbers in the UI, matching the language of the strings.
    static var locale: Locale {
        prefersKorean ? Locale(identifier: "ko_KR") : Locale.current
    }

    static func tr(_ key: String, _ english: String) -> String {
        let bundled = Bundle.main.localizedString(forKey: key, value: missing, table: nil)
        if bundled != missing { return bundled }
        if prefersKorean, let korean = KoreanStrings.table[key] ?? HostTuningKorean.table[key] { return korean }
        return english
    }

    static func tr(_ key: String, _ english: String, _ arguments: CVarArg...) -> String {
        String(format: tr(key, english), locale: locale, arguments: arguments)
    }

    // MARK: Actions
    static var actionOK: String { tr("action.ok", "OK") }
    static var actionCancel: String { tr("action.cancel", "Cancel") }
    static var actionDelete: String { tr("action.delete", "Delete") }
    static var actionCreate: String { tr("action.create", "Create") }
    static var actionRename: String { tr("action.rename", "Rename") }
    static var actionImport: String { tr("action.import", "Import") }
    static var actionExport: String { tr("action.export", "Export") }
    static var actionDeleteGroup: String { tr("action.deleteGroup", "Delete Group") }

    // MARK: List columns
    static var columnName: String { tr("column.name", "Name") }
    static var columnAddress: String { tr("column.address", "Address") }
    static var columnUser: String { tr("column.user", "User") }
    static var columnGroup: String { tr("column.group", "Group") }
    static var columnLastConnected: String { tr("column.lastConnected", "Last Connected") }

    // MARK: Alerts
    static var alertNoSessionLayerTitle: String { tr("alert.noSession.title", "Can't open a session") }
    static var alertNoSessionLayerMessage: String {
        tr("alert.noSession.message", "The remote desktop engine is not available in this build.")
    }
    static var alertKeychainTitle: String { tr("alert.keychain.title", "The password could not be saved to the Keychain") }

    // MARK: Delete / duplicate
    static func deleteOneTitle(_ name: String) -> String { tr("delete.one.title", "Delete “%@”?", name) }
    static func deleteManyTitle(_ count: Int) -> String { tr("delete.many.title", "Delete %lld connections?", count) }
    static var deleteMessage: String {
        tr("delete.message", "Saved passwords are removed from the Keychain as well. This cannot be undone.")
    }
    static var copySuffix: String { tr("duplicate.suffix", " copy") }

    // MARK: Groups
    static var newGroupTitle: String { tr("group.new.title", "New Group") }
    static var newGroupMessage: String { tr("group.new.message", "Groups are folders in the sidebar.") }
    static var renameGroupTitle: String { tr("group.rename.title", "Rename Group") }
    static var groupNamePlaceholder: String { tr("group.name.placeholder", "Group name") }
    static func deleteGroupTitle(_ name: String) -> String { tr("group.delete.title", "Delete the group “%@”?", name) }
    static func deleteGroupMessage(_ count: Int) -> String {
        tr("group.delete.message", "Its %lld connection(s) are kept and become ungrouped.", count)
    }

    // MARK: Import / export
    static var importPanelMessage: String { tr("import.panel.message", "Choose .rdp files to import") }
    static func importNotRDP(_ file: String) -> String { tr("import.notRDP", "“%@” is not an .rdp file.", file) }
    static func importFailed(_ file: String, _ reason: String) -> String {
        tr("import.failed", "Could not read “%@”: %@", file, reason)
    }
    static func importNoAddress(_ file: String) -> String {
        tr("import.noAddress", "“%@” names no computer to connect to; skipped.", file)
    }
    static func importReused(_ name: String) -> String {
        tr("import.reused", "Using the existing connection “%@”.", name)
    }
    static func importSummary(_ name: String, _ recognized: Int, _ unknown: Int) -> String {
        tr("import.summary", "Imported “%@”: %lld settings applied, %lld unsupported ignored.", name, recognized, unknown)
    }
    static var importRemarkKeyboardHook: String {
        tr("import.remark.keyboardHook", "The file asks to send system shortcuts to the remote; turn on “Capture system shortcuts” in Keyboard to do that.")
    }
    static var importRemarkGatewaySmartCard: String {
        tr("import.remark.gatewaySmartCard", "Smart card sign-in to the gateway is not supported.")
    }
    static var importRemarkDrives: String {
        tr("import.remark.drives", "Windows drive redirection was noted; add shared folders in Devices & Audio.")
    }
    static func importRemarkUnsafeValue(_ key: String) -> String {
        tr("import.remark.unsafeValue", "The value of “%@” was ignored because it contains a comma.", key)
    }
    static func importNoteDrives(_ drives: String) -> String {
        tr("import.note.drives", "The imported .rdp file redirected drives: %@ (add shared folders manually).", drives)
    }
    static func exportFolderMessage(_ count: Int) -> String {
        tr("export.folder.message", "Choose a folder for %lld .rdp files", count)
    }
    static func exportFailedTitle(_ name: String) -> String { tr("export.failed.title", "Could not export “%@”", name) }
    static func exportDone(_ count: Int) -> String { tr("export.done", "Exported %lld .rdp file(s).", count) }

    // MARK: More actions
    static var actionAdd: String { tr("action.add", "Add") }
    static var actionSave: String { tr("action.save", "Save") }
    static var actionClear: String { tr("action.clear", "Clear") }
    static var actionUndo: String { tr("action.undo", "Undo") }
    static var actionDismiss: String { tr("action.dismiss", "Dismiss") }
    static var actionShare: String { tr("action.share", "Share") }
    static var actionConnect: String { tr("action.connect", "Connect") }
    static var actionConnectNewWindow: String { tr("action.connectNewWindow", "Connect in New Window") }
    static var actionEdit: String { tr("action.edit", "Edit") }
    static var actionEditEllipsis: String { tr("action.editEllipsis", "Edit…") }
    static var actionDuplicate: String { tr("action.duplicate", "Duplicate") }
    static var actionFavorite: String { tr("action.favorite", "Add to Favourites") }
    static var actionUnfavorite: String { tr("action.unfavorite", "Remove from Favourites") }
    static var actionMoveToGroup: String { tr("action.moveToGroup", "Move to Group") }
    static var actionCopyAddress: String { tr("action.copyAddress", "Copy Address") }
    static var actionExportEllipsis: String { tr("action.exportEllipsis", "Export .rdp…") }
    static var actionDeleteEllipsis: String { tr("action.deleteEllipsis", "Delete…") }
    static var actionNewConnection: String { tr("action.newConnection", "New Connection") }
    static var actionNewConnectionEllipsis: String { tr("action.newConnectionEllipsis", "New Connection…") }
    static var actionImportEllipsis: String { tr("action.importEllipsis", "Import .rdp Files…") }
    static var actionNewGroup: String { tr("action.newGroup", "New Group") }
    static var actionNewGroupEllipsis: String { tr("action.newGroupEllipsis", "New Group…") }
    static var actionRenameEllipsis: String { tr("action.renameEllipsis", "Rename…") }
    static var actionDeleteGroupEllipsis: String { tr("action.deleteGroupEllipsis", "Delete Group…") }
    static var actionAddFolderEllipsis: String { tr("action.addFolderEllipsis", "Add Folder…") }
    static var actionRemoveFolder: String { tr("action.removeFolder", "Remove shared folder") }
    static var helpEdit: String { tr("help.edit", "Edit the selected connection (⌘I)") }
    static var helpNewConnection: String { tr("help.newConnection", "New connection (⌘N)") }

    // MARK: Sorting
    static var sortBy: String { tr("sort.by", "Sort By") }
    static var sortAscending: String { tr("sort.ascending", "Ascending") }
    static var sortDescending: String { tr("sort.descending", "Descending") }

    // MARK: Sidebar
    static var sidebarAll: String { tr("sidebar.all", "All Connections") }
    static var sidebarFavorites: String { tr("sidebar.favorites", "Favourites") }
    static var sidebarRecents: String { tr("sidebar.recents", "Recents") }
    static var sidebarGroups: String { tr("sidebar.groups", "Groups") }
    static var sidebarUngrouped: String { tr("sidebar.ungrouped", "Ungrouped") }
    static var sidebarNoGroups: String { tr("sidebar.noGroups", "Drag connections onto a group to file them.") }
    static var sidebarTags: String { tr("sidebar.tags", "Tags") }
    static var groupNone: String { tr("group.none", "None") }

    // MARK: Quick connect
    static var quickFieldPlaceholder: String {
        tr("quick.placeholder", "Search, or connect to host, user@host, host:port, rdp://…")
    }
    static var quickFieldAccessibility: String { tr("quick.accessibility", "Search or quick connect") }
    static func adHocConnect(_ address: String) -> String { tr("quick.adHoc", "Return connects to %@ without saving", address) }
    static var adHocSaveHint: String { tr("quick.saveHint", "⌘Return saves and connects") }

    // MARK: List
    static var justNow: String { tr("list.justNow", "just now") }
    static func sessionIndicatorHelp(_ phase: SessionPhase) -> String {
        switch phase {
        case .connected: return tr("session.connected", "Connected — click to show the window")
        case .connecting: return tr("session.connecting", "Connecting — click to show the window")
        case .reconnecting: return tr("session.reconnecting", "Reconnecting — click to show the window")
        case .disconnected: return tr("session.disconnected", "Disconnected — click to show the window")
        }
    }
    static func countSummary(visible: Int, total: Int, connected: Int) -> String {
        var text = visible == total
            ? tr("count.all", "%lld connections", total)
            : tr("count.some", "%lld of %lld", visible, total)
        if connected > 0 { text += " · " + tr("count.connected", "%lld open", connected) }
        return text
    }

    // MARK: Empty states
    static var emptyLibraryTitle: String { tr("empty.library.title", "No Connections Yet") }
    static var emptyLibraryMessage: String {
        tr("empty.library.message", "Type an address above and press Return to connect right away, or add a connection to keep it.")
    }
    static var emptySearchTitle: String { tr("empty.search.title", "No Matches") }
    static var emptySearchMessage: String { tr("empty.search.message", "No saved connection matches the search.") }
    static func emptySearchConnectHint(_ address: String) -> String {
        tr("empty.search.connect", "Press Return to connect to %@, or ⌘Return to save it and connect.", address)
    }
    static var emptyFavoritesTitle: String { tr("empty.favorites.title", "No Favourites") }
    static var emptyFavoritesMessage: String { tr("empty.favorites.message", "Mark connections as favourites from their context menu or drag them here.") }
    static var emptyRecentsTitle: String { tr("empty.recents.title", "Nothing Recent") }
    static var emptyRecentsMessage: String { tr("empty.recents.message", "Connections you open appear here.") }
    static var emptyGroupTitle: String { tr("empty.group.title", "Empty Group") }
    static var emptyGroupMessage: String { tr("empty.group.message", "Drag connections onto the group in the sidebar.") }

    // MARK: Status
    static func loadIssue(_ issue: ConnectionStore.LoadIssue) -> String {
        switch issue {
        case .corrupt(let backup):
            return tr("load.corrupt", "The saved library could not be read and was set aside as %@.",
                      backup?.lastPathComponent ?? "—")
        case .skippedProfiles(let count, let backup):
            return tr("load.partial", "%lld saved connection(s) could not be read; the original file was kept as %@.",
                      count, backup?.lastPathComponent ?? "—")
        }
    }
    static func saveFailed(_ reason: String) -> String { tr("save.failed", "Could not save the library: %@", reason) }
    static var alertBadLinkTitle: String { tr("alert.badLink.title", "Can't open this link") }
    static func alertBadLinkMessage(_ link: String) -> String {
        tr("alert.badLink.message", "“%@” does not name a computer to connect to.", link)
    }

    // MARK: Confirming a link or an opened .rdp file
    static func externalTitle(_ address: String) -> String { tr("external.title", "Connect to “%@”?", address) }
    static var externalMessage: String {
        tr("external.message", "A link or file asked to open this connection. Connect only if you trust where it came from.")
    }
    static func externalUser(_ user: String) -> String { tr("external.user", "User: %@", user) }
    static func externalGateway(_ host: String) -> String { tr("external.gateway", "Gateway: %@", host) }
    static func externalDevices(_ list: String) -> String { tr("external.devices", "The remote computer can use: %@", list) }
    static func externalOptions(_ list: String) -> String { tr("external.options", "Extra options: %@", list) }

    // MARK: Editor
    static var editorSection: String { tr("editor.section", "Section") }
    static var tabGeneral: String { tr("tab.general", "General") }
    static var tabDisplay: String { tr("tab.display", "Display") }
    static var tabDevices: String { tr("tab.devices", "Devices & Audio") }
    static var tabKeyboard: String { tr("tab.keyboard", "Keyboard") }
    static var tabPerformance: String { tr("tab.performance", "Performance") }
    static var tabGateway: String { tr("tab.gateway", "Gateway") }
    static var tabAdvanced: String { tr("tab.advanced", "Advanced") }

    static var validationHost: String { tr("validation.host", "Enter the computer's host name or address.") }
    static var validationPort: String { tr("validation.port", "The port must be between 1 and 65535.") }
    static var validationSize: String { tr("validation.size", "Width and height must be between 200 and 8192.") }
    static var validationLayout: String { tr("validation.layout", "Enter the keyboard layout as a hex number, e.g. 0x412.") }
    static var validationGatewayHost: String { tr("validation.gatewayHost", "Enter the gateway's host name, or turn the gateway off.") }
    static var validationGatewayPort: String { tr("validation.gatewayPort", "The gateway port must be between 1 and 65535.") }
    static var validationGroup: String { tr("validation.group", "Name the new group.") }

    // General
    static var fieldName: String { tr("field.name", "Name") }
    static var fieldNamePrompt: String { tr("field.name.prompt", "Shown in the list") }
    static var fieldHost: String { tr("field.host", "Computer") }
    static var fieldHostPrompt: String { tr("field.host.prompt", "Host name or IP address") }
    static var fieldPort: String { tr("field.port", "Port") }
    static var sectionAccount: String { tr("section.account", "Account") }
    static var fieldUsername: String { tr("field.username", "User name") }
    static var fieldUsernamePrompt: String { tr("field.username.prompt", "Ask when connecting") }
    static var fieldDomain: String { tr("field.domain", "Domain") }
    static var fieldOptional: String { tr("field.optional", "Optional") }
    static var fieldPassword: String { tr("field.password", "Password") }
    static var passwordSavedPrompt: String { tr("password.savedPrompt", "Saved in Keychain — type to replace") }
    static var passwordWillRemovePrompt: String { tr("password.willRemove", "Removed from Keychain on Save") }
    static var passwordAskPrompt: String { tr("password.ask", "Ask when connecting") }
    static var passwordSaved: String { tr("password.saved", "Saved") }
    static var passwordSavedHelp: String { tr("password.savedHelp", "A password is saved in the Keychain") }
    static var passwordClearHelp: String { tr("password.clearHelp", "Remove the saved password from the Keychain") }
    static var sectionOrganise: String { tr("section.organise", "Organise") }
    static var fieldGroup: String { tr("field.group", "Group") }
    static var fieldNewGroup: String { tr("field.newGroup", "New group") }
    static var fieldTags: String { tr("field.tags", "Tags") }
    static var fieldTagsPrompt: String { tr("field.tags.prompt", "Comma separated, e.g. prod, web") }
    static var fieldFavorite: String { tr("field.favorite", "Favourite") }
    static var fieldNotes: String { tr("field.notes", "Notes") }

    // Display
    static var fieldResolution: String { tr("field.resolution", "Resolution") }
    static var sizingFollow: String { tr("sizing.follow", "Follow the window size") }
    static var sizingFixed: String { tr("sizing.fixed", "Fixed size, scaled to fit") }
    static var sizingFollowCaption: String {
        tr("sizing.follow.caption", "The remote desktop is resized whenever you resize the window.")
    }
    static var fieldPreset: String { tr("field.preset", "Size") }
    static var presetCustom: String { tr("preset.custom", "Custom") }
    static var fieldWidth: String { tr("field.width", "Width") }
    static var fieldHeight: String { tr("field.height", "Height") }
    static var fieldStartFullScreen: String { tr("field.startFullScreen", "Start in full screen") }
    static var fieldRetina: String { tr("field.retina", "Use Retina resolution") }
    static var fieldRetinaCaption: String {
        tr("field.retina.caption", "Sharp text using every pixel of the display. Sends about four times as many pixels; turn off on slow links.")
    }
    static var fieldAdaptiveRetina: String { tr("field.adaptiveRetina", "Adaptive Retina") }
    static var fieldAdaptiveRetinaCaption: String {
        tr("field.adaptiveRetina.caption", "Follows the display the window is on, and drops to standard resolution while the connection is slow, returning to Retina when it recovers.")
    }
    static var fieldRemoteScale: String { tr("field.remoteScale", "Remote scale") }
    static var scaleAutomatic: String { tr("scale.automatic", "Automatic (match this Mac)") }
    static var fieldLargeDesktop: String { tr("field.largeDesktop", "Displays larger than 4096×2304") }
    static var fieldLargeDesktopCaption: String {
        tr("field.largeDesktop.caption",
           "Windows cannot use H.264 for a desktop wider than 4096 pixels or larger than about 4096×2304. Native resolution keeps every pixel and switches the session to lossless and progressive codecs (sharp text, more data for video). Prefer H.264 keeps the desktop slightly smaller and scales it to fit.")
    }
    static var largeDesktopNative: String { tr("largeDesktop.native", "Native resolution") }
    static var largeDesktopPreferH264: String { tr("largeDesktop.preferH264", "Prefer H.264 (scaled)") }
    static var fieldSmoothScaling: String { tr("field.smoothScaling", "Smooth scaling") }
    static var fieldSmoothScalingCaption: String {
        tr("field.smoothScaling.caption", "Filters the picture when it is scaled. Off keeps pixels crisp.")
    }
    // BEGIN colour (hdr.md 3.4)
    static var fieldHDR: String { tr("field.hdr", "HDR video") }
    static var hdrAuto: String { tr("hdr.auto", "Automatic") }
    static var hdrOff: String { tr("hdr.off", "Off (always SDR)") }
    /// Caption while this build cannot present HDR (DisplaySettings.HDRMode.presentationAvailable == false).
    static var fieldHDRCaptionSDROnly: String {
        tr("field.hdr.caption.sdrOnly",
           "Matters only when the remote computer sends HDR video. Windows Remote Desktop currently sends standard dynamic range (SDR) only, and SDR is always shown in accurate colour. In this version both settings convert HDR video to accurate SDR.")
    }
    /// Caption once HDR presentation exists.
    static var fieldHDRCaptionEDR: String {
        tr("field.hdr.caption.edr",
           "Matters only when the remote computer sends HDR video. Windows Remote Desktop currently sends standard dynamic range (SDR) only, and SDR is always shown in accurate colour. Automatic shows HDR video as HDR on displays that support it and as accurate SDR elsewhere; Off always converts it to SDR.")
    }
    // END colour

    // Displays (multi-monitor)
    static var sectionDisplays: String { tr("section.displays", "Displays") }
    static var fieldDisplays: String { tr("field.displays", "Use") }
    static var displaysSingle: String { tr("displays.single", "One window (as now)") }
    static var displaysMulti: String { tr("displays.multi", "Several remote monitors") }
    static var displaysAll: String { tr("displays.all", "All displays") }
    static var displaysAllCaption: String {
        tr("displays.all.caption", "Every connected display shows one remote monitor in full screen. Displays connected during the session are added, disconnected ones are removed. The remote main monitor (taskbar) is on the display the session window is on when the session starts.")
    }
    static var displaysSingleCaption: String { tr("displays.single.caption", "The session uses one window, in full screen or not.") }
    static var displaysNeedsFollow: String { tr("displays.needsFollow", "Several remote monitors need “Follow the window size”.") }
    static var displaysNeedsFollowInactive: String { tr("displays.needsFollowInactive", "The saved monitor layout is kept but not used: it needs “Follow the window size”.") }
    static var displaysArrangement: String { tr("displays.arrangement", "Display arrangement") }
    static var displayUseOff: String { tr("display.use.off", "Not used") }
    static var displayUseFull: String { tr("display.use.full", "Full screen") }
    static var displayUseWindow: String { tr("display.use.window", "Window") }
    static var displayMainMenuBar: String { tr("display.main", "Main display (menu bar)") }
    static var displayColumns: String { tr("display.columns", "Remote monitors") }
    static var displayColumnsOne: String { tr("display.columns.one", "One") }
    static var displayWindowSize: String { tr("display.windowSize", "Window size") }
    static var displayPoints: String { tr("display.points", "pt") }
    static var displaysPrimary: String { tr("displays.primary", "Remote main monitor") }
    static var displaysPrimaryCaption: String { tr("displays.primary.caption", "Gets the taskbar. Click a display in the picture to switch between full screen, window and not used.") }
    static var displayAbsentFull: String { tr("display.absent.full", "Not connected — skipped until it is back.") }
    static var displayAbsentWindow: String { tr("display.absent.window", "Not connected — the window opens on the main display.") }
    static var displayForget: String { tr("display.forget", "Forget") }
    static var displayUnknown: String { tr("display.unknown", "Display") }
    static var displaysNotch: String { tr("displays.notch", "Use the area beside the camera notch") }
    static var displaysNotchCaption: String { tr("displays.notch.caption", "Full screen on the built-in display also uses the strips beside the camera, behind the hidden menu bar. A small part of the remote screen at the top centre is under the camera and cannot be seen.") }
    static var displaysRefresh: String { tr("displays.refresh", "Refresh Displays") }
    static var displaysRefreshHelp: String { tr("displays.refresh.help", "Read the connected displays again. The list also updates by itself when displays are connected, removed or rearranged.") }
    static var displayNotConnected: String { tr("display.notConnected", "Not connected") }
    static var validationDisplays: String { tr("validation.displays", "Choose at least one display, or use one window.") }
    static func displaysSummary(_ n: Int) -> String { tr("displays.summary", "Remote monitors: %d.", n) }
    static func displaysSummaryAbsent(_ n: Int) -> String { tr("displays.summaryAbsent", "Not connected now: %d.", n) }
    static func displayColumnsN(_ n: Int) -> String { tr("display.columns.n", "%d side by side", n) }

    // Devices
    static var fieldClipboard: String { tr("field.clipboard", "Share clipboard") }
    static var fieldClipboardFiles: String { tr("field.clipboardFiles", "Allow copying files through the clipboard") }
    static var fieldAudioOutput: String { tr("field.audioOutput", "Sound") }
    static var audioLocal: String { tr("audio.local", "Play on this Mac") }
    static var audioRemote: String { tr("audio.remote", "Play on the remote computer") }
    static var audioOff: String { tr("audio.off", "Off") }
    static var fieldMicrophone: String { tr("field.microphone", "Microphone") }
    static var fieldUncompressedAudio: String { tr("field.uncompressedAudio", "Uncompressed audio") }
    static var fieldUncompressedAudioCaption: String {
        tr("field.uncompressedAudio.caption", "Sound and microphone without compression: best quality and lowest delay, about 1.4 Mbit/s. For a fast local network.")
    }
    static var fieldCamera: String { tr("field.camera", "Camera") }
    static var fieldPrinters: String { tr("field.printers", "Printers") }
    static var fieldSmartCards: String { tr("field.smartCards", "Smart cards") }
    static var sectionSharedFolders: String { tr("section.sharedFolders", "Shared Folders") }
    static var foldersEmpty: String { tr("folders.empty", "No folders are shared.") }
    static var foldersCaption: String {
        tr("folders.caption", "Shared folders appear as drives in the remote computer's File Explorer. Click a name to rename it; Windows shows English letters, digits, - and _ only.")
    }
    static var fieldFolderName: String { tr("field.folderName", "Name") }
    static func folderWindowsName(_ name: String) -> String {
        tr("folder.windowsName", "Shown in Windows as “%@”", name)
    }
    static var folderMissing: String { tr("folder.problem.missing", "Folder not found — it will not be shared") }
    static var folderNotAFolder: String { tr("folder.problem.notAFolder", "Not a folder — it will not be shared") }
    static var folderUnsupportedPath: String {
        tr("folder.problem.unsupported", "The path contains a quotation mark (\") and cannot be shared")
    }
    static var folderQuickHome: String { tr("folder.quick.home", "Home Folder") }
    static var folderQuickDesktop: String { tr("folder.quick.desktop", "Desktop") }
    static var folderQuickDocuments: String { tr("folder.quick.documents", "Documents") }
    static var folderQuickDownloads: String { tr("folder.quick.downloads", "Downloads") }
    static var fieldExternalDrives: String { tr("field.externalDrives", "Share external drives, also ones connected later") }
    static var externalDrivesHelp: String {
        tr("externalDrives.help", "USB disks, SD cards and disk images appear as drives in Windows while they are connected. The start-up disk and network shares are never included.")
    }

    // Keyboard
    static var fieldCommandKey: String { tr("field.commandKey", "⌘ Command key") }
    static func commandKeyTitle(_ mode: KeyboardSettings.CommandKey) -> String {
        switch mode {
        case .smart: return tr("commandKey.smart", "Smart")
        case .control: return tr("commandKey.control", "Control")
        case .windows: return tr("commandKey.windows", "Windows key")
        }
    }
    static func commandKeyCaption(_ mode: KeyboardSettings.CommandKey) -> String {
        switch mode {
        case .smart:
            return tr("commandKey.smart.caption", "⌘C, ⌘V, ⌘X, ⌘A, ⌘Z and similar become Ctrl shortcuts; pressing ⌘ alone opens the Start menu (Windows key).")
        case .control:
            return tr("commandKey.control.caption", "⌘ always acts as Ctrl.")
        case .windows:
            return tr("commandKey.windows.caption", "⌘ always acts as the Windows key.")
        }
    }
    static var sectionKorean: String { tr("section.korean", "Korean Input") }
    static var fieldHangulKey: String { tr("field.hangulKey", "한/영 key") }
    static var fieldHanjaKey: String { tr("field.hanjaKey", "한자 key") }
    static func imeSourceTitle(_ source: KeyboardSettings.IMEKeySource) -> String {
        switch source {
        case .none: return tr("ime.none", "None")
        case .rightCommand: return tr("ime.rightCommand", "Right ⌘")
        case .rightOption: return tr("ime.rightOption", "Right ⌥")
        case .capsLock: return tr("ime.capsLock", "Caps Lock")
        case .rightControl: return tr("ime.rightControl", "Right ⌃")
        }
    }
    static var fieldKoreanKeyboard: String { tr("field.koreanKeyboard", "Korean keyboard type (103/106 keys)") }
    static var fieldKoreanKeyboardCaption: String {
        tr("field.koreanKeyboard.caption", "Tells Windows the keyboard has 한/영 and 한자 keys.")
    }
    static var fieldMacInputMethod: String { tr("field.macInputMethod", "Use the Mac input method") }
    static var fieldMacInputMethodCaption: String {
        tr("field.macInputMethod.caption", "Text composed on the Mac (for example Hangul) is sent as characters instead of key presses.")
    }
    static var fieldCaptureShortcuts: String { tr("field.captureShortcuts", "Send system shortcuts to the remote computer") }
    static var fieldCaptureShortcutsCaption: String {
        tr("field.captureShortcuts.caption", "⌘Tab, ⌘Space and Mission Control keys go to Windows while the session is focused. Needs the Accessibility permission.")
    }
    static var fieldRemoteLayout: String { tr("field.remoteLayout", "Remote keyboard layout") }
    static var layoutAutomatic: String { tr("layout.automatic", "Automatic") }
    static var layoutCustom: String { tr("layout.custom", "Custom…") }
    static func layoutNamed(_ name: String, _ id: UInt32) -> String {
        let local: String
        switch name {
        case "Korean": local = tr("layout.korean", "Korean")
        case "US": local = tr("layout.us", "US")
        case "Japanese": local = tr("layout.japanese", "Japanese")
        case "UK": local = tr("layout.uk", "British")
        case "German": local = tr("layout.german", "German")
        case "French": local = tr("layout.french", "French")
        default: local = name
        }
        return local + " (0x" + String(id, radix: 16, uppercase: true) + ")"
    }
    static var fieldLayoutHex: String { tr("field.layoutHex", "Layout ID (hex)") }

    // Performance
    static var fieldCodec: String { tr("field.codec", "Graphics codec") }
    static func codecTitle(_ codec: PerformanceSettings.Codec) -> String {
        switch codec {
        case .auto: return tr("codec.auto", "Automatic (server chooses)")
        case .hevc: return tr("codec.hevc", "HEVC / H.265 (large screens, hardware decode)")
        case .av1: return tr("codec.av1", "AV1 (FreeRDP servers only)")
        case .avc444: return tr("codec.avc444", "H.264 4:4:4 (sharpest text)")
        case .avc420: return tr("codec.avc420", "H.264 4:2:0 only (Windows 11 then sends no H.264)")
        case .progressive: return tr("codec.progressive", "No H.264 (RemoteFX / progressive)")
        case .legacy: return tr("codec.legacy", "Legacy bitmaps")
        }
    }
    static var fieldNetwork: String { tr("field.network", "Network type") }
    static func networkTitle(_ network: PerformanceSettings.Network) -> String {
        switch network {
        case .auto: return tr("network.auto", "Detect automatically")
        case .lan: return tr("network.lan", "LAN (10 Mbit/s or faster)")
        case .wan: return tr("network.wan", "WAN")
        case .broadband: return tr("network.broadband", "Broadband")
        case .modem: return tr("network.modem", "Modem / very slow")
        }
    }
    static var sectionExperience: String { tr("section.experience", "Visual Experience") }
    static var fieldWallpaper: String { tr("field.wallpaper", "Desktop wallpaper") }
    static var fieldFontSmoothing: String { tr("field.fontSmoothing", "Font smoothing") }
    static var fieldThemes: String { tr("field.themes", "Visual styles (themes)") }
    static var fieldMenuAnimations: String { tr("field.menuAnimations", "Menu and window animations") }
    static var fieldWindowDrag: String { tr("field.windowDrag", "Show window contents while dragging") }
    static var fieldDesktopComposition: String { tr("field.desktopComposition", "Desktop composition") }
    static var fieldInterpolation: String { tr("field.interpolation", "Frame interpolation") }
    static var fieldInterpolationCaption: String {
        tr("field.interpolation.caption", "Generates in-between frames so a slow remote computer looks smoother. Adds about one frame of delay while the picture moves; still content is unchanged.")
    }
    static var interpolationOff: String { tr("interpolation.off", "Off") }
    static var interpolationAuto: String { tr("interpolation.auto", "Automatic (match display)") }
    static var interpolationNeedsOS: String {
        tr("interpolation.needsOS", "Requires macOS 26 or later. On this Mac the setting has no effect.")
    }
    static var interpolationUnsupported: String {
        tr("interpolation.unsupported", "Not supported on this Mac. The setting has no effect.")
    }
    static var fieldUDP: String { tr("field.udp", "UDP transport (falls back to TCP)") }
    static var fieldUDPCaption: String {
        tr("field.udp.caption", "Smoother on lossy links. Applies to direct connections only, not through a gateway.")
    }

    // Gateway
    static var fieldUseGateway: String { tr("field.useGateway", "Connect through an RD Gateway") }
    static var fieldGatewayHost: String { tr("field.gatewayHost", "Gateway") }
    static var fieldGatewayHostPrompt: String { tr("field.gatewayHost.prompt", "gateway.example.com") }
    static var fieldTransport: String { tr("field.transport", "Transport") }
    static var transportAuto: String { tr("transport.auto", "Automatic") }
    static var fieldBypassGateway: String { tr("field.bypassGateway", "Bypass when reachable directly") }
    static var fieldBypassGatewayCaption: String {
        tr("field.bypassGateway.caption", "Connect directly when the computer can be reached without the gateway.")
    }
    static var sectionGatewayAccount: String { tr("section.gatewayAccount", "Gateway Account") }
    static var fieldGatewaySameCredentials: String { tr("field.gatewaySameCredentials", "Use the computer's account for the gateway") }

    // Advanced
    static var fieldCertificate: String { tr("field.certificate", "Server certificate") }
    static var certificateAsk: String { tr("certificate.ask", "Ask, then remember") }
    static var certificateIgnore: String { tr("certificate.ignore", "Ignore (accept any certificate)") }
    static var certificateIgnoreWarning: String {
        tr("certificate.ignore.warning", "Anyone on the network could impersonate this computer and read what you type. Use only for lab machines.")
    }
    static var fieldAdminSession: String { tr("field.adminSession", "Connect to the admin (console) session") }
    static var fieldAdminSessionCaption: String { tr("field.adminSession.caption", "Like mstsc /admin.") }
    static var fieldRestrictedAdmin: String { tr("field.restrictedAdmin", "Restricted Admin mode") }
    static var fieldRestrictedAdminCaption: String {
        tr("field.restrictedAdmin.caption", "Your credentials are not sent to the remote computer. The server must allow it.")
    }
    static var fieldAutoReconnect: String { tr("field.autoReconnect", "Reconnect automatically") }
    static var fieldMaxRetries: String { tr("field.maxRetries", "Maximum attempts") }
    static var sectionExtraArguments: String { tr("section.extraArguments", "Extra FreeRDP Options") }
    static var extraArgumentsCaption: String {
        tr("extraArguments.caption", "One or more FreeRDP options, e.g. /timezone:\"Korea Standard Time\". Applied last, so they override the settings above.")
    }
    static var sectionEffectiveOptions: String { tr("section.effectiveOptions", "Effective Options (read-only)") }

    // MARK: Settings window
    static var settingsTitle: String { tr("settings.title", "Settings") }
    static var settingsNewConnections: String { tr("settings.newConnections", "New Connections") }
    static var settingsNewConnectionsCaption: String {
        tr("settings.newConnections.caption", "Used for connections you add or quick-connect from now on. Existing connections keep their own settings.")
    }
    static var settingsConfirmQuit: String { tr("settings.confirmQuit", "Confirm before quitting with open sessions") }
    static var settingsLogLevel: String { tr("settings.logLevel", "Log level") }
    static var settingsLogLevelCaption: String {
        tr("settings.logLevel.caption", "Engine messages go to the system log (Console.app, subsystem app.naru.Naru). Passwords are never logged.")
    }
    static func logLevelTitle(_ level: NaruPreferences.LogLevel) -> String {
        switch level {
        case .off: return tr("log.off", "Off")
        case .errors: return tr("log.errors", "Errors")
        case .warnings: return tr("log.warnings", "Warnings")
        case .info: return tr("log.info", "Info")
        case .debug: return tr("log.debug", "Debug")
        }
    }
    static var settingsAbout: String { tr("settings.about", "About") }
    static var settingsPoweredBy: String { tr("settings.poweredBy", "Powered by FreeRDP (Apache-2.0)") }
    static var settingsAboutCaption: String {
        tr("settings.about.caption", "Naru is an independent client for the Remote Desktop Protocol.")
    }
    static var settingsDevelopmentBuild: String { tr("settings.devBuild", "Development build") }

    // MARK: USB redirection (USBDevices.swift)
    static var sectionUSB: String { tr("section.usb", "USB Devices") }
    static var usbFieldMode: String { tr("usb.field.mode", "Redirect USB devices") }
    static var usbModeOff: String { tr("usb.mode.off", "Off") }
    static var usbModeSelected: String { tr("usb.mode.selected", "Selected devices") }
    static var usbNoDevicesSelected: String { tr("usb.noneSelected", "No devices selected.") }
    static var usbActionAddEllipsis: String { tr("usb.action.add", "Add Device…") }
    static var usbActionRemove: String { tr("usb.action.remove", "Remove Device") }
    static var usbNoAttachedDevices: String { tr("usb.noAttached", "No other USB devices are connected") }
    static var usbMenuAvailable: String { tr("usb.menu.available", "Can probably be redirected") }
    static var usbMenuInUse: String { tr("usb.menu.inUse", "In use by macOS") }
    static var usbFieldNewDevices: String { tr("usb.field.newDevices", "Also redirect devices plugged in during the session") }
    static var usbNewDevicesHelp: String {
        tr("usb.newDevices.help", "Any device connected while the session is open is offered to the remote computer, except keyboards, mice, storage, audio devices, smart-card readers and hubs.")
    }
    static var usbStatusReady: String { tr("usb.status.ready", "Connected") }
    static var usbStatusNotConnected: String { tr("usb.status.notConnected", "Not connected — redirected when plugged in") }
    static var usbUnknownDevice: String { tr("usb.unknownDevice", "USB device") }
    static var usbHintAvailable: String { tr("usb.hint.available", "no macOS driver in use") }
    static var usbHintHub: String { tr("usb.hint.hub", "hub") }
    static var usbHintInUse: String { tr("usb.hint.inUse", "in use by a macOS driver") }
    static var usbHintInput: String { tr("usb.hint.input", "in use by macOS — keyboards and mice already work in the session") }
    static var usbHintStorage: String { tr("usb.hint.storage", "in use by macOS — share its folder instead (Shared Folders)") }
    static var usbHintAudio: String { tr("usb.hint.audio", "in use by macOS — use audio output and the microphone instead") }
    static var usbHintVideo: String { tr("usb.hint.video", "in use by macOS — use camera redirection instead") }
    static var usbHintSmartCard: String { tr("usb.hint.smartCard", "in use by macOS — use smart card redirection instead") }
    static var usbHintPrinter: String { tr("usb.hint.printer", "in use by macOS — use printer redirection instead") }
    static var usbHintCommunications: String { tr("usb.hint.communications", "in use by a macOS driver (serial / network adapter)") }
    static var usbNotInBuild: String {
        tr("usb.notInBuild", "This build of Naru does not include USB support (libusb-1.0.0.dylib is missing).")
    }
    static var usbCaption: String {
        tr("usb.caption", "Passes a USB device itself to the remote computer, which then needs its driver. Works for devices macOS does not use: license dongles, programmers and debug probes, radios, devices in firmware-update mode. Devices macOS drives — keyboards, mice, drives, audio, cameras, serial and network adapters, phones — stay with the Mac; use the matching redirection above instead. All connected devices with the same vendor and product ID are redirected.")
    }
    static var usbHostCaption: String {
        tr("usb.hostCaption", "The remote computer must allow it (Windows Pro, Enterprise or Server): Group Policy ▸ Computer Configuration ▸ Administrative Templates ▸ Windows Components ▸ Remote Desktop Services ▸ Remote Desktop Session Host ▸ Device and Resource Redirection ▸ “Do not allow supported Plug and Play device redirection” = Disabled, then restart. Azure Virtual Desktop / Windows 365: also set the RDP property usbdevicestoredirect:s:*.")
    }
}
