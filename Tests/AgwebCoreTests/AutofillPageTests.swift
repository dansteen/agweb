import Foundation
import Testing
import WebKit
@testable import AgwebCore

// The shortcut on real pages: the page script in WebKit and `AutofillCycle` together, as `Browser.autofillNext` runs them.

private let logins = [
    VaultLogin(id: "a", name: "A", username: "alice", password: "pw-alice", totp: "GEZDGNBVGY3TQOJQ"),
    VaultLogin(id: "b", name: "B", username: "bob", password: "pw-bob", totp: "GEZDGNBVGY3TQOJR"),
]

@MainActor private final class Page: NSObject, WKNavigationDelegate {
    let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 700))
    var last: AutofillCycle?
    private var loaded: CheckedContinuation<Void, Never>?

    init(_ html: String) async {
        super.init()
        view.navigationDelegate = self
        await load(html)
    }

    func load(_ html: String) async {
        await withCheckedContinuation { loaded = $0; view.loadHTMLString("<!doctype html><body>" + html, baseURL: URL(string: "https://example.com")) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded?.resume(); loaded = nil }

    @discardableResult
    func run(_ js: String, _ arguments: [String: Any] = [:]) async throws -> String {
        try await view.callAsyncJavaScript(js, arguments: arguments, in: nil, contentWorld: .page) as? String ?? ""
    }

    /// One press of the shortcut; returns the fields' values, "id=value" for each that has one.
    func press() async throws -> String {
        var arguments: [String: Any] = ["username": NSNull(), "password": NSNull(), "code": NSNull(), "probe": true, "afterPassword": last?.passwordFilled ?? false]
        let probe = try #require(JSONSerialization.jsonObject(with: Data(try await run(PageScripts.autofill, arguments).utf8)) as? [String: String])
        let part = try #require(probe["part"].flatMap(AutofillPart.init(rawValue:))), fields = try #require(probe["fields"])
        let login = try #require(AutofillCycle.next(among: logins, part: part, fields: fields, site: "example.com", last: last))
        arguments["probe"] = false
        if part == .login || part == .username { arguments["username"] = login.username }
        if part == .login || part == .password { arguments["password"] = login.password }
        // A code of six letters that tells whose it is.
        if part == .code || probe["code"] != nil { arguments["code"] = login.id == "a" ? "aaaaaa" : "bbbbbb" }
        try await run(PageScripts.autofill, arguments)
        last = AutofillCycle.after(last, login: login, part: part, fields: fields, site: "example.com")
        return try await run("return [...document.querySelectorAll('input')].filter(i => i.value).map(i => i.id + '=' + i.value).join(' ')")
    }

    func clear() async throws { try await run("document.querySelectorAll('input').forEach(i => i.value = '')") }
}

/// Ways sites keep the password box in the page while only the username shows.
@MainActor @Test(arguments: [
    "display:none", "visibility:hidden", "opacity:0", "position:absolute;left:-9999px", "height:0;overflow:hidden", "position:fixed;top:0;transform:translateX(100vw)",
])
func aStepsHiddenFieldIsLeftAloneAndTheNextStepKeepsTheLogin(hidden: String) async throws {
    let page = await Page("<form><div id=one><input id=u name=email></div><div id=two style='\(hidden)'><input id=p type=password></div><div id=three style='\(hidden)'><input id=c></div></form>")
    #expect(try await page.press() == "u=alice")
    // Again on the same field: the next login, and around.
    #expect(try await page.press() == "u=bob")
    // The next step shows; the field just filled keeps the keyboard, out of sight, and gets nothing more.
    try await page.run("u.focus(); two.style.cssText = ''; one.style.cssText = '\(hidden)'")
    try await page.clear()
    #expect(try await page.press() == "p=pw-bob")
    // A code's field that says nothing about itself.
    try await page.run("p.focus(); two.style.cssText = '\(hidden)'; three.style.cssText = ''")
    try await page.clear()
    #expect(try await page.press() == "c=bbbbbb")
}

@MainActor @Test func aHiddenFieldMarkedAsSuchIsLeftAlone() async throws {
    let page = await Page("<form><input id=u type=email><input id=p type=password aria-hidden=true tabindex=-1></form>")
    #expect(try await page.press() == "u=alice")
}

@MainActor @Test func aFieldThatAppearsRefillsTheSameLogin() async throws {
    let page = await Page("<form id=f><input id=u name=username></form>")
    #expect(try await page.press() == "u=alice")
    #expect(try await page.press() == "u=bob")
    try await page.run("f.insertAdjacentHTML('beforeend', '<input id=p type=password>')")
    #expect(try await page.press() == "u=bob p=pw-bob")
    // Nothing changed since: the other login, whole.
    #expect(try await page.press() == "u=alice p=pw-alice")
}

@MainActor @Test func oneInputReusedForEveryStepKeepsTheLogin() async throws {
    let page = await Page("<form><input id=x name=email></form>")
    #expect(try await page.press() == "x=alice")
    try await page.run("x.type = 'password'; x.name = 'password'; x.value = ''")
    #expect(try await page.press() == "x=pw-alice")
    try await page.run("x.type = 'text'; x.name = 'otp'; x.value = ''")
    #expect(try await page.press() == "x=aaaaaa")
}

@MainActor @Test func aReusedTextInputGoesFromUsernameToCode() async throws {
    let page = await Page("<form><input id=x name=email></form>")
    #expect(try await page.press() == "x=alice")
    try await page.run("x.name = 'otp'; x.value = ''")
    #expect(try await page.press() == "x=aaaaaa")
}

@MainActor @Test func stepsOnPagesOfTheirOwnKeepTheLogin() async throws {
    let page = await Page("<form><input id=u name=username></form>")
    _ = try await page.press()
    #expect(try await page.press() == "u=bob")
    await page.load("<form><input id=p type=password></form>")
    #expect(try await page.press() == "p=pw-bob")
    await page.load("<form><input id=c autocomplete=one-time-code></form>")
    #expect(try await page.press() == "c=bbbbbb")
}

@MainActor @Test func aCodeBesideThePasswordIsFilledToo() async throws {
    let page = await Page("<form><input id=u name=username><input id=p type=password><input id=c name=totp></form>")
    #expect(try await page.press() == "u=alice p=pw-alice c=aaaaaa")
    #expect(try await page.press() == "u=bob p=pw-bob c=bbbbbb")
}

@MainActor @Test func aSearchBoxAboveThePasswordGetsNothing() async throws {
    let page = await Page("<input id=q name=q placeholder=Search><form><input id=p type=password></form>")
    #expect(try await page.press() == "p=pw-alice")
}

@MainActor @Test func aCodeBetweenTheTwoIsNotTheUsername() async throws {
    let page = await Page("<form><input id=u name=username><input id=c name=otp><input id=p type=password></form>")
    #expect(try await page.press() == "u=alice c=aaaaaa p=pw-alice")
}

/// No form and nothing said about the username; the search box still gets nothing.
@MainActor @Test func fieldsWithoutAFormAreFilled() async throws {
    let page = await Page("<input id=q type=search><input id=u><input id=p type=password>")
    #expect(try await page.press() == "u=alice p=pw-alice")
    let search = await Page("<input id=q name=q><input id=p type=password>")
    #expect(try await search.press() == "p=pw-alice")
}

@MainActor @Test func aSignedInPagesSearchBoxIsNotTheCodes() async throws {
    let page = await Page("<form><input id=u name=username><input id=p type=password></form>")
    _ = try await page.press()
    await page.load("<input id=q name=q placeholder=Search>")
    await #expect(throws: (any Error).self) { try await page.press() }
}

/// Digit boxes drawn by the page over one transparent input, which has the keyboard.
@MainActor @Test func aTransparentCodeInputStillCounts() async throws {
    let page = await Page("<form><input id=c autocomplete=one-time-code maxlength=6 style='opacity:0'></form>")
    #expect(try await page.press() == "c=aaaaaa")
}

@MainActor @Test func aFormBelowTheFoldOrInAScrollerStillCounts() async throws {
    let page = await Page("<div style='height:3000px'></div><div style='height:50px;overflow:auto'><div style='height:200px'></div><form><input id=u name=username><input id=p type=password></form></div>")
    #expect(try await page.press() == "u=alice p=pw-alice")
}

@MainActor @Test func signingInAgainStartsWithTheUsername() async throws {
    let page = await Page("<form><input id=u name=username><input id=p type=password></form>")
    _ = try await page.press()
    await page.load("<form><input id=u name=username></form>")
    #expect(try await page.press() == "u=alice")
    #expect(page.last?.passwordFilled == false)
}
