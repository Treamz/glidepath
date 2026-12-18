import Foundation

/// OpenAI Codex through the user's ChatGPT plan: `codex exec --json` per message, continuing
/// the same thread with `codex exec resume`. All of Codex's own tools are switched off and it
/// gets only Glidepath's screen tools over MCP, read-only sandbox, no approvals.
@MainActor
final class CodexBrain: ClaudeBrain {
    var onText: (String) -> Void = { _ in }
    var onFinish: (Result<String, Error>) -> Void = { _ in }
    var isBusy: Bool { state == .busy }
    var acceptsTools: Bool { state == .busy }

    private enum State { case idle, busy, interrupting }
    private var state: State = .idle
    /// Identifies the current run; a start that belongs to a cancelled run never spawns.
    private var runID = 0

    private let model: String
    private let system: String
    private let server: MCPServer
    private let context: ContextProvider
    private var process: Process?
    private var threadID: String?
    private var lineBuffer = Data()
    private var stderrTail = ""
    private var lastMessage = ""
    private var failure: String?
    private var lastError: String?
    private var wasCancelled = false
    private var pending: [String] = []

    init(model: String, system: String, server: MCPServer, context: @escaping ContextProvider) {
        self.model = model
        self.system = system
        self.server = server
        self.context = context
    }

    func send(_ text: String) {
        switch state {
        case .busy:
            // Codex can't take input mid-turn; it goes in as the next message of this run.
            pending.append("The user added: \(text)")
        case .interrupting:
            pending.append(text)
        case .idle:
            state = .busy
            runID += 1
            let id = runID
            Task { await self.start(text, fresh: true, run: id) }
        }
    }

    func cancel() {
        pending.removeAll()
        guard state == .busy else { return }
        runID += 1
        wasCancelled = true
        // Still starting up: nothing is running yet, and the start will see the new run id.
        guard let process else { state = .idle; return }
        state = .interrupting
        process.interrupt()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if let self, let p = self.process, p === process, p.isRunning { p.terminate() }
        }
    }

    func shutdown() {
        pending.removeAll()
        state = .idle
        runID += 1
        process?.terminationHandler = nil
        process?.terminate()
        process = nil
    }

    private func finishInterruption() {
        state = .idle
        let next = pending
        pending.removeAll()
        if !next.isEmpty { send(next.joined(separator: "\n")) }
    }

    // MARK: Running

    private func start(_ text: String, fresh: Bool, run: Int) async {
        guard let executable = Self.findCodex() else {
            fail(ClaudeError(message: "Codex is not installed (no `codex` found)."), run: run)
            return
        }
        do { try await server.start() } catch { fail(error, run: run); return }
        var message = text
        if fresh {
            let screen = await context()
            var note = ""
            if wasCancelled { note = "(The user stopped the previous task.)\n"; wasCancelled = false }
            message = "\(note)<screen>\n\(screen)\n</screen>\n\n\(text)"
        }
        guard run == runID, state == .busy, process == nil else { return }

        let workdir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Glidepath/codex", isDirectory: true)
        try? FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: true)

        var args = ["exec", "--json", "--skip-git-repo-check", "--ignore-user-config", "--ignore-rules", "-s", "read-only"]
        for feature in ["shell_tool", "unified_exec", "apps", "browser_use", "browser_use_external", "computer_use",
                        "image_generation", "in_app_browser", "multi_agent", "plugins", "tool_suggest", "skill_search", "shell_snapshot"] {
            args += ["--disable", feature]
        }
        args += [
            "-c", "approval_policy=\"never\"",
            "-c", "web_search=\"disabled\"",
            "-c", "model_reasoning_effort=\"low\"",
            "-c", "mcp_servers.glidepath.url=\"\(server.url)\"",
            // The token is read from the environment, so `ps` never shows it.
            "-c", "mcp_servers.glidepath.bearer_token_env_var=\"GLIDEPATH_MCP_TOKEN\"",
            "-c", "mcp_servers.glidepath.default_tools_approval_mode=\"approve\"",
            "-c", "developer_instructions=\(Self.toml(system))",
        ]
        let trimmedModel = model.trimmingCharacters(in: .whitespaces)
        if !trimmedModel.isEmpty { args += ["-m", trimmedModel] }
        if let threadID { args += ["resume", threadID] }
        // The message goes through stdin, not argv, so other processes can't read it.
        args.append("-")

        let process = Process()
        process.executableURL = executable
        process.arguments = args
        process.currentDirectoryURL = workdir
        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        env["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "/usr/bin", "/bin", env["PATH"] ?? ""].joined(separator: ":")
        env["GLIDEPATH_MCP_TOKEN"] = server.token
        process.environment = env
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        // Output from an older process must never land in the current one's buffer.
        let source = ObjectIdentifier(process)
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            Task { @MainActor in
                guard let self, let current = self.process, ObjectIdentifier(current) == source else { return }
                self.consume(data)
            }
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
            Task { @MainActor in self?.ended(finished, status: status) }
        }
        lineBuffer.removeAll()
        failure = nil
        lastError = nil
        if fresh { lastMessage = "" }
        do {
            try process.run()
            self.process = process
            let writer = input.fileHandleForWriting
            let payload = Data(message.utf8)
            DispatchQueue.global().async {
                try? writer.write(contentsOf: payload)
                try? writer.close()
            }
        } catch {
            fail(error, run: run)
        }
    }

    private func fail(_ error: Error, run: Int) {
        guard run == runID, state == .busy else { return }
        state = .idle
        pending.removeAll()
        onFinish(.failure(error))
    }

    private func ended(_ ended: Process, status: Int32) {
        guard ended === process else { return }
        process = nil
        switch state {
        case .idle: return
        case .interrupting: finishInterruption(); return
        case .busy: break
        }
        if let failure {
            state = .idle
            pending.removeAll()
            onFinish(.failure(ClaudeError(message: "Codex: \(failure)")))
            return
        }
        if status != 0 {
            state = .idle
            pending.removeAll()
            let detail = lastError ?? stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
            onFinish(.failure(ClaudeError(message: "Codex exited (\(status))\(detail.isEmpty ? "" : ": \(detail.suffix(300))")")))
            return
        }
        if !pending.isEmpty {
            let next = pending.joined(separator: "\n")
            pending.removeAll()
            let id = runID
            Task { await self.start(next, fresh: false, run: id) }
            return
        }
        state = .idle
        onFinish(.success(lastMessage))
    }

    private func consume(_ data: Data) {
        lineBuffer.append(data)
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            let line = lineBuffer[lineBuffer.startIndex..<newline]
            lineBuffer.removeSubrange(lineBuffer.startIndex...newline)
            guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            switch event["type"] as? String {
            case "thread.started":
                threadID = event["thread_id"] as? String ?? threadID
            case "item.completed":
                let item = event["item"] as? [String: Any] ?? [:]
                if item["type"] as? String == "agent_message", let text = item["text"] as? String, state == .busy {
                    lastMessage = text
                    onText(text + " ")
                }
            case "turn.failed":
                failure = ((event["error"] as? [String: Any])?["message"] as? String).map(Self.readable) ?? "the turn failed"
            case "error":
                // Often a transient reconnect notice; only fatal if the process then fails.
                lastError = (event["message"] as? String).map(Self.readable) ?? "error"
            default:
                break
            }
        }
    }

    /// Codex wraps API errors as JSON text; pull out the human message.
    private static func readable(_ raw: String) -> String {
        if let data = raw.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = (object["error"] as? [String: Any])?["message"] as? String { return message }
        return String(raw.prefix(300))
    }

    /// A TOML basic string.
    private static func toml(_ text: String) -> String {
        var escaped = ""
        for ch in text.unicodeScalars {
            switch ch {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            case "\t": escaped += "\\t"
            default:
                if ch.value < 0x20 { escaped += String(format: "\\u%04X", ch.value) } else { escaped.unicodeScalars.append(ch) }
            }
        }
        return "\"\(escaped)\""
    }

    /// Prefers the native binary inside the npm package over the node launcher,
    /// so SIGINT reaches Codex itself and no orphan keeps calling tools.
    static func findCodex() -> URL? {
        let home = NSHomeDirectory()
        let fm = FileManager.default
        guard let launcher = ["/opt/homebrew/bin/codex", "/usr/local/bin/codex", "\(home)/.local/bin/codex", "\(home)/.npm-global/bin/codex"]
            .first(where: { fm.isExecutableFile(atPath: $0) }) else { return nil }
        let script = URL(fileURLWithPath: launcher).resolvingSymlinksInPath()
        let package = script.deletingLastPathComponent().deletingLastPathComponent()
        let vendor = package.appendingPathComponent("node_modules/@openai/codex-darwin-arm64/vendor")
        if let triples = try? fm.contentsOfDirectory(atPath: vendor.path) {
            for triple in triples {
                let native = vendor.appendingPathComponent("\(triple)/bin/codex")
                if fm.isExecutableFile(atPath: native.path) { return native }
            }
        }
        return URL(fileURLWithPath: launcher)
    }
}
