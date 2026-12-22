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
    ("https://example.com/login?next=%2Fa&token=abc#top", "https://example.com/login", "https://example.com"),
    ("http://localhost:3000/", "http://localhost:3000/", "http://localhost:3000"),
    ("https://user:pw@Example.com/x", "https://Example.com/x", "https://example.com"),
])
func thePageIsLookedUpWithoutItsQuery(page: String, lookup: String, origin: String) {
    #expect(Bitwarden.lookupURL(for: page) == lookup)
    #expect(Bitwarden.origin(of: page) == origin)
}

@Test(arguments: ["about:blank", "file:///tmp/x.html", "", "data:text/html,hi"])
func pagesWithoutASiteHaveNoLogins(page: String) {
    #expect(Bitwarden.lookupURL(for: page) == nil)
    #expect(Bitwarden.origin(of: page) == nil)
}

@Test func theCacheForgetsAfterItsLifetime() {
    var cache = VaultCache(lifetime: 300)
    let start = Date(timeIntervalSince1970: 1_000)
    let login = VaultLogin(id: "a", name: "acme", username: "me", password: "pw")
    cache.store([login], for: "https://a.example", now: start)
    #expect(cache.logins(for: "https://a.example", now: start.addingTimeInterval(299)) == [login])
    #expect(cache.logins(for: "https://b.example", now: start) == nil)
    #expect(cache.logins(for: "https://a.example", now: start.addingTimeInterval(300)) == nil)
    // A site with no logins is an answer too, and storing drops what has expired.
    cache.store([], for: "https://b.example", now: start.addingTimeInterval(400))
    #expect(cache.logins(for: "https://b.example", now: start.addingTimeInterval(401)) == [])
    #expect(cache.logins(for: "https://a.example", now: start.addingTimeInterval(100)) == nil)
    cache.clear()
    #expect(cache.logins(for: "https://b.example", now: start.addingTimeInterval(401)) == nil)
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
}
