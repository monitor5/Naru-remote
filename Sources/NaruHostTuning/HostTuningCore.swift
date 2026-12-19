import Foundation
import NaruCore

/// Remote PC optimizer ("원격 PC 최적화"): reads the RDP host settings of the Windows PC a session
/// is connected to, recommends changes for this PC, applies the ones the user picked with
/// `reg.exe` (elevated by the user's own consent), verifies, and undoes exactly.
///
/// Everything here is pure (no I/O except `HostTuningStore`): the session layer moves files through
/// the redirected drive `\\tsclient\Naru-Setup`, types the run lines, and feeds events to `Flow`.
/// Design: docs/handoff/design-host-setup.md, design-rdp-optimizer.md; notes: docs/handoff/optimizer.md.
public enum HostTuning {
    /// Drive name of the temporary shared folder (seen on Windows as `\\tsclient\Naru-Setup`).
    public static let shareName = "Naru-Setup"
    /// Windows' Run dialog accepts at most 259 characters.
    public static let runLineLimit = 259
    /// Root of the practice-mode mirror of every catalog value (no elevation needed).
    public static let practiceRoot = #"Software\NaruSetupTest"#

    // MARK: Registry references

    public enum Hive: String, Codable, Hashable, Sendable {
        case hklm = "HKLM"
        case hkcu = "HKCU"
    }

    /// One registry value: hive + key path (no hive prefix) + value name.
    public struct ValueRef: Codable, Hashable, Sendable, CustomStringConvertible {
        public var hive: Hive
        public var key: String
        public var name: String

        public init(_ hive: Hive, _ key: String, _ name: String) {
            self.hive = hive
            self.key = key
            self.name = name
        }

        /// `HKLM\SOFTWARE\...` — the form reg.exe takes.
        public var keyPath: String { hive.rawValue + "\\" + key }
        /// Stable identifier used in JSON and records: `HKLM\key\name` (value name after the last `\`).
        public var id: String { keyPath + "\\" + name }
        public var description: String { id }

        /// The same value under `HKCU\Software\NaruSetupTest\<alias>` (practice mode).
        public func practiceMapped() -> ValueRef {
            if hive == .hkcu && key.hasPrefix(HostTuning.practiceRoot) { return self }
            return ValueRef(.hkcu, HostTuning.practiceRoot + "\\" + HostTuning.practiceAlias(for: self), name)
        }
    }

    /// Short sub-key names for practice mode, so direct `reg add` lines stay short.
    static func practiceAlias(for ref: ValueRef) -> String {
        switch ref.key.lowercased() {
        case Keys.policy.lowercased(): return "Policy"
        case Keys.terminalServer.lowercased(): return "TerminalServer"
        case Keys.winStations.lowercased(): return "WinStations"
        default:
            return ref.key.replacingOccurrences(of: "\\", with: "_").replacingOccurrences(of: " ", with: "")
        }
    }

    /// Well-known key paths (without hive).
    public enum Keys {
        public static let policy = #"SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services"#
        public static let policyClient = #"SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services\Client"#
        public static let terminalServer = #"System\CurrentControlSet\Control\Terminal Server"#
        public static let winStations = #"SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations"#
        public static let rdpTcp = #"SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp"#
        public static let uacPolicy = #"SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System"#
    }

    // MARK: Values

    /// What a registry value is (or is to become). Only DWORDs are ever written.
    public enum ValueState: Codable, Hashable, Sendable, CustomStringConvertible {
        case absent
        case dword(UInt32)
        case string(String)
        /// Another type (QWORD, binary, multi-string …), shown as text, never written.
        case other(type: String, text: String)
        /// Could not be read (access denied, read error). Never treated as absent.
        case unreadable(String)

        public var dwordValue: UInt32? {
            if case .dword(let v) = self { return v }
            return nil
        }

        public var isAbsent: Bool { self == .absent }

        public var description: String {
            switch self {
            case .absent: return "absent"
            case .dword(let v): return "\(v)"
            case .string(let s): return "\"\(s)\""
            case .other(let t, let s): return "\(t) \(s)"
            case .unreadable(let why): return "unreadable (\(why))"
            }
        }
    }

    // MARK: Changes and run lines

    /// One registry write: set `ref` to `to` (a DWORD, or `.absent` = delete the value).
    /// `from` is the state read just before (what undo restores).
    public struct Change: Codable, Hashable, Sendable {
        public var item: ItemID?
        public var ref: ValueRef
        public var from: ValueState
        public var to: ValueState

        public init(item: ItemID?, ref: ValueRef, from: ValueState, to: ValueState) {
            self.item = item
            self.ref = ref
            self.from = from
            self.to = to
        }

        /// A no-op change (already in the wanted state).
        public var isNoOp: Bool { from == to }
    }

    /// One line for Windows' Run dialog (Win+R). Typed by the session layer (or copied by the user).
    public struct RunLine: Codable, Hashable, Sendable {
        public var text: String
        /// Start with Ctrl+Shift+Enter (UAC consent prompt follows) instead of Enter.
        public var elevated: Bool
        /// Marker file this line creates in the share when it has finished (nil: none).
        public var marker: String?

        public init(text: String, elevated: Bool, marker: String? = nil) {
            self.text = text
            self.elevated = elevated
            self.marker = marker
        }

        public var fitsRunDialog: Bool { text.count <= HostTuning.runLineLimit }
    }

    /// The files and lines that apply a set of changes.
    public struct ApplyPlan: Sendable {
        /// File name → contents, to place in the share before running.
        public var files: [String: Data]
        /// Primary path: one elevated line that runs `apply.cmd` from the share.
        public var runLines: [RunLine]
        /// Fallback when the `.cmd` on the share cannot be run elevated: the same `reg` commands
        /// typed directly, split to fit 259 characters (each line needs its own UAC consent).
        public var directLines: [RunLine]
        /// Everything that will run, human readable (shown before the user confirms).
        public var commandText: String
        /// Plain `reg` commands, one per change (for the manual path's copy button).
        public var regCommands: [String]
        public var changes: [Change]
    }
}
