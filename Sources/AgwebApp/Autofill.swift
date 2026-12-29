import AgwebCore
import AppKit
import Observation
import SwiftUI
import WebKit

// The person's autofill: the toolbar's key (⇧⌘L, or the shortcut in Settings) lists the Bitwarden logins for the displayed page, and a click fills
// the username, the password, both, or the authenticator code. It is theirs alone: nothing on the socket reaches the
// vault, so an agent that needs a login runs `ask` (the raised hand) and the person fills from here.
//
// The logins come from Bitwarden's CLI, `bw list items --url`, which matches the page as Bitwarden's own autofill
// does. The vault is unlocked once per run of the app: by Touch ID through the Bitwarden desktop app where `bw` can
// ask it (bw 2026.11.2 and later, with the desktop app running and its biometric unlock on), else by the master
// password typed into the popover; a command of the person's that prints a session key (Settings) replaces both.
// The session key and the logins of the last few minutes live in memory only.

/// What a click in the menu fills.
enum AutofillPart { case login, username, password, code }

@MainActor @Observable
final class Vault {
    static let shared = Vault()

    enum Phase: Equatable {
        case idle, loading, unlocking, loaded
        /// `bw` asked the Bitwarden desktop app, which shows Touch ID.
        case biometrics
        /// `bw` is not installed, or not where Settings says.
        case notInstalled
        /// `bw login` was never run.
        case loggedOut
        /// Waiting for the master password; the text says why the last try failed.
        case locked(String?)
        case failed(String)
    }

    private(set) var phase = Phase.idle
    private(set) var logins: [VaultLogin] = []
    /// The site the logins are for (scheme, host and port); fills are refused once the tab has left it.
    private(set) var origin = ""
    @ObservationIgnored private var lookup = ""
    @ObservationIgnored private var session: String?
    @ObservationIgnored private var cache = VaultCache()
    /// `bw --version`, asked once: only 2026.11.2 and later unlock through the desktop app. An older one would sit
    /// waiting for a password on a terminal it doesn't have.
    @ObservationIgnored private var cliVersion: String?
    /// The person chose the master password over Touch ID in this popover; a late answer from the desktop app is dropped.
    @ObservationIgnored private var biometricsDeclined = false

    static let biometricsSince = "2026.11.2"

    /// The desktop app shows the Touch ID prompt, so it has to be running.
    private static var desktopRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.bitwarden.desktop").isEmpty
    }

    /// The `bw` to run: Settings' path, else the first of the usual places.
    static var cli: URL? {
        let files = FileManager.default
        if let custom = Settings.store.string(forKey: Settings.bitwardenCLI)?.trimmingCharacters(in: .whitespaces), !custom.isEmpty {
            let path = (custom as NSString).expandingTildeInPath
            return files.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        return Bitwarden.cliCandidates(home: NSHomeDirectory()).first { files.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    /// The logins for `page`: from the last few minutes' answers, else from the vault. `reload` syncs with the server
    /// first, for a login just saved elsewhere.
    func show(page: String, reload: Bool = false) async {
        guard let lookup = Bitwarden.lookupURL(for: page), let origin = Bitwarden.origin(of: page) else {
            self.origin = ""
            logins = []
            phase = .failed("This page has no web address to look up.")
            return
        }
        self.lookup = lookup
        self.origin = origin
        biometricsDeclined = false
        if !reload, let cached = cache.logins(for: origin) {
            logins = cached
            phase = .loaded
            return
        }
        logins = []
        await load(sync: reload)
    }

    private func load(sync: Bool) async {
        guard let cli = Self.cli else { phase = .notInstalled; return }
        phase = .loading
        if session == nil {
            let status = await Self.run(cli, ["status"])
            if Bitwarden.state(fromStatus: Data(status.out.utf8)) == .unauthenticated { phase = .loggedOut; return }
            let helper = Settings.store.string(forKey: Settings.bitwardenUnlock)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !helper.isEmpty else {
                guard !biometricsDeclined, await unlockWithBiometrics(cli) else {
                    // Unless the master password got there first, while Touch ID was still waiting.
                    if session == nil, phase == .biometrics || phase == .loading { phase = .locked(nil) }
                    return
                }
                return await loadItems(cli, sync: sync)
            }
            phase = .unlocking
            let result = await Self.run(URL(fileURLWithPath: "/bin/sh"), ["-c", helper], timeout: 120)
            let key = result.out.split(whereSeparator: \.isNewline).last.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard result.status == 0, !key.isEmpty else {
                phase = .locked("The unlock command in Settings printed no session key; the master password works too.")
                return
            }
            session = key
        }
        await loadItems(cli, sync: sync)
    }

    /// Touch ID, the way Bitwarden's own clients get it: `bw unlock` with no password asks the running desktop app,
    /// which prompts and hands back the key. False when that can't be tried or didn't unlock; the password field is next.
    private func unlockWithBiometrics(_ cli: URL) async -> Bool {
        guard Self.desktopRunning else { return false }
        if cliVersion == nil {
            let result = await Self.run(cli, ["--version"])
            cliVersion = result.out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let version = cliVersion, version == Self.biometricsSince || Version.isNewer(version, than: Self.biometricsSince) else { return false }
        phase = .biometrics
        // Not BW_NOINTERACTION: with it bw skips the desktop app. Without a terminal its fallback, the password
        // prompt, has nobody to ask and ends.
        let result = await Self.run(cli, ["unlock", "--raw"], interactive: true, timeout: 90)
        let key = result.out.split(whereSeparator: \.isNewline).last.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        guard session == nil, !biometricsDeclined else { return false }
        guard result.status == 0, !key.isEmpty, !key.contains(" ") else { return false }
        session = key
        return true
    }

    /// From the popover while Touch ID waits: the master password instead.
    func usePassword() {
        biometricsDeclined = true
        phase = .locked(nil)
    }

    private func loadItems(_ cli: URL, sync: Bool) async {
        phase = .loading
        // The popover may have turned to another site while the vault answered.
        let asked = origin, url = lookup
        if sync { _ = await Self.run(cli, ["sync"], session: session) }
        let result = await Self.run(cli, ["list", "items", "--url", url], session: session)
        guard asked == origin else { return }
        guard result.status == 0 else {
            let message = Self.firstLine(result.err)
            if message.localizedCaseInsensitiveContains("locked") || message.localizedCaseInsensitiveContains("session") || message.isEmpty {
                session = nil
                cache.clear()
                phase = .locked(message.isEmpty ? nil : message)
            } else {
                phase = .failed(message)
            }
            return
        }
        do {
            logins = try Bitwarden.logins(fromItems: Data(result.out.utf8))
            cache.store(logins, for: asked)
            phase = .loaded
        } catch {
            phase = .failed("\(error)")
        }
    }

    /// The master password goes to `bw unlock` in its environment, never in its arguments (`ps` shows those), and is
    /// kept nowhere; the session key it returns is.
    func unlock(_ password: String) async {
        guard let cli = Self.cli else { phase = .notInstalled; return }
        phase = .unlocking
        let result = await Self.run(cli, ["unlock", "--passwordenv", "AGWEB_BW_PASSWORD", "--raw"], extra: ["AGWEB_BW_PASSWORD": password])
        let key = result.out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0, !key.isEmpty else {
            let message = Self.firstLine(result.err)
            phase = .locked(message.isEmpty ? "Bitwarden did not unlock." : message)
            return
        }
        session = key
        await load(sync: false)
    }

    /// Forgets the session key and every login read.
    func lock() {
        session = nil
        cache.clear()
        logins = []
        phase = .locked(nil)
    }

    /// The login's authenticator code now: worked out here from its key, else asked of the vault.
    func code(for login: VaultLogin) async -> String? {
        if let code = TOTP.code(login.totp) { return code }
        guard let cli = Self.cli, let session else { return nil }
        let result = await Self.run(cli, ["get", "totp", login.id], session: session)
        let code = result.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.status == 0 && !code.isEmpty ? code : nil
    }

    private static func firstLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
    }

    /// Runs `bw` (or the unlock helper) off the main thread. It never waits on a terminal: no stdin, and
    /// BW_NOINTERACTION makes `bw` fail where it would prompt.
    nonisolated private static func run(_ executable: URL, _ arguments: [String], session: String? = nil, extra: [String: String] = [:],
                                        interactive: Bool = false, timeout: Double = 45) async -> (status: Int32, out: String, err: String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                final class Box: @unchecked Sendable { var data = Data() }
                let process = Process(), out = Pipe(), err = Pipe()
                process.executableURL = executable
                process.arguments = arguments
                var environment = ProcessInfo.processInfo.environment
                // The npm build of bw is a node script; an app opened from the Finder has no Homebrew on its PATH.
                environment["PATH"] = [executable.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin",
                                       environment["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
                environment["BW_NOINTERACTION"] = interactive ? nil : "true"
                if let session { environment["BW_SESSION"] = session }
                environment.merge(extra) { $1 }
                process.environment = environment
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = out
                process.standardError = err
                do { try process.run() } catch {
                    continuation.resume(returning: (-1, "", error.localizedDescription))
                    return
                }
                let stop = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
                // Both pipes are read at once: a full stderr would otherwise block the process for good.
                let errors = Box(), group = DispatchGroup()
                DispatchQueue.global().async(group: group) { errors.data = err.fileHandleForReading.readDataToEndOfFile() }
                let output = out.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                process.waitUntilExit()
                stop.cancel()
                continuation.resume(returning: (process.terminationStatus, String(decoding: output, as: UTF8.self),
                                                String(decoding: errors.data, as: UTF8.self)))
            }
        }
    }
}

extension Browser {
    /// Fills `part` of `login` into the tab the menu was opened on; returns what was filled, in words. The values are
    /// hidden in agents' replies and snapshots, as `fill --secret-cmd`'s are.
    func autofill(_ login: VaultLogin, _ part: AutofillPart, tabID: Int) async -> Result<String, Failure> {
        guard let tab = model.workspaces.lazy.flatMap(\.tabs).first(where: { $0.id == tabID }) else { return .failure(Failure("The tab was closed.")) }
        // The logins were matched to one site; a tab that has since gone elsewhere gets none of them.
        guard !Vault.shared.origin.isEmpty, Bitwarden.origin(of: tab.webView.url?.absoluteString ?? "") == Vault.shared.origin else {
            return .failure(Failure("The tab is on another site now; open the menu again."))
        }
        var arguments: [String: Any] = ["username": NSNull(), "password": NSNull(), "code": NSNull()]
        switch part {
        case .login:
            guard !login.username.isEmpty || !login.password.isEmpty else { return .failure(Failure("\(login.name) has no username or password.")) }
            arguments["username"] = login.username
            arguments["password"] = login.password
        case .username:
            guard !login.username.isEmpty else { return .failure(Failure("\(login.name) has no username.")) }
            arguments["username"] = login.username
        case .password:
            guard !login.password.isEmpty else { return .failure(Failure("\(login.name) has no password.")) }
            arguments["password"] = login.password
        case .code:
            guard let code = await Vault.shared.code(for: login) else { return .failure(Failure("Bitwarden gave no code for \(login.name).")) }
            arguments["code"] = code
            hideInReplies(code)
        }
        if part == .login || part == .password { hideInReplies(login.password) }
        do {
            // One value goes where the keyboard is, a field in a cross-origin frame included; a whole login goes to
            // the page's own form.
            let frame = part == .login ? nil : await tab.focusedFrame()
            let filled = try await tab.call(PageScripts.autofill, arguments, frame: frame)
            return .success(filled)
        } catch {
            return .failure(Failure("\(error)".prefix(1).uppercased() + "\(error)".dropFirst() + "."))
        }
    }
}

extension MainWindow {
    /// The toolbar's key, its shortcut and the key in `ask`'s bar: the logins for the displayed tab, under the toolbar button.
    @objc func showAutofill(_ sender: Any?) {
        if autofillPopover.isShown { return autofillPopover.performClose(sender) }
        guard !model.dashboardOpen, let tab = model.displayedTab else { return NSSound.beep() }
        let tabID = tab.id, page = tab.webView.url?.absoluteString ?? tab.url
        let view = AutofillView(vault: .shared, page: page,
                                fill: { [weak self] login, part in await self?.model.onAutofill?(login, part, tabID) ?? .failure(Failure("The window closed.")) },
                                close: { [weak self] in self?.autofillPopover.performClose(nil) })
        let hosting = NSHostingController(rootView: view)
        // The popover grows and shrinks with what the view shows: the logins arrive after it opens.
        hosting.sizingOptions = [.preferredContentSize]
        autofillPopover.contentViewController = hosting
        // The button, while the toolbar shows it; else the top of the page.
        if autofillButton.window === window, !autofillButton.isHiddenOrHasHiddenAncestor {
            autofillPopover.show(relativeTo: autofillButton.bounds, of: autofillButton, preferredEdge: .maxY)
        } else {
            let top = NSRect(x: container.bounds.midX - 1, y: container.bounds.maxY - topInset - 2, width: 2, height: 2)
            autofillPopover.show(relativeTo: top, of: container, preferredEdge: .minY)
        }
        Task { await Vault.shared.show(page: page) }
    }
}

struct AutofillView: View {
    let vault: Vault
    let page: String
    let fill: (VaultLogin, AutofillPart) async -> Result<String, Failure>
    let close: () -> Void
    @State private var password = ""
    @State private var note = ""
    @State private var failed = false
    @State private var busy = false
    @State private var listHeight: CGFloat = 0
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "key.fill").foregroundStyle(.secondary)
                Text(URL(string: vault.origin)?.host ?? "Bitwarden").font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button { reload() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Sync with Bitwarden and load again")
                    .disabled(vault.phase == .loading || vault.phase == .unlocking || vault.phase == .biometrics)
                Button { vault.lock() } label: { Image(systemName: "lock") }
                    .help("Lock: forget the session and the logins read")
            }
            .buttonStyle(.borderless)
            Divider()
            content
            if !note.isEmpty {
                Text(note).font(.callout).foregroundStyle(failed ? Color.red : Color.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    @ViewBuilder private var content: some View {
        switch vault.phase {
        case .idle, .loading:
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Asking Bitwarden…").foregroundStyle(.secondary) }
        case .biometrics:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Waiting for Touch ID in Bitwarden…").foregroundStyle(.secondary) }
                Button("Use Master Password") { vault.usePassword() }.controlSize(.small)
            }
        case .unlocking:
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Unlocking…").foregroundStyle(.secondary) }
        case .notInstalled:
            Text("Bitwarden's command line tool (bw) was not found. Install it, for example with: brew install bitwarden-cli. Settings can name another path.")
                .fixedSize(horizontal: false, vertical: true)
        case .loggedOut:
            Text("Bitwarden's command line tool is not logged in. Run bw login in a terminal once, then open this again.")
                .fixedSize(horizontal: false, vertical: true)
        case .failed(let message):
            Text(message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        case .locked(let message):
            VStack(alignment: .leading, spacing: 8) {
                Text("Your vault is locked.")
                HStack {
                    SecureField("Master password", text: $password)
                        .textFieldStyle(.roundedBorder)
                        .focused($typing)
                        .onSubmit(unlock)
                    Button("Unlock", action: unlock).disabled(password.isEmpty)
                }
                if let message { Text(message).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            }
            .onAppear { typing = true }
        case .loaded:
            if vault.logins.isEmpty {
                Text("No logins in Bitwarden for this site.").foregroundStyle(.secondary)
            } else {
                // As tall as its rows, up to a height that scrolls: a scroll view by itself asks for no height, and
                // the popover would stay the size it opened at.
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(vault.logins) { login in row(login) }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                .frame(height: min(max(listHeight, 40), 440))
                .disabled(busy)
            }
        }
    }

    private func row(_ login: VaultLogin) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(login.name.isEmpty ? "Login" : login.name).fontWeight(.medium).lineLimit(1)
                    if !login.username.isEmpty { Text(login.username).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                }
                Spacer()
                Button("Fill") { act(login, .login) }
                    .help("Fill the username and the password")
                    .disabled(login.username.isEmpty && login.password.isEmpty)
            }
            HStack(spacing: 6) {
                Button("Username") { act(login, .username) }.disabled(login.username.isEmpty)
                Button("Password") { act(login, .password) }.disabled(login.password.isEmpty)
                if !login.totp.isEmpty { Button("Code") { act(login, .code) }.help("Fill the authenticator code") }
                if login.passkeys > 0 {
                    Label("Passkey", systemImage: "person.badge.key").font(.caption).foregroundStyle(.tertiary)
                        .help("This login has a passkey in Bitwarden. agweb can't sign in with passkeys yet.")
                }
            }
            .controlSize(.small)
        }
    }

    private func unlock() {
        guard !password.isEmpty else { return }
        let typed = password
        password = ""
        note = ""
        Task { await vault.unlock(typed) }
    }

    private func reload() {
        note = ""
        Task { await vault.show(page: page, reload: true) }
    }

    private func act(_ login: VaultLogin, _ part: AutofillPart) {
        busy = true
        Task {
            let result = await fill(login, part)
            busy = false
            switch result {
            case .success(let what):
                // A whole login is the end of it; after one value the next is a click away.
                if part == .login { return close() }
                failed = false
                note = "Filled the \(what)."
            case .failure(let failure):
                failed = true
                note = failure.description
            }
        }
    }
}

/// The autofill menu item's shortcut: ⇧⌘L unless Settings ▸ Passwords recorded another.
@MainActor
enum AutofillShortcut {
    static var current: Shortcut {
        Settings.store.string(forKey: Settings.autofillShortcut).flatMap { Shortcut($0) } ?? Shortcut(Shortcut.autofill)!
    }

    @discardableResult
    static func configure(_ item: NSMenuItem) -> NSMenuItem {
        let shortcut = current
        var mask: NSEvent.ModifierFlags = []
        if shortcut.command { mask.insert(.command) }
        if shortcut.option { mask.insert(.option) }
        if shortcut.control { mask.insert(.control) }
        if shortcut.shiftInMask { mask.insert(.shift) }
        item.keyEquivalent = shortcut.key
        item.keyEquivalentModifierMask = mask
        return item
    }

    private static func items(in menu: NSMenu?) -> [NSMenuItem] {
        (menu?.items ?? []).flatMap { [$0] + items(in: $0.submenu) }
    }

    /// After Settings changed it.
    static func apply() {
        items(in: NSApp.mainMenu).filter { $0.action == #selector(MainWindow.showAutofill(_:)) }.forEach { configure($0) }
    }

    /// The other menu command already on `shortcut`, if one is.
    static func taken(_ shortcut: Shortcut) -> String? {
        var mask: NSEvent.ModifierFlags = []
        if shortcut.command { mask.insert(.command) }
        if shortcut.option { mask.insert(.option) }
        if shortcut.control { mask.insert(.control) }
        if shortcut.shiftInMask { mask.insert(.shift) }
        let all: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        return items(in: NSApp.mainMenu).first {
            $0.action != #selector(MainWindow.showAutofill(_:)) && !$0.keyEquivalent.isEmpty
                && $0.keyEquivalent == shortcut.key && $0.keyEquivalentModifierMask.intersection(all) == mask
        }?.title
    }
}

/// Settings' shortcut button: after a click, the next key press with Command or Control becomes the shortcut.
@MainActor @Observable
final class ShortcutRecorder {
    private(set) var recording = false
    var note = ""
    @ObservationIgnored private var monitor: Any?

    func toggle(_ done: @escaping (Shortcut) -> Void) {
        if recording { return stop() }
        note = ""
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.recording else { return event }
            // Esc keeps the old one.
            if event.keyCode == 53 { self.stop(); return nil }
            let flags = event.modifierFlags
            guard let key = event.charactersIgnoringModifiers, key.count == 1, key != " ", key.unicodeScalars.allSatisfy({ $0.value > 32 && $0.value < 0xF700 }) else {
                self.note = "Use a letter, digit or symbol key."
                return nil
            }
            let shortcut = Shortcut(key: key, command: flags.contains(.command), shift: flags.contains(.shift),
                                    option: flags.contains(.option), control: flags.contains(.control))
            guard shortcut.command || shortcut.control else {
                self.note = "Hold ⌘ or ⌃ with the key."
                return nil
            }
            if let title = AutofillShortcut.taken(shortcut) {
                self.note = "\(shortcut.display) is \(title)."
                return nil
            }
            self.stop()
            done(shortcut)
            return nil
        }
    }

    func stop() {
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
