import Foundation
import NaruModel
import os

/// App-level preferences stored in `UserDefaults`. The keys are public because the app
/// target reads some of them directly (`logLevel`, `confirmQuitWithSessions`).
public enum NaruPreferences {
    /// `String`, one of `LogLevel.rawValue` ("off", "errors", "warnings", "info", "debug").
    /// The app target also accepts an `Int` 0…4 here.
    public static let defaultsKeyLogLevel = "logLevel"
    /// `String`, a `KeyboardSettings.CommandKey.rawValue` used for new profiles.
    public static let defaultsKeyDefaultCommandKey = "defaultCommandKey"
    /// `Bool`, whether new profiles use every Retina pixel.
    public static let defaultsKeyDefaultRetina = "defaultUseRetinaResolution"
    /// `Bool`, ask before quitting while remote sessions are open (read by the app target).
    public static let defaultsKeyConfirmQuitWithSessions = "confirmQuitWithSessions"

    public enum LogLevel: String, CaseIterable, Sendable {
        case off, errors, warnings, info, debug
    }

    /// Registers the fallback values. Safe to call more than once. The log level default
    /// matches the app target's own fallback (errors).
    public static func registerDefaults(in defaults: UserDefaults = .standard) {
        defaults.register(defaults: [
            defaultsKeyLogLevel: LogLevel.errors.rawValue,
            defaultsKeyDefaultCommandKey: KeyboardSettings.CommandKey.smart.rawValue,
            defaultsKeyDefaultRetina: true,
            defaultsKeyConfirmQuitWithSessions: true,
        ])
    }

    public static func logLevel(in defaults: UserDefaults = .standard) -> LogLevel {
        switch defaults.object(forKey: defaultsKeyLogLevel) {
        case let number as Int:
            let all = LogLevel.allCases
            return all[max(0, min(all.count - 1, number))]
        case let text as String:
            return LogLevel(rawValue: text.lowercased()) ?? .errors
        default:
            return .errors
        }
    }

    public static func confirmQuitWithSessions(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: defaultsKeyConfirmQuitWithSessions) as? Bool ?? true
    }

    /// A blank profile carrying the user's defaults (⌘ key mode, Retina).
    static func newProfile(in defaults: UserDefaults = .standard) -> ConnectionProfile {
        var profile = ConnectionProfile()
        if let raw = defaults.string(forKey: defaultsKeyDefaultCommandKey),
           let mode = KeyboardSettings.CommandKey(rawValue: raw) {
            profile.keyboard.commandKey = mode
        }
        if let retina = defaults.object(forKey: defaultsKeyDefaultRetina) as? Bool {
            profile.display.useRetinaResolution = retina
        }
        return profile
    }
}

enum Log {
    static let library = Logger(subsystem: "app.naru.Naru", category: "library")
}
