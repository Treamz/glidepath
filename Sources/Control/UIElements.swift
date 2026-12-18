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
        guard let app = NSWorkspace.shared.frontmostApplication else { return ("", []) }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.25)
        var found: [Element] = []
        var visited = 0
        let needle = query?.lowercased().trimmingCharacters(in: .whitespaces) ?? ""
        let screen = CGDisplayBounds(CGMainDisplayID())

        var queue: [(AXUIElement, Int)] = []
        if let window: AXUIElement = attribute(root, kAXFocusedWindowAttribute) { queue.append((window, 0)) }
        if let menuBar: AXUIElement = attribute(root, kAXMenuBarAttribute), !needle.isEmpty { queue.append((menuBar, 0)) }

        while !queue.isEmpty, visited < 4_000, found.count < limit, Date() < deadline {
            let (element, depth) = queue.removeFirst()
            visited += 1
            let role: String = attribute(element, kAXRoleAttribute) ?? ""
            if interesting.contains(role), let frame = frame(of: element), frame.width > 2, frame.height > 2,
               screen.intersects(frame) {
                let label = describe(element)
                if !label.isEmpty || role != "AXStaticText" {
                    if needle.isEmpty || label.lowercased().contains(needle) || role.lowercased().contains(needle) {
                        found.append(Element(role: role.replacingOccurrences(of: "AX", with: ""), label: label, frame: frame))
                    }
                }
            }
            if depth < 40, let children: [AXUIElement] = attribute(element, kAXChildrenAttribute) {
                queue.append(contentsOf: children.map { ($0, depth + 1) })
            }
        }
        return (app.localizedName ?? "", found)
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
            if let value: String = attribute(element, kAXValueAttribute) {
                summary["value"] = value.count > 300 ? "…" + String(value.suffix(300)) : value
            }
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
