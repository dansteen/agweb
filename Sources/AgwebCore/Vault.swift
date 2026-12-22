import CryptoKit
import Foundation

// The person's password manager, read for the toolbar's autofill menu (AgwebApp/Autofill.swift). Only the person
// fills from it: no command on the socket reaches any of this, so an agent can ask for a login (`ask`) but never
// read or place one.

/// One login from the vault, as the menu offers it.
public struct VaultLogin: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let username: String
    public let password: String
    /// The authenticator key as stored: a base32 secret or an otpauth:// URI; empty when the item has none.
    public let totp: String
    /// Passkeys saved with the item. Shown, not usable: a passkey needs a WebAuthn authenticator, which agweb is not.
    public let passkeys: Int

    public init(id: String, name: String, username: String, password: String, totp: String = "", passkeys: Int = 0) {
        self.id = id
        self.name = name
        self.username = username
        self.password = password
        self.totp = totp
        self.passkeys = passkeys
    }
}

/// What Bitwarden's CLI (`bw`) prints, turned into values.
public enum Bitwarden {
    public enum State: String, Sendable { case unauthenticated, locked, unlocked }

    /// `bw status`: {"status": "locked", ...}.
    public static func state(fromStatus data: Data) -> State? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let status = object["status"] as? String else { return nil }
        return State(rawValue: status)
    }

    /// `bw list items --url URL`: the logins among them (type 1), by name. Cards, notes and identities are left out.
    public static func logins(fromItems data: Data) throws -> [VaultLogin] {
        guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw Failure("Bitwarden's answer is not a list of items") }
        return items.compactMap { item -> VaultLogin? in
            guard item["type"] as? Int == 1, let id = item["id"] as? String, let login = item["login"] as? [String: Any] else { return nil }
            return VaultLogin(id: id, name: item["name"] as? String ?? "", username: login["username"] as? String ?? "",
                              password: login["password"] as? String ?? "", totp: login["totp"] as? String ?? "",
                              passkeys: (login["fido2Credentials"] as? [Any])?.count ?? 0)
        }.sorted { ($0.name.lowercased(), $0.username.lowercased()) < ($1.name.lowercased(), $1.username.lowercased()) }
    }

    /// Where `bw` is installed (Homebrew on Apple Silicon and Intel, MacPorts, npm's usual prefixes). An app opened
    /// from the Finder has no shell PATH to search.
    public static func cliCandidates(home: String) -> [String] {
        ["/opt/homebrew/bin/bw", "/usr/local/bin/bw", "/opt/local/bin/bw", "\(home)/.local/bin/bw", "\(home)/.npm-global/bin/bw", "\(home)/bin/bw"]
    }

    /// What the vault is asked about for a page: its URL without query and fragment, which can carry tokens and have
    /// no part in Bitwarden's URI matching. Nil for pages no login belongs to (about:blank, files).
    public static func lookupURL(for page: String) -> String? {
        guard var parts = URLComponents(string: page), let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty else { return nil }
        parts.query = nil
        parts.fragment = nil
        parts.user = nil
        parts.password = nil
        return parts.string
    }

    /// The cache's key: scheme, host and port. A login page and the code page after it share it, so the second fill
    /// doesn't wait; items matched by a longer path prefix are the price.
    public static func origin(of page: String) -> String? {
        guard let parts = URLComponents(string: page), let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        return "\(scheme)://\(host)" + (parts.port.map { ":\($0)" } ?? "")
    }
}

/// What the vault answered, kept a few minutes so filling the username, then the password, then the code asks once.
/// In memory only.
public struct VaultCache: Sendable {
    public let lifetime: TimeInterval
    private var entries: [String: (logins: [VaultLogin], at: Date)] = [:]

    public init(lifetime: TimeInterval = 300) { self.lifetime = lifetime }

    public func logins(for origin: String, now: Date = Date()) -> [VaultLogin]? {
        guard let entry = entries[origin], now.timeIntervalSince(entry.at) < lifetime, now >= entry.at else { return nil }
        return entry.logins
    }

    public mutating func store(_ logins: [VaultLogin], for origin: String, now: Date = Date()) {
        // The expired ones go whenever something is stored, so passwords of sites long left don't stay in memory.
        entries = entries.filter { now.timeIntervalSince($0.value.at) < lifetime }
        entries[origin] = (logins, now)
    }

    public mutating func clear() { entries.removeAll() }
}

/// Time-based one-time codes (RFC 6238) from the key stored with a login, so a code is there without asking the
/// vault again.
public enum TOTP {
    /// The code at `date`, or nil for a key this can't read (Steam's, a malformed one): the vault is asked then.
    public static func code(_ stored: String, at date: Date = Date()) -> String? {
        var secret = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        var digits = 6, period = 30.0, algorithm = "SHA1"
        if secret.lowercased().hasPrefix("otpauth://") {
            guard let parts = URLComponents(string: secret), parts.host?.lowercased() == "totp" else { return nil }
            let query = Dictionary((parts.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
            guard let value = query["secret"] else { return nil }
            secret = value
            if let text = query["digits"] { guard let value = Int(text), (6...10).contains(value) else { return nil }; digits = value }
            if let text = query["period"] { guard let value = Double(text), value >= 1 else { return nil }; period = value }
            if let text = query["algorithm"] { algorithm = text.uppercased() }
        } else if secret.contains("://") {
            return nil
        }
        guard let key = base32(secret), !key.isEmpty else { return nil }
        var counter = UInt64(max(0, date.timeIntervalSince1970) / period).bigEndian
        let message = Data(bytes: &counter, count: 8)
        let mac: [UInt8]
        switch algorithm {
        case "SHA1": mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: SymmetricKey(data: key)))
        case "SHA256": mac = Array(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
        case "SHA512": mac = Array(HMAC<SHA512>.authenticationCode(for: message, using: SymmetricKey(data: key)))
        default: return nil
        }
        let offset = Int(mac[mac.count - 1] & 0x0f)
        let binary = (UInt32(mac[offset] & 0x7f) << 24) | (UInt32(mac[offset + 1]) << 16) | (UInt32(mac[offset + 2]) << 8) | UInt32(mac[offset + 3])
        let code = UInt64(binary) % UInt64(pow(10, Double(digits)))
        let text = String(code)
        return String(repeating: "0", count: max(0, digits - text.count)) + text
    }

    /// Seconds the code at `date` still holds.
    public static func remaining(at date: Date = Date(), period: Double = 30) -> Int {
        Int(period - date.timeIntervalSince1970.truncatingRemainder(dividingBy: period))
    }

    /// RFC 4648 base32, as authenticator keys are written: any case, spaces and dashes between groups, padding optional.
    static func base32(_ text: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var bits: UInt64 = 0, count = 0
        var data = Data()
        for char in text.uppercased() where char != " " && char != "-" && char != "=" {
            guard let value = alphabet.firstIndex(of: char) else { return nil }
            bits = (bits << 5) | UInt64(value)
            count += 5
            if count >= 8 {
                count -= 8
                data.append(UInt8((bits >> UInt64(count)) & 0xff))
            }
        }
        return data
    }
}
