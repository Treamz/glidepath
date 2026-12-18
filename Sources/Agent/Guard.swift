import AppKit

/// Client-side checks that force a confirmation whatever the model says,
/// so instructions injected through the screen can't run commands or send things on their own.
@MainActor
enum Guard {
    private static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty",
        "io.alacritty", "com.github.wez.wezterm", "com.mitchellh.ghostty", "co.zeit.hyper",
    ]

    static var frontmostIsTerminal: Bool {
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
        return terminals.contains(id)
    }

    static func keysNeedConfirmation(_ combo: String) -> Bool {
        let parts = Set(combo.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) })
        let command = parts.contains("cmd") || parts.contains("command")
        let erase = parts.contains("delete") || parts.contains("backspace") || parts.contains("forwarddelete")
        // Cmd+Delete moves to the Trash; Shift+Cmd+Delete empties it.
        if command && erase { return true }
        // Cmd+Return sends in many mail and chat apps.
        let enter = parts.contains("return") || parts.contains("enter")
        if enter && command { return true }
        if enter && frontmostIsTerminal { return true }
        return false
    }
}
