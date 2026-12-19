import AppKit
import ApplicationServices

/// A deterministic planner with no model and no network, so every screen and the whole action
/// loop can be tried without any key. It understands short commands joined by "," "then" or
/// "and" (English or Russian): open <app>, new, type <text>, click <label>, show <label>,
/// scroll up/down, drag window right/left, wait, clear.
@MainActor
final class DemoBrain: ClaudeBrain {
    var onText: (String) -> Void = { _ in }
    var onFinish: (Result<String, Error>) -> Void = { _ in }
    private(set) var isBusy = false
    var acceptsTools: Bool { isBusy }

    private let handleTool: ToolHandler
    private var run: Task<Void, Never>?

    /// The three scenarios from the brief, also runnable with `Glidepath --demo 1|2|3`.
    static let scenarios = [
        "open Notes, new, type Hello from Glidepath",
        "open TextEdit, show Format",
        "open Finder, scroll down, scroll up, drag window right, drag window left",
    ]

    init(handleTool: @escaping ToolHandler) {
        self.handleTool = handleTool
    }

    func send(_ text: String) {
        if isBusy { cancel() }
        isBusy = true
        run = Task { [weak self] in await self?.execute(text) }
    }

    func cancel() {
        run?.cancel()
        run = nil
        isBusy = false
    }

    func shutdown() { cancel() }

    // MARK: Plan

    enum Step: Equatable {
        case open(String), new, type(String), click(String), show(String), scroll(Bool), dragWindow(Bool), wait, clear
    }

    static func plan(_ text: String) -> [Step] {
        let parts = text.replacingOccurrences(of: " then ", with: ",").replacingOccurrences(of: " потом ", with: ",")
            .replacingOccurrences(of: " and ", with: ",").replacingOccurrences(of: " и ", with: ",")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return parts.compactMap { part in
            let lower = part.lowercased()
            func rest(after words: [String]) -> String? {
                for w in words where lower.hasPrefix(w + " ") { return String(part.dropFirst(w.count + 1)).trimmingCharacters(in: .whitespaces) }
                return nil
            }
            if let app = rest(after: ["open", "открой", "запусти"]) { return .open(app) }
            if ["new", "new note", "новая", "новая заметка", "новый"].contains(lower) { return .new }
            if let t = rest(after: ["type", "напиши", "введи"]) { return .type(t) }
            if let l = rest(after: ["click", "press", "нажми"]) { return .click(l) }
            if let l = rest(after: ["show", "point to", "draw arrow to", "покажи"]) { return .show(l) }
            if lower.contains("scroll") || lower.contains("прокрути") { return .scroll(lower.contains("up") || lower.contains("вверх")) }
            if lower.contains("drag window") || lower.contains("перетащи окно") { return .dragWindow(lower.contains("left") || lower.contains("влево")) }
            if lower == "wait" || lower == "подожди" { return .wait }
            if lower == "clear" || lower == "убери" { return .clear }
            return nil
        }
    }

    // MARK: Run

    private func execute(_ text: String) async {
        let steps = Self.plan(text)
        guard !steps.isEmpty else {
            finish(.success("Demo planner: I know open <app>, new, type <text>, click <label>, show <label>, scroll up/down, drag window left/right."))
            return
        }
        var done: [String] = []
        for step in steps {
            guard !Task.isCancelled, isBusy else { return }
            let (summary, outcome) = await perform(step)
            if let outcome, outcome.isError {
                finish(.success("Stopped at “\(summary)”: \(outcome.json["error"] as? String ?? "failed")"))
                return
            }
            done.append(summary)
            onText(summary + ". ")
        }
        finish(.success("Done: " + done.joined(separator: ", ") + "."))
    }

    private func finish(_ result: Result<String, Error>) {
        guard isBusy else { return }
        isBusy = false
        run = nil
        onFinish(result)
    }

    private func perform(_ step: Step) async -> (String, ToolOutcome?) {
        switch step {
        case .open(let app):
            return ("opened \(app)", await handleTool("open_app", ["name": app]))
        case .new:
            return ("new item", await handleTool("press_keys", ["keys": "cmd+n"]))
        case .type(let t):
            return ("typed “\(t)”", await handleTool("type_text", ["text": t]))
        case .click(let label):
            return ("pressed \(label)", await handleTool("press_element", ["label": label]))
        case .show(let label):
            let found = await handleTool("list_ui_elements", ["query": label])
            guard let first = (found.json["elements"] as? [[String: Any]])?.first,
                  let x = first["x"] as? Int, let y = first["y"] as? Int else {
                return ("show \(label)", ToolOutcome(json: ["error": "No “\(label)” on screen"]))
            }
            return ("pointed at \(label)", await handleTool("annotate", ["kind": "arrow", "x": x, "y": y, "text": label]))
        case .scroll(let up):
            let c = screenCenter()
            return (up ? "scrolled up" : "scrolled down",
                    await handleTool("scroll", ["x": c.x, "y": c.y, "direction": up ? "up" : "down", "amount": 8]))
        case .dragWindow(let left):
            guard let bar = Self.frontmostTitleBar() else { return ("drag window", ToolOutcome(json: ["error": "No window to drag"])) }
            let scale = min(1, CoordinateSpace.claudeMaxSide / max(screenSize.width, screenSize.height))
            let from = CGPoint(x: (bar.x - screenOrigin.x) * scale, y: (bar.y - screenOrigin.y) * scale)
            let dx: CGFloat = (left ? -180 : 180) * scale
            return (left ? "dragged the window left" : "dragged the window right",
                    await handleTool("drag", ["from_x": from.x, "from_y": from.y, "to_x": from.x + dx, "to_y": from.y]))
        case .wait:
            return ("waited", await handleTool("wait", ["seconds": 1]))
        case .clear:
            return ("cleared drawings", await handleTool("clear_annotations", [:]))
        }
    }

    private var screenOrigin: CGPoint { CGDisplayBounds(Displays.active()).origin }
    private var screenSize: CGSize { CGDisplayBounds(Displays.active()).size }

    /// Centre of the active display in screenshot space.
    private func screenCenter() -> CGPoint {
        let scale = min(1, CoordinateSpace.claudeMaxSide / max(screenSize.width, screenSize.height))
        return CGPoint(x: screenSize.width / 2 * scale, y: screenSize.height / 2 * scale)
    }

    /// A point on the frontmost window's title bar, in global points.
    private static func frontmostTitleBar() -> CGPoint? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        var window: CFTypeRef?, pos: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        let w = window as! AXUIElement // checked by the type id above
        guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &pos) == .success,
              AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &size) == .success,
              let pos, let size else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pos as! AXValue, .cgPoint, &p)
        AXValueGetValue(size as! AXValue, .cgSize, &s)
        return CGPoint(x: p.x + s.width / 2, y: p.y + 12)
    }
}
