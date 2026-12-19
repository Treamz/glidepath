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

    /// Apps the agent never operates: password and admin prompts, the lock screen.
    private static let forbidden: Set<String> = [
        "com.apple.SecurityAgent", "com.apple.coreautha", "com.apple.loginwindow", "com.apple.ScreenSaver.Engine",
        "com.apple.LocalAuthentication.UIAgent", "com.apple.Passwords", "com.apple.keychainaccess",
    ]

    /// Apps where sending is personal: risky actions wait for an explicit yes, with no countdown.
    private static let reviewApps: Set<String> = [
        "com.apple.mail", "com.apple.MobileSMS", "ru.keepcoder.Telegram", "com.tdesktop.Telegram", "net.whatsapp.WhatsApp",
        "desktop.WhatsApp", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "org.whispersystems.signal-desktop",
        "com.microsoft.teams2", "com.microsoft.Outlook", "com.readdle.SparkDesktop", "com.viber.osx", "com.facebook.archon",
    ]

    /// Why the agent may not act right now, or nil. Checked before every action that clicks or types.
    static func blockReason(allowTerminals: Bool) -> String? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let id = app.bundleIdentifier ?? ""
        if forbidden.contains(id) {
            return "\(app.localizedName ?? "This window") is a password, admin or lock-screen prompt. Glidepath never operates it; ask the user to handle it."
        }
        if !allowTerminals, terminals.contains(id) {
            return "Terminals are not automated (Settings → Behaviour can allow it). Tell the user the command instead."
        }
        if id == "com.apple.systempreferences" || id == "com.apple.Settings" {
            let window = UIElements.focusSummary()["window"]?.lowercased() ?? ""
            if ["privacy", "конфиденциальн", "users & groups", "пользователи", "passwords", "пароли", "login password"].contains(where: window.contains) {
                return "System Settings' privacy, user and password panes are off limits: the user must change permissions themselves."
            }
        }
        return nil
    }

    /// Risky actions in mail and messengers need an explicit yes instead of a countdown.
    static var frontmostNeedsReview: Bool {
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
        return reviewApps.contains(id)
    }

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
        // Return in mail or a messenger sends the message.
        if enter && frontmostNeedsReview { return true }
        return false
    }

    /// The app that owns the window under a point, for clicks that land behind the frontmost app.
    static func appID(at point: CGPoint) -> String? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let ours = ProcessInfo.processInfo.processIdentifier
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? Int, pid != Int(ours) else { continue }
            guard let bounds = info[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let frame = CGRect(x: bounds["X"] ?? 0, y: bounds["Y"] ?? 0, width: bounds["Width"] ?? 0, height: bounds["Height"] ?? 0)
            if frame.contains(point), let app = NSRunningApplication(processIdentifier: pid_t(pid)) {
                return app.bundleIdentifier
            }
        }
        return NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }

    /// Whether a click at this point is forbidden, whatever app is in front.
    static func blockReason(at point: CGPoint, allowTerminals: Bool) -> String? {
        guard let id = appID(at: point) else { return nil }
        if forbidden.contains(id) { return "That window is a password, admin or lock-screen prompt. Glidepath never operates it." }
        if !allowTerminals, terminals.contains(id) {
            return "Terminals are not automated (Settings → Behaviour can allow it). Tell the user the command instead."
        }
        return nil
    }
}
