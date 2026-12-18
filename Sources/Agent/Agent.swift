import AppKit
import ApplicationServices
import AVFoundation

/// Ties the Live session, mic, speaker, screen feed, overlay and HUD together
/// and runs the model's tool calls on the Mac.
@MainActor
final class Agent {
    let hud = HUDController()
    let overlay = OverlayController()
    let settingsWindow = SettingsWindowController()

    private let settings = Settings.shared
    private let screen = ScreenStreamer()
    private var audio: AudioIO?
    private var client: LiveClient?
    private let takeover = TakeoverMonitor()

    private var running = false
    /// Bumped by Stop; work started under an older epoch is abandoned.
    private var epoch = 0
    private var actionQueue: Task<Void, Never>?
    private var confirmContinuation: CheckedContinuation<Bool, Never>?
    private var speakingUntil = Date.distantPast
    /// Set by Stop: action calls are refused until the user speaks or types again.
    private var stopLatched = false
    /// Calls the server withdrew; they get no response.
    private var cancelledIDs: Set<String> = []
    private var queuedIDs: Set<String> = []
    private var currentCallID: String?
    private var awaitingTurnAfterStop = false
    private var turnToken = 0

    init() {
        let m = hud.model
        m.onSubmit = { [weak self] text in self?.submit(text) }
        m.onStop = { [weak self] in self?.stopTask() }
        m.onToggleMic = { [weak self] in self?.toggleMic() }
        m.onClose = { [weak self] in self?.endSession() }
        m.onSettings = { [weak self] in self?.settingsWindow.show() }
        m.onConfirmNow = { [weak self] in self?.resolveConfirmation(true) }
        m.onCancelConfirm = { [weak self] in self?.resolveConfirmation(false) }
        takeover.onDoubleEscape = { [weak self] in self?.stopTask() }
    }

    // MARK: Session

    /// The global shortcut: open and start, or minimise.
    func toggle() {
        if hud.isVisible {
            hud.hide()
        } else {
            hud.show()
            overlay.show()
            if !running { startSession() }
        }
    }

    func startSession() {
        guard !running else { return }
        guard !settings.apiKey.isEmpty else {
            hud.model.status = .error("Add a Gemini API key in Settings")
            settingsWindow.show()
            return
        }
        guard CGPreflightScreenCaptureAccess() else {
            hud.model.status = .error("Allow Screen Recording in Settings")
            settingsWindow.show()
            return
        }
        if !AXIsProcessTrusted() {
            hud.model.modelLine = "Accessibility is off: I can point and draw, but not click or type."
        }

        running = true
        hud.model.status = .connecting
        overlay.show()
        takeover.start()

        let client = LiveClient(config: .init(
            apiKey: settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            model: settings.model,
            voice: settings.voice,
            systemInstruction: ToolCatalog.systemInstruction(custom: settings.customInstructions),
            functionDeclarations: ToolCatalog.declarations))
        client.onEvent = { [weak self] event in self?.handle(event) }
        self.client = client
        client.connect()

        screen.onFrame = { [weak self] jpeg in self?.client?.sendFrame(jpeg) }
    }

    func endSession() {
        teardown()
        overlay.hide()
        hud.model.status = .idle
        hud.model.userLine = ""
        hud.model.modelLine = ""
        hud.hide()
    }

    /// Disarm everything: pending actions, the countdown, media and the socket.
    private func teardown() {
        epoch += 1
        resolveConfirmation(false)
        actionQueue?.cancel()
        actionQueue = nil
        cancelledIDs.removeAll()
        queuedIDs.removeAll()
        currentCallID = nil
        stopLatched = false
        awaitingTurnAfterStop = false
        running = false
        screen.stop()
        audio?.stop()
        audio = nil
        client?.close()
        client = nil
        takeover.stop()
        overlay.clear()
    }

    private func startMedia() {
        screen.start()
        guard audio == nil else { return }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor in
                guard let self, self.running else { return }
                guard granted else {
                    self.hud.model.micMuted = true
                    self.hud.model.modelLine = "Microphone is off. You can still type."
                    return
                }
                let audio = AudioIO()
                audio.onMicChunk = { [weak self] chunk in
                    Task { @MainActor in self?.client?.sendAudio(chunk) }
                }
                audio.onLevel = { [weak self] level in
                    Task { @MainActor in self?.hud.model.level = level }
                }
                audio.onProblem = { [weak self] message in
                    Task { @MainActor in self?.hud.model.modelLine = message }
                }
                do {
                    try audio.start()
                    audio.setMuted(self.hud.model.micMuted)
                    self.audio = audio
                } catch {
                    self.hud.model.status = .error("Audio: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: Live events

    private func handle(_ event: LiveEvent) {
        switch event {
        case .ready:
            hud.model.status = .listening
            startMedia()
        case .audio(let pcm):
            audio?.play(pcm24k: pcm)
            // 24 kHz, 2 bytes a sample.
            let seconds = Double(pcm.count) / 48_000
            speakingUntil = max(speakingUntil, Date()) + seconds
            if case .acting = hud.model.status {} else { hud.model.status = .speaking }
        case .userTranscript(let text):
            // Speech that overlaps the Stop itself ("stop!") must not unlatch it;
            // only speech after the model has closed that turn does.
            if !awaitingTurnAfterStop { stopLatched = false }
            if hud.model.status == .speaking || hud.model.status == .listening { hud.model.modelLine = "" }
            hud.model.userLine = appendLine(hud.model.userLine, text)
        case .modelTranscript(let text):
            hud.model.modelLine = appendLine(hud.model.modelLine, text)
        case .interrupted:
            audio?.flushPlayback()
            speakingUntil = .distantPast
            hud.model.status = .listening
        case .turnComplete:
            hud.model.userLine = ""
            awaitingTurnAfterStop = false
            turnToken += 1
            let token = turnToken
            let remaining = speakingUntil.timeIntervalSinceNow
            Task {
                if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
                if token == self.turnToken, self.hud.model.status == .speaking { self.hud.model.status = .listening }
            }
        case .toolCalls(let calls):
            enqueue(calls)
        case .toolCancelled(let ids):
            // Only abort the action in progress if it is one of the withdrawn calls.
            let pending = Set(ids).intersection(queuedIDs)
            cancelledIDs.formUnion(pending)
            if let current = currentCallID, pending.contains(current) {
                epoch += 1
                resolveConfirmation(false)
            }
        case .closed(let reason, let willReconnect):
            if willReconnect {
                hud.model.status = .connecting
            } else {
                teardown()
                hud.model.status = .error("Disconnected: \(reason)")
            }
        }
    }

    private func appendLine(_ current: String, _ piece: String) -> String {
        let joined = current + piece
        return joined.count > 400 ? String(joined.suffix(400)) : joined
    }

    // MARK: User controls

    private func submit(_ text: String) {
        if !running { startSession() }
        stopLatched = false
        hud.model.userLine = text
        hud.model.modelLine = ""
        // Hand the keyboard back to the app underneath, so keys the model sends don't land in our field.
        hud.yieldFocus()
        client?.sendText(text)
    }

    private func toggleMic() {
        hud.model.micMuted.toggle()
        audio?.setMuted(hud.model.micMuted)
        if hud.model.micMuted { client?.sendAudioStreamEnd() }
    }

    /// Stop the current task but keep the session open.
    func stopTask() {
        guard running else { return }
        epoch += 1
        stopLatched = true
        awaitingTurnAfterStop = true
        resolveConfirmation(false)
        audio?.flushPlayback()
        speakingUntil = .distantPast
        overlay.clear()
        hud.model.status = .listening
        hud.model.modelLine = "Stopped."
        client?.sendText("[The user pressed Stop. Abandon the current task immediately, do not take any more actions, and wait quietly for new instructions.]")
    }

    // MARK: Tool execution

    private func enqueue(_ calls: [ToolCall]) {
        let previous = actionQueue
        let startEpoch = epoch
        // Answers go to the session that asked, never to one opened later.
        let owner = client
        queuedIDs.formUnion(calls.map(\.id))
        actionQueue = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            var responses: [[String: Any]] = []
            for call in calls {
                let result: [String: Any]
                if self.stopLatched || self.epoch != startEpoch || self.cancelledIDs.contains(call.id) {
                    result = self.stopped()
                } else {
                    self.currentCallID = call.id
                    result = await self.run(call, epoch: startEpoch)
                    self.currentCallID = nil
                }
                self.queuedIDs.remove(call.id)
                if self.cancelledIDs.remove(call.id) != nil { continue }
                responses.append(["id": call.id, "name": call.name, "response": result])
            }
            if let owner, owner === self.client { owner.sendToolResponses(responses) }
            if self.running {
                switch self.hud.model.status {
                case .acting, .paused: self.hud.model.status = .listening
                default: break
                }
            }
        }
    }

    private func run(_ call: ToolCall, epoch startEpoch: Int) async -> [String: Any] {
        let a = call.args
        let speed = settings.actionSpeed.travel
        let needsAX = ["click", "type_text", "press_keys", "scroll", "drag"].contains(call.name)
        if needsAX, !AXIsProcessTrusted() {
            return ["error": "Glidepath has no Accessibility permission, so it cannot click or type. Show the user instead, and tell them to allow it in Settings."]
        }
        if needsAX, let refusal = await waitForUserToLetGo(epoch: startEpoch) { return refusal }
        if call.name == "type_text" || call.name == "press_keys", hud.yieldFocus() {
            try? await Task.sleep(for: .milliseconds(150))
        }

        switch call.name {
        case "point_at":
            let p = point(a, "x", "y")
            hud.model.status = .acting("Pointing")
            await overlay.glide(to: p, label: string(a, "label"), duration: max(speed, 0.15))
            return ok()

        case "annotate":
            let center = point(a, "x", "y")
            let size = self.size(a)
            let kind: Annotation.Kind = switch string(a, "kind") {
            case "box": .box
            case "arrow": .arrow
            case "note": .note
            default: .circle
            }
            var from: CGPoint?
            if kind == .arrow {
                from = a["from_x"] != nil ? point(a, "from_x", "from_y")
                    : CGPoint(x: center.x - 140, y: center.y - 100)
            }
            overlay.add(Annotation(kind: kind, rect: CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                                                            width: size.width, height: size.height),
                                   from: from, text: string(a, "text")))
            return ok()

        case "clear_annotations":
            overlay.clear()
            return ok()

        case "click":
            let p = point(a, "x", "y")
            let label = string(a, "label")
            hud.model.status = .acting(label.isEmpty ? "Clicking" : "Clicking \(label)")
            await overlay.glide(to: p, label: label, duration: speed)
            if bool(a, "irreversible"), !(await confirm(string(a, "summary", fallback: label.isEmpty ? "Click" : label), epoch: startEpoch)) {
                return ["error": "The user cancelled this action."]
            }
            guard epoch == startEpoch else { return stopped() }
            overlay.tap()
            await withCursorRestored {
                InputDriver.click(at: p, right: string(a, "button") == "right", count: integer(a, "clicks", 1))
            }
            return await afterAction()

        case "type_text":
            let text = string(a, "text")
            hud.model.status = .acting("Typing")
            let risky = bool(a, "irreversible") || (Guard.frontmostIsTerminal && text.contains("\n"))
            if risky, !(await confirm(string(a, "summary", fallback: "Type and send: \(text.prefix(60))"), epoch: startEpoch)) {
                return ["error": "The user cancelled this action."]
            }
            guard epoch == startEpoch else { return stopped() }
            await InputDriver.type(text) { [weak self] in self?.epoch == startEpoch }
            return await afterAction()

        case "press_keys":
            let keys = string(a, "keys")
            hud.model.status = .acting("Pressing \(keys)")
            let risky = bool(a, "irreversible") || Guard.keysNeedConfirmation(keys)
            if risky, !(await confirm(string(a, "summary", fallback: "Press \(keys)"), epoch: startEpoch)) {
                return ["error": "The user cancelled this action."]
            }
            guard epoch == startEpoch else { return stopped() }
            if let unknown = InputDriver.press(combo: keys) {
                return ["error": "Unknown key \"\(unknown)\". Use names like return, escape, tab, space, up, cmd, shift, option, ctrl, a-z, 0-9, f1-f12."]
            }
            return await afterAction()

        case "scroll":
            let p = point(a, "x", "y")
            let amount = Int32(max(1, min(30, integer(a, "amount", 5))))
            hud.model.status = .acting("Scrolling")
            await overlay.glide(to: p, duration: speed / 2)
            let (dx, dy): (Int32, Int32) = switch string(a, "direction") {
            case "up": (0, amount)
            case "left": (amount, 0)
            case "right": (-amount, 0)
            default: (0, -amount)
            }
            guard epoch == startEpoch else { return stopped() }
            await withCursorRestored { InputDriver.scroll(at: p, dx: dx, dy: dy) }
            return await afterAction()

        case "drag":
            let from = point(a, "from_x", "from_y"), to = point(a, "to_x", "to_y")
            hud.model.status = .acting("Dragging")
            await overlay.glide(to: from, duration: speed)
            guard epoch == startEpoch else { return stopped() }
            await withCursorRestored { await InputDriver.drag(from: from, to: to) }
            await overlay.glide(to: to, duration: 0)
            return await afterAction()

        case "open_app":
            let name = string(a, "name")
            guard !name.isEmpty else { return ["error": "Give the app's name."] }
            hud.model.status = .acting("Opening \(name)")
            return await openApp(named: name)

        case "open_url":
            var raw = string(a, "url")
            if !raw.contains("://") { raw = "https://" + raw }
            guard let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                return ["error": "Only http and https addresses can be opened."]
            }
            hud.model.status = .acting("Opening \(url.host() ?? raw)")
            // A long query string is how injected instructions would smuggle data out.
            if (url.query()?.count ?? 0) > 200,
               !(await confirm("Open \(url.host() ?? "") with a long address", epoch: startEpoch)) {
                return ["error": "The user cancelled this action."]
            }
            guard epoch == startEpoch else { return stopped() }
            NSWorkspace.shared.open(url)
            try? await Task.sleep(for: .milliseconds(600))
            return await afterAction()

        case "list_ui_elements":
            let query = string(a, "query")
            hud.model.status = .acting("Reading the window")
            // Off the main actor, with a deadline, so a hung app can't freeze Stop.
            let (app, elements) = await Task.detached {
                UIElements.frontmost(matching: query.isEmpty ? nil : query, deadline: Date().addingTimeInterval(1.5))
            }.value
            let bounds = CGDisplayBounds(CGMainDisplayID())
            let list = elements.map { e -> [String: Any] in
                [
                    "role": e.role,
                    "label": e.label,
                    "x": Int(((e.frame.midX - bounds.minX) / bounds.width * 1000).rounded()),
                    "y": Int(((e.frame.midY - bounds.minY) / bounds.height * 1000).rounded()),
                ]
            }
            if !AXIsProcessTrusted() { return ["error": "No Accessibility permission; estimate from the video instead."] }
            return ["frontmost_app": app, "count": list.count, "elements": list]

        case "wait":
            let seconds = max(0.3, min(5, double(a, "seconds", 1)))
            try? await Task.sleep(for: .seconds(seconds))
            await screen.captureSoon()
            return ok()

        default:
            return ["error": "Unknown tool \(call.name)"]
        }
    }

    // MARK: Helpers

    private func afterAction() async -> [String: Any] {
        try? await Task.sleep(for: .milliseconds(120))
        await screen.captureSoon()
        return ok()
    }

    private func ok() -> [String: Any] {
        ["ok": true, "frontmost_app": NSWorkspace.shared.frontmostApplication?.localizedName ?? ""]
    }

    private func stopped() -> [String: Any] { ["error": "Stopped by the user. Do not continue."] }

    /// Clicks with the real cursor, then puts it back where the user left it.
    private func withCursorRestored(_ body: () async -> Void) async {
        let original = CGEvent(source: nil)?.location
        takeover.markOwnInput()
        // The HUD is invisible to the model, so let its clicks pass through it.
        hud.setPassThrough(true)
        defer { hud.setPassThrough(false) }
        await body()
        try? await Task.sleep(for: .milliseconds(30))
        if let original { CGWarpMouseCursorPosition(original); CGAssociateMouseAndMouseCursorPosition(1) }
        takeover.markOwnInput()
    }

    /// If the user is using the mouse or keyboard, wait for them to stop (up to 12 s).
    private func waitForUserToLetGo(epoch startEpoch: Int) async -> [String: Any]? {
        guard takeover.userIsActive else { return nil }
        hud.model.status = .paused("You have control — I'll wait")
        let deadline = Date().addingTimeInterval(12)
        while takeover.userIsActive {
            if Date() > deadline { return ["error": "The user took control of the mouse and keyboard. Stop and ask before continuing."] }
            if epoch != startEpoch { return stopped() }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return nil
    }

    private func confirm(_ summary: String, epoch startEpoch: Int) async -> Bool {
        var left = Int(settings.confirmSeconds.rounded())
        hud.model.confirmation = PendingConfirmation(summary: summary, secondsLeft: left)
        hud.show()
        let ticker = Task { @MainActor [weak self] in
            while left > 0 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                left -= 1
                if left <= 0 { self.resolveConfirmation(true) }
                else { self.hud.model.confirmation?.secondsLeft = left }
            }
        }
        let approved = await withCheckedContinuation { continuation in
            confirmContinuation = continuation
        }
        ticker.cancel()
        return approved && epoch == startEpoch
    }

    private func resolveConfirmation(_ approved: Bool) {
        hud.model.confirmation = nil
        confirmContinuation?.resume(returning: approved)
        confirmContinuation = nil
    }

    private func openApp(named name: String) async -> [String: Any] {
        let candidates = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                          "/Applications/Utilities", NSHomeDirectory() + "/Applications"]
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
        var match: URL?
        for dir in candidates {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            if let hit = items.first(where: { $0.lowercased() == wanted + ".app" })
                ?? items.first(where: { $0.lowercased().hasPrefix(wanted) && $0.hasSuffix(".app") }) {
                match = URL(fileURLWithPath: dir).appendingPathComponent(hit)
                break
            }
        }
        guard let match else { return ["error": "No app called \(name) found. Try Spotlight with press_keys cmd+space."] }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            _ = try await NSWorkspace.shared.openApplication(at: match, configuration: configuration)
        } catch {
            return ["error": error.localizedDescription]
        }
        try? await Task.sleep(for: .milliseconds(500))
        return await afterAction()
    }

    private var screenBounds: CGRect { CGDisplayBounds(CGMainDisplayID()) }

    private func point(_ a: [String: Any], _ xKey: String, _ yKey: String) -> CGPoint {
        let b = screenBounds
        let x = max(0, min(1000, double(a, xKey, 500))), y = max(0, min(1000, double(a, yKey, 500)))
        return CGPoint(x: b.minX + x / 1000 * b.width, y: b.minY + y / 1000 * b.height)
    }

    private func size(_ a: [String: Any]) -> CGSize {
        let b = screenBounds
        return CGSize(width: double(a, "width", 40) / 1000 * b.width, height: double(a, "height", 40) / 1000 * b.height)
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
