import AppKit
import Carbon.HIToolbox

/// Client-side checks that force a confirmation whatever the model says,
/// so instructions injected through the screen can't run commands or send things on their own.
@MainActor
enum Guard {
    private static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty",
        "io.alacritty", "org.alacritty", "com.github.wez.wezterm", "com.mitchellh.ghostty", "co.zeit.hyper",
        "com.termius-dmg.mac", "com.panic.prompt3",
    ]

    static var frontmostIsTerminal: Bool {
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
        return terminals.contains(id)
    }

    static func keysNeedConfirmation(_ combo: String) -> Bool {
        guard case .success(let parsed) = InputDriver.parse(combo) else { return false }
        let command = parsed.flags.contains(.maskCommand)
        let code = Int(parsed.keyCode)
        let erase = code == kVK_Delete || code == kVK_ForwardDelete
        let enter = code == kVK_Return || code == kVK_ANSI_KeypadEnter
        // Cmd+Delete moves to the Trash; Shift+Cmd+Delete empties it.
        if command && erase { return true }
        // Cmd+Return sends in many mail and chat apps.
        if command && enter { return true }
        if enter && frontmostIsTerminal { return true }
        return false
    }
}
