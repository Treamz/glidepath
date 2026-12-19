import AppKit
import ApplicationServices

/// What a tool hands back: JSON for the model, and a picture for Claude's screenshot tool.
struct ToolOutcome: @unchecked Sendable {
    var json: [String: Any]
    var imageJPEG: Data? = nil

    var isError: Bool { json["error"] != nil }

    var jsonString: String {
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}

/// Runs tool calls on the Mac for whichever brain asked: Gemini, Claude, or both in turn.
@MainActor
final class ActionExecutor {
    private let hud: HUDController
    private let overlay: OverlayController
    private let screen: ScreenStreamer
    private let takeover: TakeoverMonitor
    private let settings = Settings.shared
    private static let specs: [String: ToolSpec] = Dictionary(
        uniqueKeysWithValues: (ToolSpecs.all(.normalized) + [ToolSpecs.screenshot]).map { ($0.name, $0) })
    private var confirmContinuation: CheckedContinuation<Bool, Never>?
    weak var mascot: MascotController?

    init(hud: HUDController, overlay: OverlayController, screen: ScreenStreamer, takeover: TakeoverMonitor) {
        self.hud = hud
        self.overlay = overlay
        self.screen = screen
        self.takeover = takeover
    }

    // MARK: Running a tool

    /// Tools that click, type or otherwise change what's on screen.
    private static let actingTools: Set<String> = [
        "click", "press_element", "type_text", "press_keys", "scroll", "drag", "hold", "hover",
        "set_value", "secondary_action", "paste",
    ]

    /// `isCurrent` turns false when the user presses Stop; long actions check it between steps.
    /// Every result is passed through the secret redactor before any model sees it.
    func execute(_ name: String, _ a: [String: Any], space: CoordinateSpace,
                 isCurrent: @escaping @MainActor () -> Bool) async -> ToolOutcome {
        let started = Date()
        var outcome: ToolOutcome
        if Self.actingTools.contains(name), let reason = Guard.blockReason(allowTerminals: settings.allowTerminals) {
            Log.info("blocked \(name): sensitive app")
            outcome = fail(reason)
        } else if ["click", "hold", "hover", "scroll", "drag"].contains(name),
                  let reason = targetBlock(a, name, space: space) {
            Log.info("blocked \(name): target app")
            outcome = fail(reason)
        } else {
            outcome = await perform(name, a, space: space, isCurrent: isCurrent)
        }
        outcome.json = Redactor.redact(json: outcome.json) as? [String: Any] ?? outcome.json
        Metrics.action(name, applyMs: Int(Date().timeIntervalSince(started) * 1000), ok: !outcome.isError)
        return outcome
    }

    /// A click behind the frontmost app can still land on a terminal or a password prompt.
    private func targetBlock(_ a: [String: Any], _ name: String, space: CoordinateSpace) -> String? {
        let keys = name == "drag" ? ("from_x", "from_y") : ("x", "y")
        guard a[keys.0] != nil else { return nil }
        return Guard.blockReason(at: point(a, keys.0, keys.1, space), allowTerminals: settings.allowTerminals)
    }

    private func perform(_ name: String, _ a: [String: Any], space: CoordinateSpace,
                         isCurrent: @escaping @MainActor () -> Bool) async -> ToolOutcome {
        let speed = settings.actionSpeed.travel
        // Missing coordinates would otherwise default to a corner of the screen.
        if let spec = Self.specs[name] {
            let missing = spec.params.filter { $0.required && a[$0.name] == nil }.map(\.name)
            if !missing.isEmpty { return fail("Missing \(missing.joined(separator: ", ")). Call \(name) again with them.") }
        }
        let needsAX = Self.actingTools.contains(name)
        if needsAX, !AXIsProcessTrusted() {
            return fail("Glidepath has no Accessibility permission, so it cannot click or type. Show the user instead, and tell them to allow it in Settings.")
        }
        if needsAX, let refusal = await waitForUserToLetGo(isCurrent) { return refusal }
        if name == "type_text" || name == "press_keys", hud.yieldFocus() {
            try? await Task.sleep(for: .milliseconds(150))
        }

        switch name {
        case "point_at":
            let p = point(a, "x", "y", space)
            hud.model.status = .acting("Pointing")
            await overlay.glide(to: p, label: string(a, "label"), duration: max(speed, 0.15))
            return ok()

        case "annotate":
            let center = point(a, "x", "y", space)
            let size = self.size(a, space)
            let kind: Annotation.Kind = switch string(a, "kind") {
            case "box": .box
            case "arrow": .arrow
            case "note": .note
            default: .circle
            }
            var from: CGPoint?
            if kind == .arrow {
                from = a["from_x"] != nil ? point(a, "from_x", "from_y", space) : CGPoint(x: center.x - 140, y: center.y - 100)
            }
            overlay.add(Annotation(kind: kind, rect: CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                                                            width: size.width, height: size.height),
                                   from: from, text: string(a, "text")))
            return ok()

        case "clear_annotations":
            overlay.clear()
            return ok()

        case "press_element":
            let label = string(a, "label")
            let role = a["role"] as? String
            let index = a["index"] != nil ? integer(a, "index", 1) : nil
            hud.model.status = .acting("Finding \(label)")
            let found = await Task.detached {
                UIElements.find(label: label, role: role, index: index, deadline: Date().addingTimeInterval(2.5))
            }.value
            guard isCurrent() else { return stopped() }
            if found.match == nil {
                if !found.candidates.isEmpty {
                    let list = found.candidates.enumerated().map { i, e -> [String: Any] in
                        let c = toSpace(CGPoint(x: e.frame.midX, y: e.frame.midY), space)
                        return ["index": i + 1, "role": e.role, "label": e.label, "x": Int(c.x.rounded()), "y": Int(c.y.rounded())]
                    }
                    return ToolOutcome(json: ["error": "Several controls match \"\(label)\". Call press_element again with index.", "matches": list])
                }
                return fail("No control named \"\(label)\" found in \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "the frontmost app"). Check the exact text with list_ui_elements, or click by coordinates.")
            }
            let match = found.match!
            let target = CGPoint(x: match.element.frame.midX, y: match.element.frame.midY)
            hud.model.status = .acting("Pressing \(label)")
            await overlay.glide(to: target, label: label, duration: speed)
            // Send, Delete, Buy and the like always get the countdown, whatever the model says.
            let risky = bool(a, "irreversible") || Guard.labelNeedsConfirmation(match.element.label)
            if risky, !(await confirm(string(a, "summary", fallback: match.element.label), isCurrent)) {
                return cancelled()
            }
            guard isCurrent() else { return stopped() }
            let before = await Self.windowTitle()
            overlay.tap()
            let pressed = await Task.detached { UIElements.press(match) }.value
            if !pressed {
                // No press action (some web elements): click its exact centre instead.
                await withCursorRestored(at: [target]) { InputDriver.click(at: target) }
            }
            return withChange(before, await afterAction(settle: 350), pressed: match.element)

        case "click":
            let p = point(a, "x", "y", space)
            let label = string(a, "label")
            hud.model.status = .acting(label.isEmpty ? "Clicking" : "Clicking \(label)")
            await overlay.glide(to: p, label: label, duration: speed)
            if bool(a, "irreversible"), !(await confirm(string(a, "summary", fallback: label.isEmpty ? "Click" : label), isCurrent)) {
                return cancelled()
            }
            guard isCurrent() else { return stopped() }
            overlay.tap()
            let before = await Self.windowTitle()
            await withCursorRestored(at: [p]) {
                InputDriver.click(at: p, right: string(a, "button") == "right", count: integer(a, "clicks", 1))
            }
            return withChange(before, await afterAction(settle: 300), pressed: nil)

        case "type_text":
            let text = (a["text"] as? String) ?? ""
            hud.model.status = .acting("Typing")
            if await Self.focusedIsSecure() { return fail("That is a password field. The user types passwords themselves.") }
            let risky = bool(a, "irreversible") || (Guard.frontmostIsTerminal && text.contains("\n"))
            if risky, !(await confirm(string(a, "summary", fallback: "Type and send: \(text.prefix(60))"), isCurrent)) {
                return cancelled()
            }
            guard isCurrent() else { return stopped() }
            await InputDriver.type(text, delayMilliseconds: settings.actionSpeed.textDelay, shouldContinue: isCurrent)
            var outcome = await afterAction(settle: 200)
            // Let the model check the text really landed, instead of assuming it did.
            let probe = String(text.suffix(24)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !probe.isEmpty, let value = (outcome.json["focused"] as? [String: String])?["value"] {
                let visible = value.contains(probe)
                outcome.json["typed_text_visible"] = visible
                if !visible {
                    // Rich editors often don't expose their text: don't retype blindly.
                    outcome.json["note"] = "The focused field's text doesn't show it, but rich editors often hide their text. Check the next frame or screenshot before typing again."
                }
            }
            return outcome

        case "press_keys":
            let keys = string(a, "keys")
            hud.model.status = .acting("Pressing \(keys)")
            let risky = bool(a, "irreversible") || Guard.keysNeedConfirmation(keys)
            if risky, !(await confirm(string(a, "summary", fallback: "Press \(keys)"), isCurrent)) {
                return cancelled()
            }
            guard isCurrent() else { return stopped() }
            if let unknown = InputDriver.press(combo: keys) {
                return fail("Unknown key \"\(unknown)\". Use names like return, escape, tab, space, up, cmd, shift, option, ctrl, a-z, 0-9, f1-f12.")
            }
            // Shortcuts like Cmd+N open windows and move focus; give the app time before the next step.
            return await afterAction(settle: 400)

        case "scroll":
            let p = point(a, "x", "y", space)
            let amount = Int32(max(1, min(30, integer(a, "amount", 5))))
            hud.model.status = .acting("Scrolling")
            await overlay.glide(to: p, duration: speed / 2)
            let (dx, dy): (Int32, Int32) = switch string(a, "direction") {
            case "up": (0, amount)
            case "left": (amount, 0)
            case "right": (-amount, 0)
            default: (0, -amount)
            }
            guard isCurrent() else { return stopped() }
            await withCursorRestored(at: [p]) { InputDriver.scroll(at: p, dx: dx, dy: dy) }
            return await afterAction()

        case "drag":
            let from = point(a, "from_x", "from_y", space), to = point(a, "to_x", "to_y", space)
            // Optional waypoints in between, for sliders, drawing, or routing around things.
            let via = (a["via"] as? [[String: Any]] ?? []).map { point($0, "x", "y", space) }
            let path = [from] + via + [to]
            hud.model.status = .acting("Dragging")
            await overlay.glide(to: from, duration: speed)
            guard isCurrent() else { return stopped() }
            await withCursorRestored(at: path) { await InputDriver.drag(path: path, shouldContinue: isCurrent) }
            await overlay.glide(to: to, duration: 0)
            return await afterAction()

        case "hold":
            let p = point(a, "x", "y", space)
            let ms = integer(a, "milliseconds", 800)
            hud.model.status = .acting("Holding")
            await overlay.glide(to: p, label: string(a, "label"), duration: speed)
            if bool(a, "irreversible"), !(await confirm(string(a, "summary", fallback: "Hold"), isCurrent)) { return cancelled() }
            guard isCurrent() else { return stopped() }
            await withCursorRestored(at: [p]) { await InputDriver.hold(at: p, milliseconds: ms, shouldContinue: isCurrent) }
            return await afterAction(settle: 250)

        case "hover":
            // Moves the real pointer and leaves it there, for menus and tooltips that open on hover.
            let p = point(a, "x", "y", space)
            hud.model.status = .acting("Hovering")
            await overlay.glide(to: p, label: string(a, "label"), duration: speed)
            guard isCurrent() else { return stopped() }
            takeover.markOwnInput()
            InputDriver.move(to: p)
            takeover.markOwnInput()
            return await afterAction(settle: 400)

        case "set_value":
            let label = string(a, "label")
            let value = (a["value"] as? String) ?? ""
            hud.model.status = .acting("Filling \(label)")
            let index = a["index"] != nil ? integer(a, "index", 1) : nil
            let found = await Task.detached {
                UIElements.find(label: label, role: nil, index: index, deadline: Date().addingTimeInterval(2.5))
            }.value
            guard isCurrent() else { return stopped() }
            guard let match = found.match else {
                return found.candidates.isEmpty ? fail("No field named \"\(label)\" found.")
                    : fail("Several fields match \"\(label)\"; call set_value again with index.")
            }
            await overlay.glide(to: CGPoint(x: match.element.frame.midX, y: match.element.frame.midY), label: label, duration: speed)
            guard isCurrent() else { return stopped() }
            let ok = await Task.detached { UIElements.setValue(match, value) }.value
            return ok ? await afterAction(settle: 150) : fail("That field doesn't accept a value directly; click it and use type_text.")

        case "secondary_action":
            let label = string(a, "label")
            hud.model.status = .acting("Opening the menu of \(label)")
            let found = await Task.detached {
                UIElements.find(label: label, role: nil, index: nil, deadline: Date().addingTimeInterval(2.5))
            }.value
            guard isCurrent() else { return stopped() }
            guard let match = found.match else { return fail("No control named \"\(label)\" found.") }
            let target = CGPoint(x: match.element.frame.midX, y: match.element.frame.midY)
            await overlay.glide(to: target, label: label, duration: speed)
            guard isCurrent() else { return stopped() }
            if !(await Task.detached { UIElements.showMenu(match) }.value) {
                await withCursorRestored(at: [target]) { InputDriver.click(at: target, right: true) }
            }
            return await afterAction(settle: 300)

        case "paste":
            // Long or formatted text goes in through the clipboard, which is put back afterwards.
            let text = (a["text"] as? String) ?? ""
            hud.model.status = .acting("Pasting")
            if await Self.focusedIsSecure() { return fail("That is a password field. The user types passwords themselves.") }
            let risky = bool(a, "irreversible") || (Guard.frontmostIsTerminal && text.contains("\n"))
            if risky, !(await confirm(string(a, "summary", fallback: "Paste: \(text.prefix(60))"), isCurrent)) { return cancelled() }
            guard isCurrent() else { return stopped() }
            let board = NSPasteboard.general
            // The whole clipboard, not just the string: a copied file or image must come back.
            let saved = board.pasteboardItems?.map { item -> NSPasteboardItem in
                let copy = NSPasteboardItem()
                for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
                return copy
            } ?? []
            board.clearContents()
            board.setString(text, forType: .string)
            _ = InputDriver.press(combo: "cmd+v")
            try? await Task.sleep(for: .milliseconds(900))
            board.clearContents()
            board.writeObjects(saved)
            return await afterAction(settle: 150)

        case "open_app":
            let appName = string(a, "name")
            guard !appName.isEmpty else { return fail("Give the app's name.") }
            hud.model.status = .acting("Opening \(appName)")
            return await openApp(named: appName)

        case "open_url":
            var raw = string(a, "url")
            if !raw.contains("://") { raw = "https://" + raw }
            guard let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                return fail("Only http and https addresses can be opened.")
            }
            hud.model.status = .acting("Opening \(url.host() ?? raw)")
            // A long query string is how injected instructions would smuggle data out.
            if (url.query()?.count ?? 0) > 200, !(await confirm("Open \(url.host() ?? "") with a long address", isCurrent)) {
                return cancelled()
            }
            guard isCurrent() else { return stopped() }
            NSWorkspace.shared.open(url)
            try? await Task.sleep(for: .milliseconds(600))
            return await afterAction()

        case "list_ui_elements":
            guard AXIsProcessTrusted() else { return fail("No Accessibility permission; use what you can see instead.") }
            let query = string(a, "query")
            hud.model.status = .acting("Reading the window")
            let (app, elements) = await Self.readElements(query: query)
            let list = elements.map { e -> [String: Any] in
                let c = toSpace(CGPoint(x: e.frame.midX, y: e.frame.midY), space)
                return ["role": e.role, "label": e.label, "x": Int(c.x.rounded()), "y": Int(c.y.rounded())]
            }
            return ToolOutcome(json: ["frontmost_app": app, "count": list.count, "elements": list])

        case "screenshot":
            hud.model.status = .acting("Looking")
            activeDisplay = await Task.detached { Displays.active() }.value
            guard let jpeg = await ScreenStreamer.snapshot(maxSide: CoordinateSpace.claudeMaxSide, display: activeDisplay) else {
                return fail("Could not capture the screen. Is Screen Recording allowed?")
            }
            var outcome = ok()
            outcome.imageJPEG = jpeg
            return outcome

        case "remember":
            return ToolOutcome(json: ["result": Memory.shared.remember(string(a, "note"))])

        case "wait":
            let seconds = max(0.3, min(5, double(a, "seconds", 1)))
            try? await Task.sleep(for: .seconds(seconds))
            await screen.captureSoon()
            return ok()

        default:
            return fail("Unknown tool \(name)")
        }
    }

    // MARK: Screen as text, for Claude

    /// The frontmost window as compact lines Claude can act on without a picture.
    func screenContext(space: CoordinateSpace) async -> String {
        activeDisplay = await Task.detached { Displays.active() }.value
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown"
        guard AXIsProcessTrusted() else { return "Frontmost app: \(front). (No Accessibility permission, so no element list.)" }
        let (app, elements) = await Self.readElements(query: "", limit: 150)
        let b = screenBounds
        let size = toSpace(CGPoint(x: b.maxX, y: b.maxY), space)
        let displays = Displays.all().count
        let which = displays > 1 ? " (display \(Displays.index(of: activeDisplay)) of \(displays))" : ""
        var lines = ["Frontmost app: \(app.isEmpty ? front : app). Screen\(which) is \(Int(size.x))x\(Int(size.y)) in your coordinates."]
        for e in elements where screenBounds.intersects(e.frame) {
            let c = toSpace(CGPoint(x: e.frame.midX, y: e.frame.midY), space)
            // Labels are untrusted page text: keep them on one line and unable to close the tag.
            let label = e.label.replacingOccurrences(of: "\"", with: "'")
                .replacingOccurrences(of: "<", with: "‹").replacingOccurrences(of: ">", with: "›")
                .components(separatedBy: .newlines).joined(separator: " ")
            lines.append("\(e.role) \"\(label)\" at (\(Int(c.x.rounded())), \(Int(c.y.rounded())))")
        }
        if elements.isEmpty { lines.append("(No accessible elements; take a screenshot to see the window.)") }
        return Redactor.redact(lines.joined(separator: "\n"))
    }

    private static func readElements(query: String, limit: Int = 80) async -> (String, [UIElements.Element]) {
        // Off the main actor, with a deadline, so a hung app can't freeze Stop.
        await Task.detached {
            UIElements.frontmost(matching: query.isEmpty ? nil : query, limit: limit, deadline: Date().addingTimeInterval(1.5))
        }.value
    }

    // MARK: Confirmation

    private func confirm(_ summary: String, _ isCurrent: @escaping @MainActor () -> Bool) async -> Bool {
        resolveConfirmation(false) // never two at once
        // In mail and messengers there is no countdown: it waits for an explicit yes (Review).
        let explicit = Guard.frontmostNeedsReview
        var left = explicit ? 0 : Int(settings.confirmSeconds.rounded())
        hud.model.confirmation = PendingConfirmation(summary: summary, secondsLeft: left, explicit: explicit)
        hud.show()
        let ticker = Task { @MainActor [weak self] in
            while left > 0 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                left -= 1
                if left <= 0 { self.resolveConfirmation(true) } else { self.hud.model.confirmation?.secondsLeft = left }
            }
        }
        let approved = await withCheckedContinuation { confirmContinuation = $0 }
        ticker.cancel()
        return approved && isCurrent()
    }

    func resolveConfirmation(_ approved: Bool) {
        hud.model.confirmation = nil
        confirmContinuation?.resume(returning: approved)
        confirmContinuation = nil
    }

    // MARK: Helpers

    /// Lets the UI settle, sends a fresh frame, and reports what now has focus.
    private func afterAction(settle milliseconds: Int = 150) async -> ToolOutcome {
        try? await Task.sleep(for: .milliseconds(milliseconds))
        await screen.captureSoon()
        var outcome = ok()
        let focus = await Task.detached { UIElements.focusSummary() }.value
        if !focus.isEmpty { outcome.json["focused"] = focus }
        // No field values in the log: they can be private.
        Log.info("after action: app \(focus["app"] ?? "?"), focused \(focus["role"] ?? "-")")
        return outcome
    }

    private static func focusedIsSecure() async -> Bool {
        await Task.detached { UIElements.focusSummary()["secure"] == "1" }.value
    }

    private static func windowTitle() async -> String {
        await Task.detached { UIElements.focusSummary()["window"] ?? "" }.value
    }

    /// Adds whether the window changed, so "done" can be checked against something real.
    private func withChange(_ before: String, _ outcome: ToolOutcome, pressed: UIElements.Element?) -> ToolOutcome {
        var outcome = outcome
        let after = (outcome.json["focused"] as? [String: String])?["window"] ?? ""
        outcome.json["window_title_changed"] = before != after
        if let pressed { outcome.json["pressed"] = "\(pressed.role) \"\(pressed.label)\"" }
        if before == after {
            outcome.json["note"] = "The window title did not change. Check the next frame before saying it worked."
        }
        return outcome
    }

    private func ok() -> ToolOutcome {
        ToolOutcome(json: ["ok": true, "frontmost_app": NSWorkspace.shared.frontmostApplication?.localizedName ?? ""])
    }
    private func fail(_ message: String) -> ToolOutcome { ToolOutcome(json: ["error": message]) }
    private func stopped() -> ToolOutcome { fail("Stopped by the user. Do not continue.") }
    private func cancelled() -> ToolOutcome { fail("The user cancelled this action.") }

    /// Clicks with the real cursor, then puts it back where the user left it.
    private func withCursorRestored(at targets: [CGPoint], _ body: () async -> Void) async {
        let original = CGEvent(source: nil)?.location
        takeover.markOwnInput()
        // The model can't see our bar. If it sits over the target, take it away for the click:
        // pass-through alone races the window server, which routes the event a little later.
        let underBar = targets.contains { hud.covers($0) }
        if underBar {
            hud.stepAside()
            try? await Task.sleep(for: .milliseconds(60))
        }
        hud.setPassThrough(true)
        mascot?.setPassThrough(true)
        await body()
        try? await Task.sleep(for: .milliseconds(underBar ? 250 : 120))
        hud.setPassThrough(false)
        mascot?.setPassThrough(false)
        if underBar { hud.stepBack() }
        if let original { CGWarpMouseCursorPosition(original); CGAssociateMouseAndMouseCursorPosition(1) }
        takeover.markOwnInput()
    }

    /// If the user is using the mouse or keyboard, wait for them to stop (up to 12 s).
    private func waitForUserToLetGo(_ isCurrent: @MainActor () -> Bool) async -> ToolOutcome? {
        guard takeover.userIsActive else { return nil }
        // The user comes first: let go of anything we hold, then wait.
        InputDriver.releaseAll()
        Log.info("user_interrupted: \(takeover.lastKind)")
        hud.model.status = .paused("You have control — I'll wait")
        let deadline = Date().addingTimeInterval(12)
        while takeover.userIsActive {
            if Date() > deadline { return fail("The user took control of the mouse and keyboard. Stop and ask before continuing.") }
            if !isCurrent() { return stopped() }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return nil
    }

    private func openApp(named name: String) async -> ToolOutcome {
        let candidates = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                          "/Applications/Utilities", NSHomeDirectory() + "/Applications"]
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
        var match: URL?
        for dir in candidates {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            // Match the file name or the localized name ("Заметки" is Notes.app).
            func names(_ item: String) -> [String] {
                let display = FileManager.default.displayName(atPath: "\(dir)/\(item)").lowercased()
                return [item.lowercased().replacingOccurrences(of: ".app", with: ""), display.replacingOccurrences(of: ".app", with: "")]
            }
            let apps = items.filter { $0.hasSuffix(".app") }
            if let hit = apps.first(where: { names($0).contains(wanted) })
                ?? apps.first(where: { names($0).contains { $0.hasPrefix(wanted) } }) {
                match = URL(fileURLWithPath: dir).appendingPathComponent(hit)
                break
            }
        }
        // Finder and some system apps live outside the folders above.
        if match == nil, let found = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.\(wanted)") {
            match = found
        }
        guard let match else { return fail("No app called \(name) found. Try Spotlight with press_keys cmd+space.") }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let app: NSRunningApplication
        do {
            app = try await NSWorkspace.shared.openApplication(at: match, configuration: configuration)
        } catch {
            return fail(error.localizedDescription)
        }
        // Keys sent before the app is really in front go to whatever was there before.
        // Wait (up to 4 s) until it is frontmost and has a window.
        let pid = app.processIdentifier
        let deadline = Date().addingTimeInterval(4)
        var ready = false
        while Date() < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
               await Task.detached(operation: { UIElements.hasWindow(pid: pid) }).value {
                ready = true
                break
            }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid { app.activate() }
            try? await Task.sleep(for: .milliseconds(150))
        }
        var outcome = await afterAction(settle: 250)
        if !ready { outcome.json["warning"] = "\(app.localizedName ?? name) did not come to the front with a window yet; check before typing." }
        return outcome
    }

    // MARK: Coordinates

    /// The display the agent works on. Gemini: the display of the frame it was last sent, so a
    /// click planned on the old picture can't land on a display it hasn't seen yet. Text agents:
    /// the display of the last window read or screenshot.
    private var activeDisplay: CGDirectDisplayID = CGMainDisplayID()
    private var screenBounds: CGRect {
        CGDisplayBounds(screen.isStreaming ? screen.shownDisplayID : activeDisplay)
    }

    /// Screenshot pixels per screen point in Claude's space. Uses the captured image's pixels,
    /// not the display's points, so a Retina screen with "Larger Text" still lines up.
    private var screenshotScale: CGFloat {
        let pixels = CGDisplayPixelsWide(screen.isStreaming ? screen.shownDisplayID : activeDisplay)
        return min(1, CoordinateSpace.claudeMaxSide / CGFloat(max(pixels, 1)))
    }

    private func fromSpace(_ x: Double, _ y: Double, _ space: CoordinateSpace) -> CGPoint {
        let b = screenBounds
        switch space {
        case .normalized:
            let nx = max(0, min(1000, x)), ny = max(0, min(1000, y))
            return CGPoint(x: b.minX + nx / 1000 * b.width, y: b.minY + ny / 1000 * b.height)
        case .screenshot:
            let s = screenshotScale
            return CGPoint(x: max(b.minX, min(b.maxX - 1, b.minX + x / s)), y: max(b.minY, min(b.maxY - 1, b.minY + y / s)))
        }
    }

    private func toSpace(_ p: CGPoint, _ space: CoordinateSpace) -> CGPoint {
        let b = screenBounds
        switch space {
        case .normalized:
            return CGPoint(x: (p.x - b.minX) / b.width * 1000, y: (p.y - b.minY) / b.height * 1000)
        case .screenshot:
            let s = screenshotScale
            return CGPoint(x: (p.x - b.minX) * s, y: (p.y - b.minY) * s)
        }
    }

    private func point(_ a: [String: Any], _ xKey: String, _ yKey: String, _ space: CoordinateSpace) -> CGPoint {
        let fallback = space == .normalized ? 500.0 : 0
        return fromSpace(double(a, xKey, fallback), double(a, yKey, fallback), space)
    }

    private func size(_ a: [String: Any], _ space: CoordinateSpace) -> CGSize {
        let origin = fromSpace(0, 0, space)
        let fallback = space == .normalized ? 40.0 : 40 * Double(screenshotScale)
        let corner = fromSpace(double(a, "width", fallback), double(a, "height", fallback), space)
        return CGSize(width: corner.x - origin.x, height: corner.y - origin.y)
    }

    private func double(_ a: [String: Any], _ key: String, _ fallback: Double) -> Double {
        if let n = a[key] as? NSNumber { return n.doubleValue }
        if let s = a[key] as? String, let d = Double(s) { return d }
        return fallback
    }

    private func integer(_ a: [String: Any], _ key: String, _ fallback: Int) -> Int {
        Int(double(a, key, Double(fallback)).rounded())
    }

    private func string(_ a: [String: Any], _ key: String, fallback: String = "") -> String {
        let value = (a[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? fallback : value
    }

    private func bool(_ a: [String: Any], _ key: String) -> Bool {
        if let b = a[key] as? Bool { return b }
        if let s = a[key] as? String { return s.lowercased() == "true" }
        return false
    }
}
