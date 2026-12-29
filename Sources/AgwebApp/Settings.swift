import AgwebCore
import AppKit
import SwiftUI

/// UserDefaults keys behind Settings (⌘,).
enum Settings {
    /// An instance on its own root (the selftest, a test build) keeps its own settings and window frame, so a test
    /// never changes or deletes the person's.
    static let store: UserDefaults = {
        let store = Agweb.isDefaultRoot ? .standard : UserDefaults(suiteName: Agweb.settingsSuite(root: Agweb.root))!
        store.register(defaults: [showUsage: true, adBlock: true, autofillShortcut: Shortcut.autofill])
        return store
    }()
    static let showUsage = "dashboardShowsUsage"
    /// 0 fits as many as the width allows.
    static let columns = "dashboardColumns"
    static let textSize = "textSize"
    static let adBlock = "blockAds"
    /// Where Bitwarden's `bw` is, when not in one of the usual places.
    /// The autofill menu's shortcut, as `Shortcut` text.
    static let autofillShortcut = "autofillShortcut"
    static let bitwardenCLI = "bitwardenCLI"
    /// A command that prints a Bitwarden session key, run instead of asking for the master password.
    static let bitwardenUnlock = "bitwardenUnlock"
}

/// The sidebar's and the dashboard's text; pages have their own zoom (⌘+, ⌘−).
enum TextSize: Int, CaseIterable {
    case small, medium, large

    var title: String { ["Small", "Medium", "Large"][rawValue] }
    var sidebarRows: SidebarRowSize { [.small, .medium, .large][rawValue] }
    /// For the dashboard, whose text styles macOS doesn't scale.
    var scale: CGFloat { [0.9, 1, 1.25][rawValue] }
}

struct SettingsView: View {
    @AppStorage(Settings.showUsage, store: Settings.store) private var showUsage = true
    @AppStorage(Settings.columns, store: Settings.store) private var columns = 0
    @AppStorage(Settings.textSize, store: Settings.store) private var textSize = TextSize.medium
    @AppStorage(Settings.adBlock, store: Settings.store) private var adBlock = true
    @AppStorage(Settings.bitwardenCLI, store: Settings.store) private var bitwardenCLI = ""
    @AppStorage(Settings.autofillShortcut, store: Settings.store) private var autofillShortcut = Shortcut.autofill
    @State private var recorder = ShortcutRecorder()
    @AppStorage(Settings.bitwardenUnlock, store: Settings.store) private var bitwardenUnlock = ""
    @State private var adBlockStatus = ""
    @State private var skill: [String] = []
    @State private var cli = ""

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Text size", selection: $textSize) {
                    ForEach(TextSize.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text("Sidebar and dashboard. ⌘+ and ⌘− zoom a page.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Ads and trackers") {
                Toggle("Block ads and trackers", isOn: $adBlock)
                    .onChange(of: adBlock) { AdBlock.shared.settingChanged(); adBlockStatus = AdBlock.shared.summary }
                LabeledContent(adBlockStatus) {
                    Button("Update") {
                        let task = AdBlock.shared.update(force: true)
                        adBlockStatus = AdBlock.shared.summary
                        Task { await task.value; adBlockStatus = AdBlock.shared.summary }
                    }
                    .disabled(!adBlock)
                }
                Text("uBlock Origin's lists. Agents can turn it off for their own workspace.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Passwords") {
                LabeledContent("Bitwarden", value: Vault.cli.map { "bw at \($0.path)" } ?? "bw not found")
                LabeledContent("Shortcut") {
                    Button(recorder.recording ? "Press the keys…" : (Shortcut(autofillShortcut) ?? AutofillShortcut.current).display) {
                        recorder.toggle { autofillShortcut = $0.text; AutofillShortcut.apply() }
                    }
                    .help("Click, then press the new shortcut; Esc keeps this one")
                    Button("Reset") { recorder.stop(); recorder.note = ""; autofillShortcut = Shortcut.autofill; AutofillShortcut.apply() }
                        .disabled(autofillShortcut == Shortcut.autofill)
                }
                if !recorder.note.isEmpty { Text(recorder.note).font(.caption).foregroundStyle(.red) }
                TextField("Path to bw", text: $bitwardenCLI, prompt: Text("found automatically"))
                TextField("Unlock command", text: $bitwardenUnlock, prompt: Text("none: Touch ID, else the master password"))
                Text("The key in the toolbar lists the logins for the site you are on, to fill or copy; the shortcut fills straight away, the next login when pressed again and the same one on the password or code step. Agents can't use either. It unlocks with Touch ID when the Bitwarden app is running with biometric unlock on (bw 2026.11.2 or later), else with your master password; an unlock command, if you name one, prints a session key instead. The key appears after a restart once bw is installed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Dashboard") {
                Picker("Columns", selection: $columns) {
                    Text("Automatic").tag(0)
                    Divider()
                    // More than 6 makes tiles too small to read on a laptop screen.
                    ForEach(1...6, id: \.self) { Text("\($0)").tag($0) }
                }
                Toggle("Show CPU and memory", isOn: $showUsage)
            }
            Section("Command line tool") {
                LabeledContent(cli) {
                    Button("Install") { CLIInstaller.runWithAlert(); cli = CLIInstaller.status }
                }
                Text("Links agweb into /usr/local/bin.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Agent skill") {
                ForEach(skill, id: \.self) { Text($0) }
                Button("Install for Claude Code and Codex") { skill = SkillInstaller.install() }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            cli = CLIInstaller.status
            adBlockStatus = AdBlock.shared.summary
            skill = SkillInstaller.agents.map { "\($0.name): \(SkillInstaller.status($0.folder))" }
        }
        .frame(width: 440)
        .fixedSize()
    }
}

@MainActor
final class SettingsWindow: NSObject {
    private lazy var window: NSWindow = {
        let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
        window.title = "Settings"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }()

    @objc func show(_ sender: Any?) { window.makeKeyAndOrderFront(nil) }

    @objc func installCLI(_ sender: Any?) { CLIInstaller.runWithAlert() }

    /// Help ▸ Install Agent Skill.
    @objc func installSkill(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Agent Skill"
        alert.informativeText = SkillInstaller.install().joined(separator: "\n")
        alert.runModal()
    }
}
