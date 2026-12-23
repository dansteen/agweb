import Foundation
import Testing
@testable import AgwebCore

private let items = """
[{"id":"b","type":1,"name":"Zed","login":{"username":"z@example.com","password":"pw-z","totp":null,"uris":[{"uri":"https://example.com"}]}},
 {"id":"a","type":1,"name":"acme","login":{"username":"me","password":"hunter2","totp":"GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ","fido2Credentials":[{"credentialId":"x"}]}},
 {"id":"n","type":2,"name":"A note","secureNote":{"type":0}},
 {"id":"c","type":3,"name":"A card","card":{"number":"4242424242424242"}}]
"""

@Test func onlyLoginsComeFromTheVaultByName() throws {
    let logins = try Bitwarden.logins(fromItems: Data(items.utf8))
    #expect(logins.map(\.id) == ["a", "b"])
    #expect(logins[0] == VaultLogin(id: "a", name: "acme", username: "me", password: "hunter2", totp: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ", passkeys: 1))
    #expect(logins[1].totp.isEmpty && logins[1].passkeys == 0)
    #expect(throws: (any Error).self) { try Bitwarden.logins(fromItems: Data("{\"message\":\"Vault is locked.\"}".utf8)) }
    #expect(try Bitwarden.logins(fromItems: Data("[]".utf8)).isEmpty)
}

@Test func statusSaysWhetherTheVaultIsOpen() {
    #expect(Bitwarden.state(fromStatus: Data(#"{"serverUrl":null,"status":"locked"}"#.utf8)) == .locked)
    #expect(Bitwarden.state(fromStatus: Data(#"{"status":"unauthenticated"}"#.utf8)) == .unauthenticated)
    #expect(Bitwarden.state(fromStatus: Data(#"{"status":"unlocked"}"#.utf8)) == .unlocked)
    #expect(Bitwarden.state(fromStatus: Data("mac failed.".utf8)) == nil)
}

@Test(arguments: [
    ("https://example.com/login?next=%2Fa&token=abc#top", "https://example.com/login", "example.com"),
    ("http://localhost:3000/", "http://localhost:3000/", "localhost"),
    ("https://user:pw@Login.Example.com/x", "https://Login.Example.com/x", "example.com"),
])
func thePageIsLookedUpWithoutItsQuery(page: String, lookup: String, site: String) {
    #expect(Bitwarden.lookupURL(for: page) == lookup)
    #expect(Bitwarden.site(of: page) == site)
}

@Test(arguments: ["about:blank", "file:///tmp/x.html", "", "data:text/html,hi"])
func pagesWithoutASiteHaveNoLogins(page: String) {
    #expect(Bitwarden.lookupURL(for: page) == nil)
    #expect(Bitwarden.site(of: page) == nil)
}

@Test func theCacheForgetsAfterItsLifetime() {
    var cache = VaultCache(lifetime: 300)
    let start = Date(timeIntervalSince1970: 1_000)
    let login = VaultLogin(id: "a", name: "acme", username: "me", password: "pw")
    cache.store([login], for: "a.example", now: start)
    #expect(cache.logins(for: "a.example", now: start.addingTimeInterval(299)) == [login])
    #expect(cache.logins(for: "b.example", now: start) == nil)
    #expect(cache.logins(for: "a.example", now: start.addingTimeInterval(300)) == nil)
    // A site with no logins is an answer too, and storing drops what has expired.
    cache.store([], for: "b.example", now: start.addingTimeInterval(400))
    #expect(cache.logins(for: "b.example", now: start.addingTimeInterval(401)) == [])
    #expect(cache.logins(for: "a.example", now: start.addingTimeInterval(100)) == nil)
    cache.clear()
    #expect(cache.logins(for: "b.example", now: start.addingTimeInterval(401)) == nil)
}

// RFC 6238's test vectors, at the digit counts authenticators use.
@Test(arguments: [
    ("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ", 59.0, "287082"),
    ("gezd gnbv gy3t qojq gezd gnbv gy3t qojq", 1_111_111_109.0, "081804"),
    ("otpauth://totp/Acme:me?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&digits=8&issuer=Acme", 59.0, "94287082"),
    ("otpauth://totp/x?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&digits=8&period=30&algorithm=SHA1", 1_234_567_890.0, "89005924"),
    ("otpauth://totp/x?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZA====&digits=8&algorithm=SHA256", 59.0, "46119246"),
])
func codesMatchTheStandard(key: String, time: Double, code: String) {
    #expect(TOTP.code(key, at: Date(timeIntervalSince1970: time)) == code)
}

@Test(arguments: ["", "steam://ABCDEFGH", "not base32!", "otpauth://hotp/x?secret=GEZDGNBVGY3TQOJQ&counter=1", "otpauth://totp/x?secret=GEZDGNBVGY3TQOJQ&algorithm=MD5"])
func keysItCannotReadGiveNoCode(key: String) {
    #expect(TOTP.code(key, at: Date(timeIntervalSince1970: 59)) == nil)
}

@Test func theAutofillScriptNamesEveryValueItIsPassed() {
    for name in ["username", "password", "code"] { #expect(PageScripts.autofill.contains("\(name) != null")) }
    for name in ["probe", "afterPassword"] { #expect(PageScripts.autofill.contains(name)) }
}

@Test(arguments: [
    ("example.com", "example.com"), ("login.example.com", "example.com"), ("a.b.Example.com.", "example.com"),
    ("www.example.co.uk", "example.co.uk"), ("example.co.uk", "example.co.uk"), ("shop.example.com.au", "example.com.au"),
    ("me.github.io", "me.github.io"), ("docs.me.github.io", "me.github.io"), ("bucket.s3.amazonaws.com", "s3.amazonaws.com"),
    ("localhost", "localhost"), ("192.168.1.10", "192.168.1.10"), ("dev.internal", "dev.internal"), ("a.dev.internal", "dev.internal"),
])
func aHostsBaseDomainIsWhatItsOwnerRegistered(host: String, base: String) {
    #expect(Bitwarden.baseDomain(of: host) == base)
}

@Test func savedAddressesGiveTheirHostWithOrWithoutAScheme() {
    #expect(Bitwarden.host(ofURI: "https://Login.Example.com/in?x=1") == "login.example.com")
    #expect(Bitwarden.host(ofURI: " example.com/login ") == "example.com")
    #expect(Bitwarden.host(ofURI: "example.com:8443") == "example.com")
    #expect(Bitwarden.host(ofURI: "androidapp://com.example") == nil)
    #expect(Bitwarden.host(ofURI: "") == nil)
}

@Test func aSitesLoginsAreOfferedOnAllItsHostsThisHostsFirst() throws {
    func login(_ id: String, _ uris: [String]) -> VaultLogin { VaultLogin(id: id, name: id, username: "u", password: "p", uris: uris) }
    let equivalent = login("z-equivalent", ["https://example.org"])
    let found = [login("b-root", ["example.com"]), login("c-app", ["https://app.example.com/x"]), login("a-login", ["https://login.example.com"]),
                 login("other", ["https://notexample.com"]), login("named", []), login("evil", ["https://example.com.evil.net"])]
    // Bitwarden's own matches are kept whatever their address; the search's only with an address on the site.
    let offered = Bitwarden.offered(matched: [equivalent, found[2]], found: found, site: "example.com", host: "login.example.com")
    #expect(offered.map(\.id) == ["a-login", "b-root", "c-app", "z-equivalent"])
    #expect(Bitwarden.ranked(offered, host: "app.example.com").first?.id == "c-app")
    let parsed = try Bitwarden.logins(fromItems: Data(items.utf8))
    #expect(parsed.first { $0.id == "b" }?.uris == ["https://example.com"])
}

@Test func theShortcutCyclesOnTheSameFieldsAndKeepsItsLoginOnOthers() {
    let a = VaultLogin(id: "a", name: "A", username: "a", password: "pa", totp: "GEZDGNBVGY3TQOJQ")
    let b = VaultLogin(id: "b", name: "B", username: "b", password: "pb")
    let c = VaultLogin(id: "c", name: "C", username: "", password: "pc", totp: "GEZDGNBVGY3TQOJQ")
    let all = [a, b, c]
    func next(_ part: AutofillPart, _ fields: String, _ last: AutofillCycle?, site: String = "example.com") -> String? {
        AutofillCycle.next(among: all, part: part, fields: fields, site: site, last: last)?.id
    }
    func last(_ id: String, _ fields: String) -> AutofillCycle { AutofillCycle(site: "example.com", loginID: id, fields: fields, passwordFilled: false) }
    #expect(next(.username, "d:1text", nil) == "a")
    // Again on the same field: the next login with a username, around to the first.
    #expect(next(.username, "d:1text", last("a", "d:1text")) == "b")
    #expect(next(.username, "d:1text", last("b", "d:1text")) == "a")
    // The password step is another field: the same login's password.
    #expect(next(.password, "e:1password", last("b", "d:1text")) == "b")
    #expect(next(.password, "e:1password", last("b", "e:1password")) == "c")
    // The code page: this login's code or none, never the next one's.
    #expect(next(.code, "f:1text", last("a", "e:1password")) == "a")
    #expect(next(.code, "f:1text", last("b", "e:1password")) == nil)
    // After a fill from the menu (no fields), the picked login goes on.
    #expect(next(.password, "e:1password", last("c", "")) == "c")
    // Another site, or a login no longer in the vault, starts over.
    #expect(next(.username, "d:1text", last("b", "d:1text"), site: "example.org") == "a")
    #expect(next(.password, "e:1password", last("gone", "d:1text")) == "a")
    // The last login lacks the part but the fields are the same: on to the next that has it.
    #expect(next(.username, "d:1text", last("c", "d:1text")) == "a")
}
