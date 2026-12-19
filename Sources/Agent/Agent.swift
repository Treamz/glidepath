import AppKit
import ApplicationServices
import AVFoundation
import Combine

/// Ties the brains (Gemini Live, Claude, or both), mic, speaker, screen feed,
/// overlay and HUD together, and routes every tool call through one executor.
@MainActor
final class Agent {
    let hud = HUDController()
    let overlay = OverlayController()
    let settingsWindow = SettingsWindowController()

    private let settings = Settings.shared
    private let screen = ScreenStreamer()
    private let takeover = TakeoverMonitor()
    private let mcp = MCPServer()
    private lazy var executor = ActionExecutor(hud: hud, overlay: overlay, screen: screen, takeover: takeover)

    private var activeMode: BrainMode = .gemini
    private var audio: AudioIO?
    private var client: LiveClient?
    private var claude: ClaudeBrain?
    private var speech: SpeechInput?
    private var speaker: Speaker?

    private var running = false
    /// Bumped by Stop; work started under an older epoch is abandoned.
    private var epoch = 0
    /// Set by Stop: action calls are refused until the user speaks or types again.
    private var stopLatched = false
    private var awaitingTurnAfterStop = false
    private var actionQueue: Task<Void, Never>?
    private var cancelledIDs: Set<String> = []
    private var queuedIDs: Set<String> = []
    private var currentCallID: String?
    private var speakingUntil = Date.distantPast
    private var turnToken = 0

    /// The epoch Claude's current run belongs to.
    private var claudeRunEpoch = 0
    /// Bumped whenever Claude is cancelled, so an action already running for it stops.
    private var claudeToken = 0
    private var stoppedAt = Date.distantPast
    private var claudeLine = ""
    private var geminiTurnText = ""
    /// Hybrid: Gemini's pending delegate_to_claude call, answered when Claude finishes.
    private var delegateCall: (id: String, owner: LiveClient)?

    private var commandD: Any?

    /// ⌘D: voice ↔ typing. Typing mutes the mic and puts the cursor in the field.
    private func toggleVoiceTyping() {
        toggleMic()
        if hud.model.micMuted { hud.show(); hud.focusField() }
    }

    /// The text agent's name for the HUD: Claude, OpenCode, Codex or Gemini CLI.
    private var operatorName: String { settings.claudeTransport.shortName }

    private static let stopWords: Set<String> = ["stop", "стоп", "хватит", "отмена", "cancel", "остановись", "стой"]

    init() {
        let m = hud.model
        m.onSubmit = { [weak self] text in self?.submit(text) }
        m.onStop = { [weak self] in self?.stopTask() }
        m.onToggleMic = { [weak self] in self?.toggleMic() }
        m.onClose = { [weak self] in self?.endSession() }
        m.onSettings = { [weak self] in self?.settingsWindow.show() }
        m.onConfirmNow = { [weak self] in self?.executor.resolveConfirmation(true) }
        m.onCancelConfirm = { [weak self] in self?.executor.resolveConfirmation(false) }
        takeover.onDoubleEscape = { [weak self] in self?.stopTask() }
        // The user grabbing the mouse or keyboard while we act: let go of everything at once.
        takeover.onUserInput = { [weak self] in
            guard let self, self.running else { return }
            if case .acting = self.hud.model.status { InputDriver.releaseAll() }
        }
        wireMascot()
        wireUsage()
        // ⌘D switches between voice and typing while Glidepath is in front.
        commandD = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let isCommandD = event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
                && event.charactersIgnoringModifiers?.lowercased() == "d"
            guard isCommandD else { return event }
            MainActor.assumeIsolated { self?.toggleVoiceTyping() }
            return nil
        }
    }

    // MARK: Mascot

    let mascot = MascotController()
    private var mascotSubscriptions: [AnyCancellable] = []

    private var usesMascot: Bool { settings.mascotEnabled }

    private func wireMascot() {
        executor.mascot = mascot
        mascot.onTap = { [weak self] in self?.togglePanel() }
        overlay.flyer = { [weak self] point, label, duration in
            await self?.mascot.fly(to: point, label: label, duration: duration) ?? false
        }
        hud.anchor = { [weak self] in
            guard let self, self.mascot.isVisible else { return nil }
            return self.mascot.characterFrame
        }
        let m = hud.model
        mascotSubscriptions = [
            m.$status.removeDuplicates().sink { [weak self] status in
                MainActor.assumeIsolated {
                    self?.mascot.setMood(status)
                    if case .acting(let what) = status { self?.mascot.say(what, user: false, hold: 1.5) }
                }
            },
            m.$modelLine.removeDuplicates().sink { [weak self] line in
                MainActor.assumeIsolated { self?.mascot.say(line, user: false) }
            },
            m.$userLine.removeDuplicates().sink { [weak self] line in
                MainActor.assumeIsolated { self?.mascot.say(line, user: true, hold: 2.5) }
            },
            m.$level.sink { [weak self] level in
                MainActor.assumeIsolated { self?.mascot.model.micLevel = level }
            },
            // A countdown must be seen: open the panel for it.
            m.$confirmation.sink { [weak self] confirmation in
                MainActor.assumeIsolated { if confirmation != nil { self?.hud.show() } }
            },
        ]
    }

    /// Clicking the mascot opens or closes the controls beside it.
    private func togglePanel() {
        if hud.isVisible { hud.hide() } else { hud.show() }
    }

    // MARK: Session

    /// The global shortcut: start (showing the mascot), or open and close the controls.
    func toggle() {
        Log.info("hotkey: HUD visible \(hud.isVisible), running \(running)")
        if !running {
            overlay.show()
            if usesMascot {
                mascot.show()
            } else {
                hud.show()
            }
            startSession()
            // If it couldn't start, show why.
            if !running { hud.show() }
            return
        }
        if usesMascot, !mascot.isVisible { mascot.show(); return }
        togglePanel()
    }

    /// `Glidepath --demo N`: runs a built-in scenario on the demo planner, with no keys.
    private var demoRun = false

    func runDemo(_ number: Int) {
        let scenarios = DemoBrain.scenarios
        let text = scenarios[max(0, min(scenarios.count - 1, number - 1))]
        endSession()
        demoRun = true
        overlay.show()
        if usesMascot { mascot.show() } else { hud.show() }
        startSession()
        Log.info("demo \(number): \(text)")
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self else { return }
            // The demo types its own script; the mic must not hear the reply and feed it back.
            self.hud.model.micMuted = true
            self.audio?.setMuted(true)
            self.submit(text)
        }
    }

    func startSession() {
        guard !running else { return }
        let mode = demoRun ? BrainMode.claude : settings.mode
        Log.info("start \(mode.rawValue): screen \(CGPreflightScreenCaptureAccess()), accessibility \(AXIsProcessTrusted()), mic \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue), gemini key \(!settings.apiKey.isEmpty)")
        if let problem = readinessProblem(for: mode) {
            Log.info("not ready: \(problem)")
            hud.model.status = .error(problem)
            settingsWindow.show()
            return
        }
        if !AXIsProcessTrusted() {
            hud.model.modelLine = "Accessibility is off: I can point and draw, but not click or type."
        }

        activeMode = mode
        running = true
        hud.model.status = .connecting
        let agentName = demoRun ? "Demo" : settings.claudeTransport.shortName
        hud.model.modeTitle = mode == .gemini ? "Gemini" : mode == .claude ? agentName : "Gemini + \(agentName)"
        overlay.show()
        takeover.start()

        if mode != .gemini {
            do {
                claude = try makeClaude()
            } catch {
                teardown()
                hud.model.status = .error(error.localizedDescription)
                return
            }
        }
        if mode == .claude {
            startClaudeVoice()
            hud.model.status = .listening
        } else {
            startGemini(hybrid: mode == .hybrid)
        }
        Memory.shared.beginSession(mode: mode.rawValue, agent: mode == .gemini ? "" : settings.claudeTransport.rawValue)
        usage.start()
        if usage.mustAsk { askToContinueUsage(percent: usage.percent) }
        watchFrontmostApp()
        if let unfinished = Memory.shared.unfinishedTask() {
            pendingResume = unfinished
            hud.model.modelLine = "Unfinished from before: “\(unfinished.request.prefix(80))”. Say or type “continue” to pick it up."
        }
    }

    // MARK: Usage, memory, context

    private let usage = UsageMeter()
    private var pendingResume: Memory.TaskEntry?
    private var appObserver: NSObjectProtocol?
    private var lastRequest = ""
    private static let resumeWords: Set<String> = ["continue", "resume", "продолжи", "продолжай", "продолжить"]

    private func wireUsage() {
        usage.onEvent = { [weak self] event in
            guard let self, self.running else { return }
            switch event {
            case .notice(let p):
                self.mascot.say("\(p)% of today's Glidepath time used", user: false, hold: 20)
                if !self.mascot.isVisible { self.hud.model.modelLine = "\(p)% of today's time used." }
            case .askToContinue(let p):
                self.askToContinueUsage(percent: p)
            }
        }
        hud.model.onContinueUsage = { [weak self] in
            guard let self else { return }
            self.usage.allowContinue()
            self.hud.model.usagePrompt = nil
            // A budget pause is not a Stop: the next words are acted on.
            self.stopLatched = false
            self.awaitingTurnAfterStop = false
            if self.mutedForBudget {
                self.mutedForBudget = false
                if self.hud.model.micMuted { self.toggleMic() }
            }
            self.hud.model.status = .listening
        }
    }

    /// True only when the budget pause itself muted the mic, so Continue doesn't unmute the user.
    private var mutedForBudget = false

    /// At 50 % and 100 % of the daily budget: pause the task and ask. Not a Stop —
    /// Continue resumes listening without the user having to speak twice.
    private func askToContinueUsage(percent: Int) {
        epoch += 1
        InputDriver.releaseAll()
        audio?.flushPlayback()
        speaker?.stop()
        if !hud.model.micMuted {
            mutedForBudget = true
            toggleMic()
        }
        hud.model.usagePrompt = percent >= 100
            ? "Today's Glidepath time is used up. Continue anyway?"
            : "You've used \(percent)% of today's Glidepath time. Continue?"
        hud.model.status = .paused("Daily time")
        hud.show()
    }

    /// Tells Gemini when the user switches apps, as context it doesn't have to answer.
    private func watchFrontmostApp() {
        if let appObserver { NSWorkspace.shared.notificationCenter.removeObserver(appObserver) }
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let name = app?.localizedName ?? ""
            let ours = app?.processIdentifier == ProcessInfo.processInfo.processIdentifier
            MainActor.assumeIsolated {
                guard let self, self.running, !ours, !name.isEmpty else { return }
                self.client?.sendContext("[Context, no reply needed: the user is now in \(name).]")
            }
        }
    }

    private func readinessProblem(for mode: BrainMode) -> String? {
        if mode != .claude {
            if settings.apiKey.trimmingCharacters(in: .whitespaces).isEmpty { return "Add a Gemini API key in Settings" }
            if !CGPreflightScreenCaptureAccess() { return "Allow Screen Recording in Settings" }
        }
        if mode != .gemini, !demoRun {
            let backend = settings.claudeTransport
            if backend == .api, settings.anthropicKey.trimmingCharacters(in: .whitespaces).isEmpty {
                return "Add an Anthropic API key in Settings"
            }
            if !Operators.isInstalled(backend) { return "\(backend.shortName) is not installed" }
        }
        return nil
    }

    func endSession() {
        teardown()
        demoRun = false
        overlay.hide()
        hud.model.status = .idle
        hud.model.userLine = ""
        hud.model.modelLine = ""
        hud.hide()
        mascot.hide()
    }

    /// Disarm everything: pending actions, the countdown, media, sockets and Claude.
    private func teardown() {
        InputDriver.releaseAll()
        usage.stop()
        if running { Memory.shared.endSession() }
        if let appObserver { NSWorkspace.shared.notificationCenter.removeObserver(appObserver) }
        appObserver = nil
        hud.model.usagePrompt = nil
        epoch += 1
        executor.resolveConfirmation(false)
        actionQueue?.cancel()
        actionQueue = nil
        cancelledIDs.removeAll()
        queuedIDs.removeAll()
        currentCallID = nil
        stopLatched = false
        awaitingTurnAfterStop = false
        delegateCall = nil
        running = false
        screen.stop()
        speaker?.stop()
        speaker = nil
        speech?.stop()
        speech = nil
        audio?.stop()
        audio = nil
        client?.close()
        client = nil
        claude?.shutdown()
        claude = nil
        mcp.stop()
        takeover.stop()
        overlay.clear()
    }

    // MARK: Gemini

    private func startGemini(hybrid: Bool) {
        var declarations = ToolSpecs.all(.normalized).map { $0.gemini() }
        if hybrid {
            declarations.append(ToolSpecs.delegate.gemini(blocking: false))
            declarations.append(ToolSpecs.cancelDelegate.gemini())
        }
        let client = LiveClient(config: .init(
            apiKey: settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            model: settings.model,
            voice: settings.voice,
            systemInstruction: Prompts.gemini(custom: settings.customInstructions, hybrid: hybrid),
            functionDeclarations: declarations))
        client.onEvent = { [weak self] event in self?.handle(event) }
        self.client = client
        client.connect()
        screen.onFrame = { [weak self] jpeg in self?.client?.sendFrame(jpeg) }
        screen.onDisplayChange = { [weak self] number, total in
            guard total > 1 else { return }
            self?.client?.sendContext("[Context, no reply needed: the frames now show display \(number) of \(total), where the user's active window is. Coordinates refer to this display.]")
        }
    }

    private func startGeminiMedia() {
        screen.start()
        startAudio { [weak self] audio in
            audio.onMicChunk = { chunk in
                Task { @MainActor in
                    guard let self else { return }
                    // Without echo cancellation the mic would hear Gemini's own voice from the
                    // speakers and interrupt it, so hold the mic while it speaks.
                    if self.audio?.echoCancellation == false, Date() < self.speakingUntil.addingTimeInterval(0.3) { return }
                    self.client?.sendAudio(chunk)
                }
            }
        }
    }

    /// Opens the mic and speaker once permission is granted.
    private func startAudio(configure: @escaping @MainActor (AudioIO) -> Void, then: (@MainActor (AudioIO) -> Void)? = nil) {
        guard audio == nil else { return }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor in
                guard let self, self.running, self.audio == nil else { return }
                guard granted else {
                    self.hud.model.micMuted = true
                    self.hud.model.modelLine = "Microphone is off. You can still type."
                    return
                }
                let audio = AudioIO()
                configure(audio)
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
                    then?(audio)
                } catch {
                    self.hud.model.status = .error("Audio: \(error.localizedDescription)")
                }
            }
        }
    }

    private func handle(_ event: LiveEvent) {
        switch event {
        case .ready:
            if claude?.isBusy != true { hud.model.status = .listening }
            startGeminiMedia()
        case .audio(let pcm):
            audio?.play(pcm24k: pcm)
            mascot.voice(level: Self.loudness(pcm))
            let seconds = Double(pcm.count) / 48_000 // 24 kHz, 2 bytes a sample
            speakingUntil = max(speakingUntil, Date()) + seconds
            if case .acting = hud.model.status {} else { hud.model.status = .speaking }
        case .userTranscript(let text):
            Metrics.userRequestEnded()
            geminiTurnText += text
            // Speech that overlaps the Stop itself must not unlatch it; speech a couple of
            // seconds later does, even if Gemini never closed its turn.
            if !awaitingTurnAfterStop || Date().timeIntervalSince(stoppedAt) > 2 {
                awaitingTurnAfterStop = false
                stopLatched = false
            }
            if hud.model.status == .speaking || hud.model.status == .listening { hud.model.modelLine = "" }
            hud.model.userLine = appendLine(hud.model.userLine, text)
        case .modelTranscript(let text):
            hud.model.modelLine = appendLine(hud.model.modelLine, text)
        case .interrupted:
            // The user talked over Gemini: drop whatever it was doing, like a typed request does.
            audio?.flushPlayback()
            speakingUntil = .distantPast
            epoch += 1
            InputDriver.releaseAll()
            executor.resolveConfirmation(false)
            hud.model.status = claude?.isBusy == true ? .thinking : .listening
        case .turnComplete:
            // Recorded as running; finished when its tools come back, so a kill mid-action
            // leaves something to resume.
            let said = geminiTurnText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !said.isEmpty { Memory.shared.beginTask(said) }
            geminiTurnText = ""
            hud.model.userLine = ""
            awaitingTurnAfterStop = false
            turnToken += 1
            let token = turnToken
            let remaining = speakingUntil.timeIntervalSinceNow
            Task {
                if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
                if token == self.turnToken, self.hud.model.status == .speaking {
                    self.hud.model.status = self.claude?.isBusy == true ? .thinking : .listening
                }
            }
        case .toolCalls(let calls):
            enqueue(calls)
        case .toolCancelled(let ids):
            // Gemini withdrew its hand-off: stop Claude and don't answer the call.
            if let call = delegateCall, ids.contains(call.id) {
                delegateCall = nil
                cancelClaude()
            }
            let pending = Set(ids).intersection(queuedIDs)
            cancelledIDs.formUnion(pending)
            if let current = currentCallID, pending.contains(current) {
                epoch += 1
                executor.resolveConfirmation(false)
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

    private func enqueue(_ calls: [ToolCall]) {
        if let first = calls.first { Metrics.toolCalled(first.name) }
        let previous = actionQueue
        let startEpoch = epoch
        // Answers go to the session that asked, never to one opened later.
        let owner = client
        var queued: [ToolCall] = []
        for call in calls {
            if call.name == ToolSpecs.delegate.name {
                // A hand-off that arrives after Stop must not start a whole new task.
                if stopLatched {
                    owner?.sendToolResponses([["id": call.id, "name": call.name,
                                               "response": ["error": "Stopped by the user. Do not continue."]]])
                } else {
                    delegate(call, owner: owner)
                }
            } else {
                queued.append(call)
            }
        }
        guard !queued.isEmpty else { return }
        queuedIDs.formUnion(queued.map(\.id))
        actionQueue = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            var responses: [[String: Any]] = []
            for call in queued {
                let result: [String: Any]
                if self.stopLatched || self.epoch != startEpoch || self.cancelledIDs.contains(call.id) {
                    result = ["error": "Stopped by the user. Do not continue."]
                } else if call.name == ToolSpecs.cancelDelegate.name {
                    result = self.cancelDelegation(reason: "Cancelled at your request.")
                } else if self.claude?.isBusy == true, ToolSpecs.all(.normalized).first(where: { $0.name == call.name })?.acts == true {
                    result = ["error": "\(operatorName) is working on a task right now. Don't click or type; wait for its report, or call \(ToolSpecs.cancelDelegate.name) first."]
                } else {
                    self.currentCallID = call.id
                    result = await self.executor.execute(call.name, call.args, space: .normalized) { [weak self] in
                        self?.epoch == startEpoch && self?.stopLatched == false
                    }.json
                    self.currentCallID = nil
                }
                self.queuedIDs.remove(call.id)
                if self.cancelledIDs.remove(call.id) != nil { continue }
                responses.append(["id": call.id, "name": call.name, "response": result])
            }
            if let owner, owner === self.client { owner.sendToolResponses(responses) }
            Memory.shared.finishLatestTask(outcome: self.hud.model.modelLine, status: "done")
            self.settleStatus()
        }
    }

    /// RMS of 16-bit PCM, 0…1, for the mascot's mouth.
    private static func loudness(_ pcm: Data) -> Float {
        pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            guard !samples.isEmpty else { return 0 }
            var sum: Float = 0
            let stride = max(1, samples.count / 400)
            var n = 0
            for i in Swift.stride(from: 0, to: samples.count, by: stride) {
                let s = Float(Int16(littleEndian: samples[i])) / 32768
                sum += s * s
                n += 1
            }
            return min(1, (sum / Float(max(n, 1))).squareRoot() * 3)
        }
    }

    private func settleStatus() {
        // Let the target ring linger a moment after the last action.
        let shown = overlay.model.target
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            self?.overlay.clearTarget(ifStill: shown)
        }
        guard running else { return }
        switch hud.model.status {
        case .acting, .paused: hud.model.status = claude?.isBusy == true ? .thinking : .listening
        default: break
        }
    }

    // MARK: Hybrid hand-off

    private func delegate(_ call: ToolCall, owner: LiveClient?) {
        guard let owner, let claude else {
            owner?.sendToolResponses([["id": call.id, "name": call.name, "response": ["error": "The agent is not available in this mode."]]])
            return
        }
        // A new hand-off replaces the old one.
        if delegateCall != nil { _ = cancelDelegation(reason: "Replaced by a newer task.") }
        let task = (call.args["task"] as? String) ?? ""
        delegateCall = (call.id, owner)
        claudeLine = ""
        hud.model.modelLine = "\(operatorName): on it…"
        if claude.isBusy { cancelClaude() }
        sendToClaude(Prompts.delegate(task: task))
    }

    private func cancelClaude() {
        claudeToken += 1
        executor.resolveConfirmation(false)
        claude?.cancel()
    }

    /// Stops Claude's delegated task and tells Gemini. Returns the reply for cancel_claude_task.
    private func cancelDelegation(reason: String) -> [String: Any] {
        guard let call = delegateCall else { return ["ok": true, "note": "The agent had no task."] }
        delegateCall = nil
        cancelClaude()
        call.owner.sendToolResponses([[
            "id": call.id, "name": ToolSpecs.delegate.name,
            "response": ["error": "The agent's task was stopped: \(reason)"], "scheduling": "SILENT",
        ]])
        return ["ok": true]
    }

    // MARK: Claude

    private func makeClaude() throws -> ClaudeBrain {
        let tools = ToolSpecs.all(.screenshot) + [ToolSpecs.screenshot]
        let system = Prompts.claude(custom: settings.customInstructions)
        let handler: ToolHandler = { [weak self] name, args in
            guard let self else { return ToolOutcome(json: ["error": "Session ended."]) }
            return await self.runClaudeTool(name, args)
        }
        let context: ContextProvider = { [weak self] in
            await self?.executor.screenContext(space: .screenshot) ?? ""
        }
        let brain = try Operators.make(demoRun ? .demo : settings.claudeTransport, settings: settings, system: system, tools: tools,
                                       server: mcp, handler: handler, context: context)
        let name = settings.claudeTransport.shortName
        brain.onText = { [weak self] text in
            guard let self else { return }
            self.claudeLine = self.appendLine(self.claudeLine, text)
            self.hud.model.modelLine = "\(name): " + self.claudeLine
        }
        brain.onFinish = { [weak self] result in self?.claudeFinished(result) }
        return brain
    }

    private func runClaudeTool(_ name: String, _ args: [String: Any]) async -> ToolOutcome {
        let runEpoch = claudeRunEpoch
        let token = claudeToken
        guard running, epoch == runEpoch, !stopLatched, claude?.acceptsTools == true else {
            return ToolOutcome(json: ["error": "Stopped by the user. Do not continue."])
        }
        Metrics.toolCalled(name)
        let outcome = await executor.execute(name, args, space: .screenshot) { [weak self] in
            guard let self else { return false }
            return self.epoch == runEpoch && !self.stopLatched && self.claudeToken == token
        }
        if case .acting = hud.model.status { hud.model.status = .thinking }
        if case .paused = hud.model.status { hud.model.status = .thinking }
        return outcome
    }

    private func sendToClaude(_ text: String) {
        guard let claude else { return }
        if !claude.isBusy {
            claudeRunEpoch = epoch
            claudeLine = ""
        }
        hud.model.status = .thinking
        claude.send(text)
    }

    private func claudeFinished(_ result: Result<String, Error>) {
        guard running else { return }
        switch result {
        case .success(let text): Memory.shared.finishLatestTask(outcome: text.isEmpty ? claudeLine : text, status: "done")
        case .failure(let error): Memory.shared.finishLatestTask(outcome: error.localizedDescription, status: "failed")
        }
        if let call = delegateCall {
            // Hybrid: report back to Gemini, which tells the user.
            delegateCall = nil
            let response: [String: Any]
            switch result {
            case .success(let text): response = ["result": text.isEmpty ? "Done." : text]
            case .failure(let error): response = ["error": error.localizedDescription]
            }
            call.owner.sendToolResponses([[
                "id": call.id, "name": ToolSpecs.delegate.name, "response": response, "scheduling": "WHEN_IDLE",
            ]])
            if case .failure(let error) = result { hud.model.modelLine = "\(operatorName): \(error.localizedDescription)" }
            hud.model.status = .listening
            return
        }
        switch result {
        case .success(let text):
            let final = text.isEmpty ? claudeLine : text
            hud.model.modelLine = final.isEmpty ? "Done." : "\(operatorName): " + final
            if settings.speakReplies, activeMode == .claude, !final.isEmpty, let speaker {
                speaker.say(final)
                // Let the mascot talk while the reply is read out.
                hud.model.status = .speaking
                let until = speaker.speakingUntil
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(max(0.5, until.timeIntervalSinceNow)))
                    if self?.hud.model.status == .speaking { self?.hud.model.status = .listening }
                }
                return
            }
        case .failure(let error):
            hud.model.modelLine = error.localizedDescription
        }
        hud.model.status = .listening
    }

    /// Claude mode: on-device speech in, synthesized speech out.
    private func startClaudeVoice() {
        Task { [weak self] in
            guard let self else { return }
            guard await SpeechInput.requestPermission() else {
                hud.model.modelLine = "Speech recognition is off. Allow it in System Settings, or type."
                return
            }
            let speech = SpeechInput()
            speech.onVolatile = { [weak self] text in
                guard let self else { return }
                self.hud.model.userLine = text
                // Talking over the reply cuts it off.
                if !text.isEmpty, Date() < (self.speaker?.speakingUntil ?? .distantPast) { self.speaker?.stop() }
            }
            speech.onFinal = { [weak self] text in self?.heard(text) }
            do {
                hud.model.modelLine = "Preparing speech recognition…"
                try await speech.start(localeIdentifier: settings.speechLocale)
                guard running else { speech.stop(); return }
                self.speech = speech
                if hud.model.modelLine == "Preparing speech recognition…" { hud.model.modelLine = "" }
                startAudio { audio in
                    audio.onMonoBuffer = { buffer in speech.feed(buffer) }
                } then: { [weak self] audio in
                    self?.speaker = Speaker(audio: audio)
                }
            } catch {
                hud.model.modelLine = "Speech: \(error.localizedDescription). You can type."
                startAudio { _ in } then: { [weak self] audio in self?.speaker = Speaker(audio: audio) }
            }
        }
    }

    private func heard(_ text: String) {
        hud.model.userLine = text
        let bare = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        if Self.stopWords.contains(bare) {
            stopTask()
            return
        }
        // While a reply is being read aloud, anything heard is the speakers, not the user:
        // without echo cancellation the mic picks up our own voice.
        if let speaker, Date() < speaker.speakingUntil.addingTimeInterval(0.6) { return }
        stopLatched = false
        agentRequest(text)
    }

    /// A new request for the text agent. If it is busy, this is steering: the current task is
    /// interrupted and the agent is redirected, told what it was doing before.
    private func agentRequest(_ said: String) {
        Metrics.userRequestEnded()
        var text = said
        let bare = said.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        if Self.resumeWords.contains(bare), let resume = pendingResume {
            text = resume.request
            Memory.shared.markResumed(resume.id)
            pendingResume = nil
        }
        var message = text
        if claude?.isBusy == true {
            Log.info("steering: interrupting the current task")
            cancelClaude()
            message = "The user interrupted the previous request (\"\(lastRequest.prefix(200))\") with a new one. Follow this instead: \(text)"
        }
        lastRequest = text
        Memory.shared.beginTask(text)
        sendToClaude(message)
    }

    // MARK: User controls

    private func appendLine(_ current: String, _ piece: String) -> String {
        let joined = current + piece
        return joined.count > 400 ? String(joined.suffix(400)) : joined
    }

    private func submit(_ text: String) {
        if !running { startSession() }
        guard running else { return }
        stopLatched = false
        hud.model.userLine = text
        hud.model.modelLine = ""
        // Hand the keyboard back to the app underneath, so keys sent later don't land in our field.
        hud.yieldFocus()
        if activeMode == .claude {
            agentRequest(text)
        } else {
            // A typed request in Gemini or Hybrid cancels the action in flight too.
            epoch += 1
            InputDriver.releaseAll()
            executor.resolveConfirmation(false)
            Metrics.userRequestEnded()
            geminiTurnText += text + " "
            client?.sendText(text)
        }
    }

    private func toggleMic() {
        hud.model.micMuted.toggle()
        audio?.setMuted(hud.model.micMuted)
        if hud.model.micMuted { client?.sendAudioStreamEnd() }
    }

    /// Stop the current task but keep the session open.
    func stopTask() {
        guard running else { return }
        InputDriver.releaseAll()
        Memory.shared.finishLatestTask(outcome: "Stopped by the user", status: "stopped")
        epoch += 1
        stopLatched = true
        awaitingTurnAfterStop = activeMode != .claude
        executor.resolveConfirmation(false)
        audio?.flushPlayback()
        speaker?.stop()
        speakingUntil = .distantPast
        overlay.clear()
        stoppedAt = Date()
        if delegateCall != nil { _ = cancelDelegation(reason: "The user pressed Stop.") }
        cancelClaude()
        hud.model.status = .listening
        hud.model.modelLine = "Stopped."
        client?.sendText("[The user pressed Stop. Abandon the current task immediately, do not take any more actions, and wait quietly for new instructions.]")
    }
}
