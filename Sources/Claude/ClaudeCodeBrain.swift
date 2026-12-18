import Foundation

/// Claude through the user's own Claude Code (their Pro or Max plan, no API key).
/// One headless `claude -p` process per session, speaking stream-json, with
/// Glidepath's tools offered over a local MCP server and every built-in tool turned off.
///
/// Exactly one message is in flight at a time, so each `result` belongs to a known run.
/// Additions made while Claude works are held and sent as the next message.
@MainActor
final class ClaudeCodeBrain: ClaudeBrain {
    var onText: (String) -> Void = { _ in }
    var onFinish: (Result<String, Error>) -> Void = { _ in }
    var isBusy: Bool { state == .busy }
    /// False while an interrupted turn winds down: its late tool calls must not run.
    var acceptsTools: Bool { state == .busy }

    private enum State { case idle, busy, interrupting }
    private var state: State = .idle

    private let model: String
    private let system: String
    private let server: MCPServer
    private let context: ContextProvider

    private var process: Process?
    private var stdin: FileHandle?
    private let writeQueue = DispatchQueue(label: "glidepath.claude-code.stdin")
    private var starting: Task<Void, Error>?
    private var lineBuffer = Data()
    private var lastText = ""
    private var stderrTail = ""
    private var wasCancelled = false
    /// Messages waiting for the current turn (or an interruption) to finish.
    private var pending: [String] = []
    private var interruptDeadline: Task<Void, Never>?
    private var configFile: URL?

    init(model: String, system: String, server: MCPServer, context: @escaping ContextProvider) {
        self.model = model
        self.system = system
        self.server = server
        self.context = context
    }

    func send(_ text: String) {
        switch state {
        case .busy:
            pending.append("The user added: \(text)")
        case .interrupting:
            pending.append(text)
        case .idle:
            state = .busy
            lastText = ""
            runID += 1
            messageInFlight = false
            let id = runID
            Task { await self.deliver(text, fresh: true, run: id) }
        }
    }

    /// Identifies the run a delivery belongs to; a cancelled run's delivery is dropped.
    private var runID = 0
    /// Whether Claude Code has the current run's message (so an interrupt will produce a result).
    private var messageInFlight = false

    private func deliver(_ text: String, fresh: Bool, run: Int) async {
        do {
            try await ensureProcess()
        } catch {
            guard run == runID else { return }
            state = .idle
            pending.removeAll()
            onFinish(.failure(error))
            return
        }
        guard run == runID, state == .busy else { return } // cancelled while starting
        var message = text
        if fresh {
            let screen = await context()
            var note = ""
            if wasCancelled { note = "(The user stopped the previous task.)\n"; wasCancelled = false }
            message = "\(note)<screen>\n\(screen)\n</screen>\n\n\(text)"
        }
        guard run == runID, state == .busy else { return }
        messageInFlight = true
        write(["type": "user", "message": ["role": "user", "content": [["type": "text", "text": message]]]])
    }

    func cancel() {
        pending.removeAll()
        guard state == .busy else { return }
        runID += 1
        wasCancelled = true
        // Nothing reached Claude Code yet: there is no turn to interrupt.
        guard messageInFlight else {
            state = .idle
            return
        }
        messageInFlight = false
        state = .interrupting
        write(["type": "control_request", "request_id": UUID().uuidString, "request": ["subtype": "interrupt"]])
        // If the turn doesn't wind down promptly, end the process; the next message starts a fresh one.
        interruptDeadline?.cancel()
        interruptDeadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled, self.state == .interrupting else { return }
            self.killProcess()
            self.finishInterruption()
        }
    }

    func shutdown() {
        pending.removeAll()
        state = .idle
        interruptDeadline?.cancel()
        killProcess()
        if let configFile { try? FileManager.default.removeItem(at: configFile) }
    }

    private func finishInterruption() {
        interruptDeadline?.cancel()
        interruptDeadline = nil
        state = .idle
        let next = pending
        pending.removeAll()
        if !next.isEmpty { send(next.joined(separator: "\n")) }
    }

    // MARK: Process

    private func ensureProcess() async throws {
        if let process, process.isRunning { return }
        // Two phrases at once must not start two processes.
        if let starting { return try await starting.value }
        let task = Task { try await self.launch() }
        starting = task
        defer { starting = nil }
        try await task.value
    }

    private func launch() async throws {
        try await server.start()
        guard let executable = Self.findClaude() else {
            throw ClaudeError(message: "Claude Code is not installed (no `claude` found). Install it, or switch Claude to API key in Settings.")
        }

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Glidepath", isDirectory: true)
        let workdir = support.appendingPathComponent("claude", isDirectory: true)
        try? FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: true)

        // The token goes in a file only we can read, not in argv where `ps` would show it.
        let mcp: [String: Any] = ["mcpServers": ["glidepath": [
            "type": "http", "url": server.url, "headers": ["Authorization": "Bearer \(server.token)"],
        ]]]
        let config = support.appendingPathComponent("mcp-\(ProcessInfo.processInfo.processIdentifier).json")
        let data = try JSONSerialization.data(withJSONObject: mcp)
        FileManager.default.createFile(atPath: config.path, contents: data, attributes: [.posixPermissions: 0o600])
        configFile = config

        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = workdir
        process.arguments = [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--model", model,
            "--system-prompt", system,
            "--mcp-config", config.path,
            "--strict-mcp-config",
            "--tools", "",
            "--allowedTools", "mcp__glidepath",
            "--permission-mode", "dontAsk",
            "--setting-sources", "project",
            "--no-session-persistence",
        ]
        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        env["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.claude/local",
                       "/usr/bin", "/bin", env["PATH"] ?? ""].joined(separator: ":")
        process.environment = env

        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            Task { @MainActor in self?.consume(data) }
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            let text = String(data: data, encoding: .utf8) ?? ""
            Task { @MainActor in
                guard let self else { return }
                self.stderrTail = String((self.stderrTail + text).suffix(600))
            }
        }
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            Task { @MainActor in self?.processEnded(finished, status: status) }
        }
        try process.run()
        self.process = process
        stdin = input.fileHandleForWriting
        lineBuffer.removeAll()
    }

    private func killProcess() {
        process?.terminationHandler = nil
        process?.terminate()
        process = nil
        stdin = nil
    }

    private func processEnded(_ ended: Process, status: Int32) {
        guard ended === process else { return }
        process = nil
        stdin = nil
        switch state {
        case .idle: break
        case .interrupting: finishInterruption()
        case .busy:
            state = .idle
            messageInFlight = false
            pending.removeAll()
            let detail = stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
            onFinish(.failure(ClaudeError(message: "Claude Code exited (\(status))\(detail.isEmpty ? "" : ": \(detail)")")))
        }
    }

    /// Writes one JSON line off the main thread. SIGPIPE is ignored app-wide, so a dead
    /// process makes this fail quietly instead of killing the app.
    private func write(_ object: [String: Any]) {
        guard let stdin, var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(0x0A)
        let payload = data
        writeQueue.async { try? stdin.write(contentsOf: payload) }
    }

    // MARK: Output

    private func consume(_ data: Data) {
        lineBuffer.append(data)
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            let line = lineBuffer[lineBuffer.startIndex..<newline]
            lineBuffer.removeSubrange(lineBuffer.startIndex...newline)
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            handle(object)
        }
    }

    private func handle(_ event: [String: Any]) {
        switch event["type"] as? String {
        case "assistant":
            guard state == .busy else { return }
            let blocks = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            for block in blocks where block["type"] as? String == "text" {
                if let text = block["text"] as? String, !text.isEmpty {
                    lastText = text
                    onText(text + " ")
                }
            }
        case "result":
            switch state {
            case .idle: return
            case .interrupting: finishInterruption()
            case .busy:
                // The user added something while Claude worked: carry on with it as the same run.
                if !pending.isEmpty, event["is_error"] as? Bool != true {
                    let next = pending.joined(separator: "\n")
                    pending.removeAll()
                    let id = runID
                    Task { await self.deliver(next, fresh: false, run: id) }
                    return
                }
                state = .idle
                messageInFlight = false
                pending.removeAll()
                if event["is_error"] as? Bool == true {
                    let message = event["result"] as? String ?? (event["subtype"] as? String ?? "error")
                    onFinish(.failure(ClaudeError(message: "Claude Code: \(message)")))
                } else {
                    onFinish(.success(event["result"] as? String ?? lastText))
                }
            }
        default:
            break
        }
    }

    static func findClaude() -> URL? {
        let home = NSHomeDirectory()
        let candidates = ["/opt/homebrew/bin/claude", "/usr/local/bin/claude", "\(home)/.local/bin/claude",
                          "\(home)/.claude/local/claude", "\(home)/.npm-global/bin/claude"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }
}
