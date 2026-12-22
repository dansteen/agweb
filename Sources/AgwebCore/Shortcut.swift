import Foundation

/// A menu shortcut the person chose in Settings, kept as text like "cmd+shift+l": modifiers, then one key.
public struct Shortcut: Sendable, Equatable {
    /// The key as typed with its modifiers: "l", "\\", "}" (Shift+]).
    public let key: String
    public let command: Bool
    public let shift: Bool
    public let option: Bool
    public let control: Bool

    /// The autofill menu's, unless Settings says otherwise.
    public static let autofill = "cmd+shift+l"

    /// Nil for text that names no key, an unknown modifier, or no Command or Control: a bare letter as a shortcut
    /// would take typing away from pages.
    public init?(_ text: String) {
        var parts = text.lowercased().components(separatedBy: "+")
        // "+" itself as the key leaves an empty last part.
        if text.hasSuffix("+") { guard parts.count >= 2 else { return nil }; parts.removeLast(2); parts.append("+") }
        guard let key = parts.popLast(), key.count == 1, key != " " else { return nil }
        var command = false, shift = false, option = false, control = false
        for part in parts {
            switch part {
            case "cmd", "command", "meta": command = true
            case "shift": shift = true
            case "alt", "option", "opt": option = true
            case "ctrl", "control": control = true
            default: return nil
            }
        }
        guard command || control else { return nil }
        self.init(key: key, command: command, shift: shift, option: option, control: control)
    }

    public init(key: String, command: Bool, shift: Bool, option: Bool, control: Bool) {
        self.key = key.lowercased()
        self.command = command
        self.shift = shift
        self.option = option
        self.control = control
    }

    /// As stored: `Shortcut(text)` gives this back.
    public var text: String {
        ((command ? ["cmd"] : []) + (control ? ["ctrl"] : []) + (option ? ["alt"] : []) + (shift ? ["shift"] : []) + [key]).joined(separator: "+")
    }

    /// As menus write it: ⇧⌘L.
    public var display: String {
        (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "") + key.uppercased()
    }

    /// A menu item matches a shifted symbol by the character Shift makes ("}"), with no Shift in its mask; a letter
    /// by its lowercase form, with Shift in the mask.
    public var shiftInMask: Bool { shift && key.unicodeScalars.allSatisfy(CharacterSet.letters.contains) }
}
