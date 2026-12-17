import Foundation
import Security

/// Which secret of a profile.
enum CredentialKind: Sendable {
    /// The password for the remote desktop itself.
    case desktop
    /// The password for the RD Gateway.
    case gateway
}

struct CredentialError: LocalizedError {
    let status: OSStatus

    var errorDescription: String? {
        if let message = SecCopyErrorMessageString(status, nil) as String? {
            return "\(message) (\(status))"
        }
        return "Keychain error \(status)"
    }

    /// The user dismissed the Keychain prompt — not worth an alert.
    var isUserCancel: Bool { status == errSecUserCanceled }
}

/// Where passwords live. A protocol so tests (and previews) never touch the real Keychain.
protocol CredentialStoring: AnyObject {
    /// The saved password, or `nil` when there is none or it cannot be read.
    func password(for profileID: UUID, kind: CredentialKind) -> String?
    /// Whether a password is saved. Does not read the secret, so it never prompts.
    func hasPassword(for profileID: UUID, kind: CredentialKind) -> Bool
    func setPassword(_ password: String, for profileID: UUID, kind: CredentialKind, label: String?) throws
    func deletePassword(for profileID: UUID, kind: CredentialKind) throws
}

extension CredentialStoring {
    /// Removes everything saved for a profile. Errors are swallowed: the profile is going away.
    func deleteAll(for profileID: UUID) {
        try? deletePassword(for: profileID, kind: .desktop)
        try? deletePassword(for: profileID, kind: .gateway)
    }
}

/// Login Keychain, generic passwords, service `app.naru.Naru`.
/// Account = `<profile UUID>` (desktop) or `<profile UUID>.gateway`. Never synchronised to iCloud.
final class KeychainCredentialStore: CredentialStoring {
    static let defaultService = "app.naru.Naru"

    let service: String

    init(service: String = KeychainCredentialStore.defaultService) {
        self.service = service
    }

    static func account(for profileID: UUID, kind: CredentialKind) -> String {
        switch kind {
        case .desktop: return profileID.uuidString
        case .gateway: return profileID.uuidString + ".gateway"
        }
    }

    private func baseQuery(_ profileID: UUID, _ kind: CredentialKind) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.account(for: profileID, kind: kind),
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    func password(for profileID: UUID, kind: CredentialKind) -> String? {
        var query = baseQuery(profileID, kind)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        case errSecItemNotFound:
            return nil
        default:
            // Denied, cancelled, locked keychain…: behave as "no saved password" so the
            // session simply prompts. Only the status code is logged, never a secret.
            Log.library.error("Keychain read failed: \(status, privacy: .public)")
            return nil
        }
    }

    func hasPassword(for profileID: UUID, kind: CredentialKind) -> Bool {
        var query = baseQuery(profileID, kind)
        query[kSecReturnAttributes as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
    }

    func setPassword(_ password: String, for profileID: UUID, kind: CredentialKind, label: String?) throws {
        let data = Data(password.utf8)
        let query = baseQuery(profileID, kind)

        var changes: [String: Any] = [kSecValueData as String: data]
        if let label, !label.isEmpty { changes[kSecAttrLabel as String] = label }

        var status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query
            attributes.merge(changes) { _, new in new }
            attributes[kSecAttrDescription as String] = "Remote desktop password"
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            Log.library.error("Keychain write failed: \(status, privacy: .public)")
            throw CredentialError(status: status)
        }
    }

    func deletePassword(for profileID: UUID, kind: CredentialKind) throws {
        let status = SecItemDelete(baseQuery(profileID, kind) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            Log.library.error("Keychain delete failed: \(status, privacy: .public)")
            throw CredentialError(status: status)
        }
    }
}

/// Volatile store for tests and UI smoke runs.
final class InMemoryCredentialStore: CredentialStoring {
    private var items: [String: String] = [:]

    init() {}

    func password(for profileID: UUID, kind: CredentialKind) -> String? {
        items[KeychainCredentialStore.account(for: profileID, kind: kind)]
    }

    func hasPassword(for profileID: UUID, kind: CredentialKind) -> Bool {
        password(for: profileID, kind: kind) != nil
    }

    func setPassword(_ password: String, for profileID: UUID, kind: CredentialKind, label: String?) throws {
        items[KeychainCredentialStore.account(for: profileID, kind: kind)] = password
    }

    func deletePassword(for profileID: UUID, kind: CredentialKind) throws {
        items[KeychainCredentialStore.account(for: profileID, kind: kind)] = nil
    }
}
