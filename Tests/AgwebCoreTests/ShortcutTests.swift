import Testing
import AgwebCore

@Test(arguments: [
    ("cmd+shift+l", "cmd+shift+l", "⇧⌘L", true),
    ("Shift+Cmd+L", "cmd+shift+l", "⇧⌘L", true),
    ("cmd+\\", "cmd+\\", "⌘\\", false),
    ("ctrl+alt+p", "ctrl+alt+p", "⌃⌥P", false),
    ("cmd+shift+}", "cmd+shift+}", "⇧⌘}", false),
    ("cmd++", "cmd++", "⌘+", false),
])
func shortcutsReadAndWriteTheSame(text: String, stored: String, display: String, shiftInMask: Bool) throws {
    let shortcut = try #require(Shortcut(text))
    #expect(shortcut.text == stored)
    #expect(shortcut.display == display)
    #expect(shortcut.shiftInMask == shiftInMask)
    #expect(Shortcut(shortcut.text) == shortcut)
}

@Test(arguments: ["", "l", "shift+l", "cmd", "cmd+", "cmd+enter", "hyper+l", "cmd+ ", "+"])
func whatIsNoShortcutIsRefused(text: String) {
    #expect(Shortcut(text) == nil)
}

@Test func theDefaultAutofillShortcutIsOne() {
    #expect(Shortcut(Shortcut.autofill)?.display == "⇧⌘L")
}
