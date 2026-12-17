import Foundation
import NaruModel

/// Parses what people type into the quick-connect field:
/// `host`, `host:port`, `user@host`, `DOMAIN\user@host`, `user@corp.example@host:3390`,
/// `[fe80::1]:3390`, `rdp://…`.
enum QuickConnectParser {
    static let portRange = 1...65535

    /// A profile for the typed address, or nil when the text is not an address
    /// (for instance a search phrase with spaces).
    static func profile(from input: String, base: ConnectionProfile = ConnectionProfile()) -> ConnectionProfile? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if text.range(of: "rdp://", options: [.caseInsensitive, .anchored]) != nil {
            return RDPURL.profile(from: text, base: base)
        }
        // A scheme we do not speak.
        if text.contains("://") { return nil }
        while text.hasSuffix("/") { text.removeLast() }

        var profile = base
        var hostPart = text
        if let at = text.lastIndex(of: "@") {
            let userPart = String(text[..<at])
            hostPart = String(text[text.index(after: at)...])
            guard !userPart.isEmpty else { return nil }
            let account = splitAccount(userPart)
            guard !account.username.isEmpty else { return nil }
            profile.username = account.username
            profile.domain = account.domain
        }
        guard let target = parseHostPort(hostPart) else { return nil }
        profile.host = target.host
        profile.port = target.port ?? base.port
        return profile
    }

    /// `host`, `host:port`, `[v6]`, `[v6]:port` or a bare IPv6 literal.
    static func parseHostPort(_ input: String) -> (host: String, port: Int?)? {
        let text = input.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }

        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            let host = String(text[text.index(after: text.startIndex)..<close])
            let rest = text[text.index(after: close)...]
            guard isValidHost(host) else { return nil }
            if rest.isEmpty { return (host, nil) }
            guard rest.hasPrefix(":"), let port = parsePort(String(rest.dropFirst())) else { return nil }
            return (host, port)
        }

        let colons = text.reduce(0) { $0 + ($1 == ":" ? 1 : 0) }
        switch colons {
        case 0:
            return isValidHost(text) ? (text, nil) : nil
        case 1:
            let pieces = text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let host = String(pieces[0])
            guard isValidHost(host), let port = parsePort(String(pieces[1])) else { return nil }
            return (host, port)
        default:
            // More than one colon without brackets: an IPv6 literal, which cannot carry a port.
            let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF:.%")
                .union(.alphanumerics)
            guard text.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
            return (text, nil)
        }
    }

    static func parsePort(_ text: String) -> Int? {
        guard !text.isEmpty, text.allSatisfy(\.isASCII), text.allSatisfy(\.isNumber),
              let port = Int(text), portRange.contains(port) else { return nil }
        return port
    }

    static func isValidHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.count <= 255 else { return false }
        // Letters cover internationalised names; ':' and '%' occur in IPv6 literals.
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._:%"))
        guard host.unicodeScalars.allSatisfy(allowed.contains) else { return false }
        return !host.hasPrefix(".") && !host.hasPrefix("-")
    }

    /// `DOMAIN\user` → (user, DOMAIN). A UPN (`user@corp.example`) stays whole in the
    /// user name. Anything after a ':' is dropped — a password never belongs here.
    static func splitAccount(_ input: String) -> (username: String, domain: String) {
        var text = input.trimmingCharacters(in: .whitespaces)
        if let slash = text.firstIndex(of: "\\") {
            let domain = String(text[..<slash])
            var user = String(text[text.index(after: slash)...])
            if let colon = user.firstIndex(of: ":") { user = String(user[..<colon]) }
            return (user, domain)
        }
        if let colon = text.firstIndex(of: ":") { text = String(text[..<colon]) }
        return (text, "")
    }

    /// True when the text reads as a deliberate address (has a dot, port, account…)
    /// rather than a word that merely happens to be a valid host name.
    static func looksLikeExplicitAddress(_ input: String) -> Bool {
        input.contains { ".:@\\[".contains($0) }
    }
}

/// `rdp://` links.
///
/// Two dialects are accepted:
/// - `rdp://host[:port]` with optional `?username=…&domain=…`
/// - Microsoft's `rdp://full%20address=s:host:3389&username=s:user&audiomode=i:2…`
///
/// Passwords are never taken from a link.
enum RDPURL {
    static func profile(from url: URL, base: ConnectionProfile = ConnectionProfile()) -> ConnectionProfile? {
        profile(from: url.absoluteString, base: base)
    }

    static func profile(from string: String, base: ConnectionProfile = ConnectionProfile()) -> ConnectionProfile? {
        let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scheme = text.range(of: "rdp://", options: [.caseInsensitive, .anchored]) else { return nil }
        let rest = String(text[scheme.upperBound...])
        guard !rest.isEmpty else { return nil }

        if isMicrosoftForm(rest) {
            return microsoftProfile(rest, base: base)
        }
        return simpleProfile(text, rest: rest, base: base)
    }

    /// The first `&` component looks like `key=s:value` / `key=i:1`.
    private static func isMicrosoftForm(_ rest: String) -> Bool {
        let first = rest.split(separator: "&", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? rest
        let decoded = first.removingPercentEncoding ?? first
        guard let equals = decoded.firstIndex(of: "=") else { return false }
        let key = decoded[..<equals]
        guard !key.isEmpty, !key.contains("?"), !key.contains("/"), !key.contains("@") else { return false }
        let value = decoded[decoded.index(after: equals)...]
        guard value.count >= 2, let type = value.first else { return false }
        return "sibSIB".contains(type) && value[value.index(after: value.startIndex)] == ":"
    }

    private static func microsoftProfile(_ rest: String, base: ConnectionProfile) -> ConnectionProfile? {
        var lines: [String] = []
        for component in rest.split(separator: "&", omittingEmptySubsequences: true) {
            let decoded = String(component).removingPercentEncoding ?? String(component)
            guard let equals = decoded.firstIndex(of: "=") else { continue }
            let key = decoded[..<equals].trimmingCharacters(in: .whitespaces)
            let value = decoded[decoded.index(after: equals)...]
            guard !key.isEmpty else { continue }
            lines.append("\(key):\(value)")
        }
        let result = RDPFile.importProfile(text: lines.joined(separator: "\n"), name: "", base: base)
        return result.hasAddress ? result.profile : nil
    }

    private static func simpleProfile(_ text: String, rest: String, base: ConnectionProfile) -> ConnectionProfile? {
        var profile = base
        if let components = URLComponents(string: text), var host = components.host, !host.isEmpty {
            if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
            guard QuickConnectParser.isValidHost(host) else { return nil }
            profile.host = host
            if let port = components.port {
                guard QuickConnectParser.portRange.contains(port) else { return nil }
                profile.port = port
            }
            if let user = components.user, !user.isEmpty {
                let account = QuickConnectParser.splitAccount(user)
                profile.username = account.username
                profile.domain = account.domain
            }
            for item in components.queryItems ?? [] {
                guard let value = item.value, !value.isEmpty else { continue }
                switch item.name.lowercased() {
                case "username", "user", "u":
                    let account = QuickConnectParser.splitAccount(value)
                    profile.username = account.username
                    if !account.domain.isEmpty { profile.domain = account.domain }
                case "domain", "d":
                    profile.domain = value
                default:
                    break // unknown parameters — and anything password-like — are ignored
                }
            }
            return profile
        }

        // Not a well-formed URL (e.g. a raw backslash in the account): fall back to the
        // plain parser on the authority part.
        var authority = rest
        if let cut = authority.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            authority = String(authority[..<cut])
        }
        authority = authority.removingPercentEncoding ?? authority
        guard !authority.contains("://") else { return nil }
        return QuickConnectParser.profile(from: authority, base: base)
    }
}
