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
    /// The addresses saved with the item, as written there: "https://example.com/login", "example.com".
    public let uris: [String]

    public init(id: String, name: String, username: String, password: String, totp: String = "", passkeys: Int = 0, uris: [String] = []) {
        self.id = id
        self.name = name
        self.username = username
        self.password = password
        self.totp = totp
        self.passkeys = passkeys
        self.uris = uris
    }

    /// Whether the login has what `part` fills.
    public func has(_ part: AutofillPart) -> Bool {
        switch part {
        case .login: !username.isEmpty || !password.isEmpty
        case .username: !username.isEmpty
        case .password: !password.isEmpty
        case .code: !totp.isEmpty
        }
    }
}

/// What a fill places: the username and password together, or one value.
public enum AutofillPart: String, Sendable { case login, username, password, code }

/// The shortcut's memory for one tab: the login it filled last and the fields that got it. The same fields again
/// mean "not this one, the next"; other fields (the password step after the username's, the code page after that)
/// mean "the rest of the same login".
public struct AutofillCycle: Sendable, Equatable {
    public var site: String
    public var loginID: String
    /// The fields filled, as the page script names them; empty after a fill from the menu, which matches none.
    public var fields: String
    /// The login's password is in: an unlabelled field after it is taken for the code's.
    public var passwordFilled: Bool

    public init(site: String, loginID: String, fields: String, passwordFilled: Bool) {
        self.site = site
        self.loginID = loginID
        self.fields = fields
        self.passwordFilled = passwordFilled
    }

    /// The memory after `login`'s `part` went into `fields`. A username by itself starts a new sign-in.
    public static func after(_ last: AutofillCycle?, login: VaultLogin, part: AutofillPart, fields: String, site: String) -> AutofillCycle {
        let before = last?.site == site && last?.loginID == login.id && last?.passwordFilled == true
        return AutofillCycle(site: site, loginID: login.id, fields: fields, passwordFilled: part == .login || part == .password || (before && part == .code))
    }

    /// The login the shortcut fills now: the first, the one after the last (around to the first again) when the
    /// fields are those just filled, else the last one once more. Nil when no login has the part, or the last one
    /// lacks it: another account's password or code must not follow this one's username.
    public static func next(among logins: [VaultLogin], part: AutofillPart, fields: String, site: String, last: AutofillCycle?) -> VaultLogin? {
        let able = logins.filter { $0.has(part) }
        guard let last, last.site == site, let lastIndex = logins.firstIndex(where: { $0.id == last.loginID }) else { return able.first }
        guard last.fields == fields, !fields.isEmpty else { return logins[lastIndex].has(part) ? logins[lastIndex] : nil }
        if let index = able.firstIndex(where: { $0.id == last.loginID }) { return able[(index + 1) % able.count] }
        return logins[lastIndex...].first { $0.has(part) } ?? able.first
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

    /// `bw list items`: the logins among them (type 1), by name. Cards, notes and identities are left out.
    public static func logins(fromItems data: Data) throws -> [VaultLogin] {
        guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw Failure("Bitwarden's answer is not a list of items") }
        return items.compactMap { item -> VaultLogin? in
            guard item["type"] as? Int == 1, let id = item["id"] as? String, let login = item["login"] as? [String: Any] else { return nil }
            return VaultLogin(id: id, name: item["name"] as? String ?? "", username: login["username"] as? String ?? "",
                              password: login["password"] as? String ?? "", totp: login["totp"] as? String ?? "",
                              passkeys: (login["fido2Credentials"] as? [Any])?.count ?? 0,
                              uris: (login["uris"] as? [[String: Any]] ?? []).compactMap { $0["uri"] as? String })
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

    /// The site a page belongs to, which logins are matched by and the cache is kept by: its host's base domain,
    /// whatever the scheme, port and subdomain. A login page, the single sign-on host it sends to and the code page
    /// after that share it. Nil for pages no login belongs to.
    public static func site(of page: String) -> String? {
        guard let parts = URLComponents(string: page), let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty else { return nil }
        return baseDomain(of: host)
    }

    /// The host of an address saved with a login: "https://example.com/login" and a bare "example.com" alike. Nil
    /// for app addresses (androidapp://) and text that is no address.
    public static func host(ofURI uri: String) -> String? {
        let text = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let parts = URLComponents(string: text.contains("://") ? text : "https://" + text),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme), let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        return host.hasSuffix(".") ? String(host.dropLast()) : host
    }

    /// Second-level names registries sell under with a country's two letters: example.co.uk, example.com.au.
    private static let secondLevels: Set<String> = ["co", "com", "org", "net", "gov", "edu", "ac", "or", "ne", "go", "gob", "mil", "nom", "ltd", "plc", "sch", "nhs", "govt"]

    /// Hosts whose every subdomain is somebody else's site; a login for one is not offered on its neighbours.
    private static let sharedSuffixes = ["github.io", "gitlab.io", "pages.dev", "workers.dev", "vercel.app", "netlify.app", "web.app", "firebaseapp.com",
                                         "appspot.com", "herokuapp.com", "azurewebsites.net", "cloudfront.net", "amazonaws.com", "blogspot.com",
                                         "wordpress.com", "fly.dev", "onrender.com", "ngrok.io", "ngrok.app", "ngrok-free.app", "glitch.me", "replit.app", "r2.dev"]

    /// The part of a host its owner registered: example.com for login.example.com, example.co.uk for www.example.co.uk.
    /// Worked out from the name's shape, not the whole public suffix list: a miss shows a login or two more, or less.
    /// Addresses in digits and one-word hosts (localhost) are their own.
    public static func baseDomain(of host: String) -> String {
        var host = host.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count > 2, !host.contains(":"), !labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return host }
        if let shared = sharedSuffixes.first(where: { host.hasSuffix("." + $0) }) {
            return labels.suffix(shared.split(separator: ".").count + 1).joined(separator: ".")
        }
        let twoPart = labels[labels.count - 1].count == 2 && secondLevels.contains(labels[labels.count - 2])
        return labels.suffix(twoPart ? 3 : 2).joined(separator: ".")
    }

    /// Whether one of the login's addresses is on `site`.
    public static func matches(_ login: VaultLogin, site: String) -> Bool {
        login.uris.contains { host(ofURI: $0).map(baseDomain(of:)) == site }
    }

    /// The logins offered on a page: those Bitwarden matched itself (`--url`: its own rules, equivalent domains
    /// included) and those found by the site's name (`--search`) with an address on the site, each once. The ones
    /// saved for this very host come first, since the shortcut fills the first.
    public static func offered(matched: [VaultLogin], found: [VaultLogin], site: String, host: String) -> [VaultLogin] {
        var seen = Set<String>()
        let all = (matched + found.filter { matches($0, site: site) }).filter { seen.insert($0.id).inserted }
        return ranked(all, host: host)
    }

    /// By name, the logins with an address on `host` itself before those for the rest of its site.
    public static func ranked(_ logins: [VaultLogin], host: String) -> [VaultLogin] {
        let host = host.lowercased()
        func key(_ login: VaultLogin) -> (Int, String, String) {
            (login.uris.contains { self.host(ofURI: $0) == host } ? 0 : 1, login.name.lowercased(), login.username.lowercased())
        }
        return logins.sorted { key($0) < key($1) }
    }
}

/// What the vault answered, kept a few minutes so filling the username, then the password, then the code asks once.
/// In memory only.
public struct VaultCache: Sendable {
    public let lifetime: TimeInterval
    private var entries: [String: (logins: [VaultLogin], at: Date)] = [:]

    public init(lifetime: TimeInterval = 300) { self.lifetime = lifetime }

    public func logins(for site: String, now: Date = Date()) -> [VaultLogin]? {
        guard let entry = entries[site], now.timeIntervalSince(entry.at) < lifetime, now >= entry.at else { return nil }
        return entry.logins
    }

    public mutating func store(_ logins: [VaultLogin], for site: String, now: Date = Date()) {
        // The expired ones go whenever something is stored, so passwords of sites long left don't stay in memory.
        entries = entries.filter { now.timeIntervalSince($0.value.at) < lifetime }
        entries[site] = (logins, now)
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
