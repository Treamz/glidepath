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

    /// Labels of controls that send, delete, buy or publish, in English and Russian.
    private static let riskyWords = [
        "send", "submit", "delete", "remove", "trash", "erase", "buy", "purchase", "pay", "order", "checkout",
        "publish", "post", "tweet", "share", "transfer", "confirm", "sign out", "log out", "unsubscribe",
        "отправить", "удалить", "стереть", "купить", "оплатить", "заказать", "опубликовать", "поделиться",
        "перевести", "подтвердить", "выйти",
    ]

    static func labelNeedsConfirmation(_ label: String) -> Bool {
        let first = (label.components(separatedBy: " · ").first ?? label).lowercased()
        return riskyWords.contains { word in
            first == word || first.hasPrefix(word + " ") || first.hasSuffix(" " + word)
        }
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
