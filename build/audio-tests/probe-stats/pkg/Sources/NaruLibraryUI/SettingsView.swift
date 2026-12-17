import NaruModel
import SwiftUI

/// App-level preferences (Naru ▸ Settings…). Writes straight to `UserDefaults`.
struct SettingsView: View {
    @AppStorage(NaruPreferences.defaultsKeyDefaultCommandKey) private var commandKey = KeyboardSettings.CommandKey.smart.rawValue
    @AppStorage(NaruPreferences.defaultsKeyDefaultRetina) private var retina = true
    @AppStorage(NaruPreferences.defaultsKeyConfirmQuitWithSessions) private var confirmQuit = true
    @AppStorage(NaruPreferences.defaultsKeyLogLevel) private var logLevel = NaruPreferences.LogLevel.errors.rawValue

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String
        let build = info?["CFBundleVersion"] as? String
        switch (short, build) {
        case let (s?, b?) where s != b: return "\(s) (\(b))"
        case let (s?, _): return s
        default: return L10n.settingsDevelopmentBuild
        }
    }

    var body: some View {
        Form {
            Section {
                Picker(L10n.fieldCommandKey, selection: $commandKey) {
                    ForEach(KeyboardSettings.CommandKey.allCases, id: \.self) { mode in
                        Text(L10n.commandKeyTitle(mode)).tag(mode.rawValue)
                    }
                }
                Toggle(isOn: $retina) {
                    Text(L10n.fieldRetina)
                    Text(L10n.fieldRetinaCaption)
                }
            } header: {
                Text(L10n.settingsNewConnections)
            } footer: {
                Caption(L10n.settingsNewConnectionsCaption, footer: true)
            }

            Section {
                Toggle(L10n.settingsConfirmQuit, isOn: $confirmQuit)
            }

            Section {
                Picker(L10n.settingsLogLevel, selection: $logLevel) {
                    ForEach(NaruPreferences.LogLevel.allCases, id: \.self) { level in
                        Text(L10n.logLevelTitle(level)).tag(level.rawValue)
                    }
                }
            } footer: {
                Caption(L10n.settingsLogLevelCaption, footer: true)
            }

            Section(L10n.settingsAbout) {
                LabeledContent("Naru", value: version)
                Text(L10n.settingsPoweredBy)
                    .foregroundStyle(.secondary)
                Text(L10n.settingsAboutCaption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}
