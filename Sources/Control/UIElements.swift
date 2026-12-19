import AppKit
import ApplicationServices

/// Reads clickable elements of the frontmost app through Accessibility, so the model
/// can click exact centres instead of guessing pixels from a downscaled frame.
enum UIElements {
    struct Element: Sendable {
        let role: String
        let label: String
        let frame: CGRect // global screen points, top-left origin
    }

    private static let interesting: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXSearchField", "AXCheckBox",
        "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem", "AXMenuBarItem",
        "AXTab", "AXTabButton", "AXComboBox", "AXSlider", "AXCell", "AXRow", "AXDisclosureTriangle",
        "AXStaticText", "AXImage", "AXSwitch", "AXToggle", "AXIncrementor",
    ]

    nonisolated static func frontmost(matching query: String?, limit: Int = 80, deadline: Date) -> (app: String, elements: [Element]) {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return ("", []) }
        let found = walk(pid: app.processIdentifier, query: query, limit: limit, deadline: deadline)
        return (app.localizedName ?? "", found.map(\.element))
    }

    /// Breadth-first walk of the frontmost window (and the menu bar when searching).
    nonisolated private static func walk(pid: pid_t, query: String?, limit: Int, deadline: Date,
                                         skipStaticText: Bool = false) -> [(element: Element, ref: AXUIElement)] {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.25)
        enableWebAccessibility(root, pid: pid)
        var found: [(Element, AXUIElement)] = []
        let needle = query?.lowercased().trimmingCharacters(in: .whitespaces) ?? ""
        let screen = Displays.union

        var queue: [(AXUIElement, Int)] = []
        if let window: AXUIElement = attribute(root, kAXFocusedWindowAttribute) { queue.append((window, 0)) }
        if let menuBar: AXUIElement = attribute(root, kAXMenuBarAttribute), !needle.isEmpty { queue.append((menuBar, 0)) }

        // Web pages have huge trees: allow more nodes when looking for something specific.
        let budget = needle.isEmpty ? 5_000 : 15_000
        var head = 0
        while head < queue.count, head < budget, found.count < limit, Date() < deadline {
            let (element, depth) = queue[head]
            head += 1
            let role: String = attribute(element, kAXRoleAttribute) ?? ""
            if interesting.contains(role), !(skipStaticText && role == "AXStaticText"),
               let frame = frame(of: element), frame.width > 2, frame.height > 2,
               screen.intersects(frame) {
                let label = describe(element)
                if !label.isEmpty || role != "AXStaticText" {
                    if needle.isEmpty || label.lowercased().contains(needle) || role.lowercased().contains(needle) {
                        found.append((Element(role: role.replacingOccurrences(of: "AX", with: ""), label: label, frame: frame), element))
                    }
                }
            }
            if depth < 60, let children: [AXUIElement] = attribute(element, kAXChildrenAttribute) {
                queue.append(contentsOf: children.map { ($0, depth + 1) })
            }
        }
        return found.map { (element: $0.0, ref: $0.1) }
    }

    nonisolated(unsafe) private static var webEnabled: Set<pid_t> = []
    private static let webLock = NSLock()

    /// Chrome, Edge, Brave, Arc and Electron apps only build the accessibility tree of web
    /// content when asked. Without this, links and buttons inside pages (Gmail's Inbox, say)
    /// are invisible and the model is left guessing from pixels.
    nonisolated private static func enableWebAccessibility(_ root: AXUIElement, pid: pid_t) {
        let first = webLock.withLock { webEnabled.insert(pid).inserted }
        guard first else { return }
        // Electron and Chromium honour AXManualAccessibility; other apps ignore it.
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        // AXEnhancedUserInterface changes window behaviour in some native apps: browsers only.
        let id = (NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "").lowercased()
        if ["chrome", "chromium", "brave", "edge", "arc", "vivaldi", "opera", "yandex"].contains(where: id.contains) {
            AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        // The tree is built asynchronously the first time.
        Thread.sleep(forTimeInterval: 0.4)
    }

    /// A found control, with its accessibility handle kept for pressing later.
    struct Match: @unchecked Sendable {
        let element: Element
        fileprivate let ref: AXUIElement
    }

    struct FindResult: Sendable {
        var match: Match?
        var candidates: [Element] = []
    }

    /// Finds a control by its label (exact match first). Pressing is a separate step,
    /// so the caller can check for Stop and ask for confirmation in between.
    nonisolated static func find(label: String, role: String?, index: Int?, deadline: Date) -> FindResult {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return FindResult() }
        let wantedRole = role.map { "ax" + $0.lowercased().replacingOccurrences(of: "ax", with: "") }
        var matches = walk(pid: app.processIdentifier, query: label, limit: 40, deadline: deadline,
                           skipStaticText: wantedRole != "axstatictext")
        if let wantedRole {
            matches = matches.filter { ("ax" + $0.element.role.lowercased()) == wantedRole }
        }
        let needle = label.lowercased().trimmingCharacters(in: .whitespaces)
        // Exact label first, then labels that start with it, then the rest; actionable roles first.
        func rank(_ e: Element) -> Int {
            let l = e.label.lowercased()
            let first = l.components(separatedBy: " · ").first ?? l
            var score = first == needle ? 0 : first.hasPrefix(needle) ? 1 : l.contains(needle) ? 2 : 3
            if !["Link", "Button", "Tab", "MenuItem", "Row", "Cell", "CheckBox", "RadioButton", "MenuBarItem", "PopUpButton"].contains(e.role) { score += 2 }
            return score
        }
        matches.sort { rank($0.element) < rank($1.element) }
        guard !matches.isEmpty else { return FindResult() }
        let best = rank(matches[0].element)
        let top = matches.filter { rank($0.element) == best }
        if top.count > 1, index == nil { return FindResult(candidates: top.map(\.element)) }
        let pick = top[min(max(0, (index ?? 1) - 1), top.count - 1)]
        return FindResult(match: Match(element: pick.element, ref: pick.ref))
    }

    /// Presses a found control. False if it has no press action (then click its centre).
    nonisolated static func press(_ match: Match) -> Bool {
        AXUIElementPerformAction(match.ref, kAXPressAction as CFString) == .success
    }

    /// Sets a text field's value directly (no keystrokes). False if the field won't take it.
    nonisolated static func setValue(_ match: Match, _ value: String) -> Bool {
        if match.element.role == "SecureTextField" { return false } // passwords are the user's
        AXUIElementSetAttributeValue(match.ref, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        return AXUIElementSetAttributeValue(match.ref, kAXValueAttribute as CFString, value as CFString) == .success
    }

    /// Opens the control's context menu (its secondary action).
    nonisolated static func showMenu(_ match: Match) -> Bool {
        AXUIElementPerformAction(match.ref, kAXShowMenuAction as CFString) == .success
    }

    /// Whether an app has at least one window, through Accessibility.
    nonisolated static func hasWindow(pid: pid_t) -> Bool {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.3)
        if let _: AXUIElement = attribute(root, kAXFocusedWindowAttribute) { return true }
        let windows: [AXUIElement]? = attribute(root, kAXWindowsAttribute)
        return !(windows ?? []).isEmpty
    }

    /// What has keyboard focus now: app, window title, and the focused control with a bit of its text.
    /// Lets the model verify an action instead of assuming it worked.
    nonisolated static func focusSummary() -> [String: String] {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication else { return [:] }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.3)
        var summary: [String: String] = ["app": app.localizedName ?? ""]
        if let window: AXUIElement = attribute(root, kAXFocusedWindowAttribute) {
            summary["window"] = (attribute(window, kAXTitleAttribute) as String?) ?? ""
        } else {
            summary["window"] = "(no window)"
        }
        if let element: AXUIElement = attribute(root, kAXFocusedUIElementAttribute) {
            let role: String = attribute(element, kAXRoleAttribute) ?? ""
            summary["role"] = role.replacingOccurrences(of: "AX", with: "")
            let label = describe(element)
            if !label.isEmpty { summary["label"] = String(label.prefix(80)) }
            // Password fields never leave the Mac.
            if role != "AXSecureTextField", let value: String = attribute(element, kAXValueAttribute) {
                summary["value"] = value.count > 300 ? "…" + String(value.suffix(300)) : value
            }
            if role == "AXSecureTextField" { summary["secure"] = "1" }
        }
        return summary
    }

    private static func describe(_ element: AXUIElement) -> String {
        let keys = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute, kAXPlaceholderValueAttribute]
        var parts: [String] = []
        for key in keys {
            if let text: String = attribute(element, key) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, !parts.contains(trimmed) { parts.append(String(trimmed.prefix(80))) }
            }
        }
        return parts.joined(separator: " · ")
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let posValue: AXValue = attribute(element, kAXPositionAttribute),
              let sizeValue: AXValue = attribute(element, kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(posValue, .cgPoint, &point)
        AXValueGetValue(sizeValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }
}
