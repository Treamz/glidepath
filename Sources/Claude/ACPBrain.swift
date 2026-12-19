import Foundation

/// Any agent that speaks the Agent Client Protocol (ACP) over stdio: OpenCode (`opencode acp`)
/// and Gemini CLI (`gemini --acp`). Glidepath's screen tools reach it as an MCP server, over
/// HTTP when the agent supports it, otherwise through Glidepath's own stdio bridge. Every
/// permission request for anything that is not a Glidepath tool is rejected.
@MainActor
final class ACPBrain: ClaudeBrain {
    struct Launch {
        var name: String
        var executable: URL
        var arguments: [String]
        /// Working directory; agents read their per-folder config from here.
        var workdir: URL
        var environment: [String: String] = [:]
        /// Model to select with session/set_config_option, blank for the agent's default.
        var model: String
        /// Shown when the agent says it needs a sign-in.
        var loginHint: String
        /// The agent/mode the session must run as (OpenCode: "glidepath").
        var requiredMode: String? = nil
    }

    var onText: (String) -> Void = { _ in }
    var onFinish: (Result<String, Error>) -> Void = { _ in }
    var isBusy: Bool { state == .busy }
    var acceptsTools: Bool { state == .busy }

    private enum State { case idle, busy, interrupting }
    private var state: State = .idle

    private let launch: Launch
    private let server: MCPServer
    private let context: ContextProvider

    private var process: Process?
    private var stdin: FileHandle?
    private let writeQueue = DispatchQueue(label: "glidepath.acp.stdin")
    private var lineBuffer = Data()
    private var stderrTail = ""
    private var nextID = 0
    private var waiting: [Int: CheckedContinuation<JSONObject, Error>] = [:]
    private var sessionID: String?
    private var starting: Task<Void, Error>?
    private var runID = 0
    private var promptInFlight = false
    private var pending: [String] = []
    private var reply = ""
    private var wasCancelled = false
    private var interruptDeadline: Task<Void, Never>?

    init(launch: Launch, server: MCPServer, context: @escaping ContextProvider) {
        self.launch = launch
        self.server = server
        self.context = context
    }

    // MARK: ClaudeBrain

    func send(_ text: String) {
        switch state {
        case .busy: pending.append("The user added: \(text)")
        case .interrupting: pending.append(text)
        case .idle:
            state = .busy
            runID += 1
            reply = ""
            let id = runID
            Task { await self.run(text, fresh: true, run: id) }
        }
    }

    func cancel() {
        pending.removeAll()
        guard state == .busy else { return }
        runID += 1
        wasCancelled = true
        guard promptInFlight, let sessionID else { state = .idle; return }
        state = .interrupting
        notify("session/cancel", ["sessionId": sessionID])
        interruptDeadline?.cancel()
        interruptDeadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled, self.state == .interrupting else { return }
            self.kill()
            self.finishInterruption()
        }
    }

    func shutdown() {
        pending.removeAll()
        state = .idle
        interruptDeadline?.cancel()
        kill()
    }

    // MARK: Running a prompt

    private func run(_ text: String, fresh: Bool, run: Int) async {
        do {
            try await ensureSession()
            guard run == runID, state == .busy, let sessionID else { return }
            var message = text
            if fresh {
                let screen = await context()
                var note = ""
                if wasCancelled { note = "(The user stopped the previous task.)\n"; wasCancelled = false }
                message = "\(note)<screen>\n\(screen)\n</screen>\n\n\(text)"
            }
            guard run == runID, state == .busy else { return }
            promptInFlight = true
            let result = try await request("session/prompt", ["sessionId": sessionID, "prompt": [["type": "text", "text": message]]])
            promptInFlight = false
            promptEnded(stopReason: result["stopReason"] as? String ?? "end_turn", run: run)
        } catch {
            promptInFlight = false
            if state == .interrupting { finishInterruption(); return }
            guard run == runID, state == .busy else { return }
            state = .idle
            pending.removeAll()
            onFinish(.failure(error))
        }
    }

    private func promptEnded(stopReason: String, run: Int) {
        switch state {
        case .interrupting:
            finishInterruption()
        case .busy where run == runID:
            // The user added something while it worked: carry on in the same run.
            if !pending.isEmpty, stopReason != "cancelled" {
                let next = pending.joined(separator: "\n")
                pending.removeAll()
                Task { await self.run(next, fresh: false, run: run) }
                return
            }
            state = .idle
            pending.removeAll()
            if stopReason == "refusal" {
                onFinish(.failure(ClaudeError(message: "\(launch.name) refused the request.")))
            } else {
                onFinish(.success(reply.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        default:
            break
        }
    }

    private func finishInterruption() {
        interruptDeadline?.cancel()
        interruptDeadline = nil
        state = .idle
        let next = pending
        pending.removeAll()
        if !next.isEmpty { send(next.joined(separator: "\n")) }
    }

    // MARK: Session

    private func ensureSession() async throws {
        if let process, process.isRunning, sessionID != nil { return }
        if let starting { return try await starting.value }
        let task = Task { try await self.start() }
        starting = task
        defer { starting = nil }
        do {
            try await task.value
        } catch {
            // Don't leave a half-started agent running; the next message starts a fresh one.
            kill()
            throw error
        }
    }

    private func start() async throws {
        try await server.start()
        try spawn()
        let initResult = try await request("initialize", [
            "protocolVersion": 1,
            "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false],
            "clientInfo": ["name": "glidepath", "version": "0.3.0"],
        ])
        let capabilities = initResult["agentCapabilities"] as? [String: Any] ?? [:]
        let mcpCaps = capabilities["mcpCapabilities"] as? [String: Any] ?? [:]
        let glidepath: [String: Any]
        if mcpCaps["http"] as? Bool == true {
            glidepath = ["type": "http", "name": "glidepath", "url": server.url,
                         "headers": [["name": "Authorization", "value": "Bearer \(server.token)"]]]
        } else {
            // No HTTP MCP: the agent runs our own binary as a stdio bridge to the local server.
            glidepath = ["name": "glidepath", "command": Bundle.main.executablePath ?? "", "args": ["--mcp-bridge"],
                         "env": [["name": "GLIDEPATH_MCP_URL", "value": server.url],
                                 ["name": "GLIDEPATH_MCP_TOKEN", "value": server.token]]]
        }
        let session: [String: Any]
        do {
            session = try await request("session/new", ["cwd": launch.workdir.path, "mcpServers": [glidepath]])
        } catch let error as ACPError where error.needsLogin {
            throw ClaudeError(message: "\(launch.name) needs you to sign in: \(launch.loginHint)")
        }
        guard let id = session["sessionId"] as? String else { throw ClaudeError(message: "\(launch.name) did not open a session.") }
        sessionID = id
        if let agent = launch.requiredMode {
            // Our agent carries the deny-everything-else rules; refuse to run under any other.
            let options = session["configOptions"] as? [[String: Any]] ?? []
            let current = options.first { $0["id"] as? String == "mode" }?["currentValue"] as? String
            if current != agent {
                let viaOption = try? await request("session/set_config_option", ["sessionId": id, "configId": "mode", "value": agent])
                let viaMode = try? await request("session/set_mode", ["sessionId": id, "modeId": agent])
                if viaOption == nil, viaMode == nil {
                    throw ClaudeError(message: "\(launch.name) did not switch to the locked-down \"\(agent)\" agent (it is on \"\(current ?? "?")\"), so Glidepath won't run it.")
                }
            }
        }
        let model = launch.model.trimmingCharacters(in: .whitespaces)
        if !model.isEmpty {
            do {
                _ = try await request("session/set_config_option", ["sessionId": id, "configId": "model", "value": model])
            } catch {
                Log.info("\(launch.name): could not select model \(model): \(error.localizedDescription)")
            }
        }
        Log.info("\(launch.name): session ready, mcp over \(mcpCaps["http"] as? Bool == true ? "http" : "stdio bridge")")
    }

    private func spawn() throws {
        let process = Process()
        process.executableURL = launch.executable
        process.arguments = launch.arguments
        process.currentDirectoryURL = launch.workdir
        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        env["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.opencode/bin",
                       "/usr/bin", "/bin", env["PATH"] ?? ""].joined(separator: ":")
        for (k, v) in launch.environment { env[k] = v }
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
                self.stderrTail = String((self.stderrTail + text).suffix(800))
            }
        }
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            Task { @MainActor in self?.ended(finished, status: status) }
        }
        try process.run()
        self.process = process
        stdin = input.fileHandleForWriting
        lineBuffer.removeAll()
        sessionID = nil
    }

    private func kill() {
        process?.terminationHandler = nil
        process?.terminate()
        process = nil
        stdin = nil
        sessionID = nil
        promptInFlight = false
        failWaiting(ClaudeError(message: "\(launch.name) was stopped."))
    }

    private func ended(_ ended: Process, status: Int32) {
        guard ended === process else { return }
        process = nil
        stdin = nil
        sessionID = nil
        promptInFlight = false
        let detail = stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
        Log.info("\(launch.name) exited \(status)")
        failWaiting(ClaudeError(message: "\(launch.name) exited (\(status))\(detail.isEmpty ? "" : ": \(detail.suffix(300))")"))
    }

    private func failWaiting(_ error: Error) {
        let all = waiting
        waiting.removeAll()
        for (_, continuation) in all { continuation.resume(throwing: error) }
    }

    // MARK: JSON-RPC

    private struct ACPError: LocalizedError {
        let code: Int
        let message: String
        var errorDescription: String? { message }
        var needsLogin: Bool {
            let m = message.lowercased()
            return m.contains("auth") || m.contains("login") || m.contains("sign in")
        }
    }

    private func request(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        nextID += 1
        let id = nextID
        guard stdin != nil else { throw ClaudeError(message: "\(launch.name) is not running.") }
        let box = JSONObject(params)
        let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONObject, Error>) in
            waiting[id] = continuation
            write(["jsonrpc": "2.0", "id": id, "method": method, "params": box.value])
        }
        return result.value
    }

    private func notify(_ method: String, _ params: [String: Any]) {
        write(["jsonrpc": "2.0", "method": method, "params": params])
    }

    private func respond(_ id: Any, result: [String: Any]? = nil, error: (Int, String)? = nil) {
        var message: [String: Any] = ["jsonrpc": "2.0", "id": id]
        if let error { message["error"] = ["code": error.0, "message": error.1] } else { message["result"] = result ?? [:] }
        write(message)
    }

    private func write(_ object: [String: Any]) {
        guard let stdin, var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(0x0A)
        let payload = data
        writeQueue.async { try? stdin.write(contentsOf: payload) }
    }

    private func consume(_ data: Data) {
        lineBuffer.append(data)
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            let line = lineBuffer[lineBuffer.startIndex..<newline]
            lineBuffer.removeSubrange(lineBuffer.startIndex...newline)
            guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            handle(message)
        }
    }

    private func handle(_ message: [String: Any]) {
        let method = message["method"] as? String
        // A response to one of our requests.
        if method == nil, let id = message["id"] as? Int, let continuation = waiting.removeValue(forKey: id) {
            if let error = message["error"] as? [String: Any] {
                continuation.resume(throwing: ACPError(code: error["code"] as? Int ?? 0,
                                                       message: error["message"] as? String ?? "error"))
            } else {
                continuation.resume(returning: JSONObject(message["result"] as? [String: Any] ?? [:]))
            }
            return
        }
        let params = message["params"] as? [String: Any] ?? [:]
        switch method {
        case "session/update":
            let update = params["update"] as? [String: Any] ?? [:]
            // Narration before a tool call isn't the answer; only what follows the last one is read aloud.
            if update["sessionUpdate"] as? String == "tool_call" { reply = "" }
            if update["sessionUpdate"] as? String == "agent_message_chunk", state == .busy,
               let text = (update["content"] as? [String: Any])?["text"] as? String {
                reply += text
                onText(text)
            }
        case "session/request_permission":
            guard let id = message["id"] else { return }
            let options = params["options"] as? [[String: Any]] ?? []
            let call = params["toolCall"] as? [String: Any] ?? [:]
            let allowed = state == .busy && Self.isGlidepathTool(call)
            let kind = allowed ? "allow_once" : "reject_once"
            if let option = options.first(where: { $0["kind"] as? String == kind }) ?? (allowed ? nil : options.first(where: { ($0["kind"] as? String)?.hasPrefix("reject") == true })),
               let optionID = option["optionId"] {
                respond(id, result: ["outcome": ["outcome": "selected", "optionId": optionID]])
            } else {
                respond(id, result: ["outcome": ["outcome": "cancelled"]])
            }
            if !allowed { Log.info("\(launch.name): refused permission for \(Redactor.redact(String((call["title"] as? String ?? "a tool").prefix(80))))") }
        default:
            // fs/*, terminal/* and anything else: we offer none of them.
            if let id = message["id"] { respond(id, error: (-32601, "Glidepath does not provide \(method ?? "this")")) }
        }
    }

    /// Only our MCP tools may run. The title must be exactly one of our tool names in a form the
    /// agents use, and the call must not be of a kind that runs commands or touches files.
    /// Nothing the model writes, like a shell command that mentions "glidepath", can pass.
    private static let toolNames: Set<String> = Set((ToolSpecs.all(.screenshot) + [ToolSpecs.screenshot]).map(\.name))
    private static let forbiddenKinds: Set<String> = ["execute", "edit", "delete", "move", "read", "fetch", "search"]

    static func isGlidepathTool(_ call: [String: Any]) -> Bool {
        if let kind = call["kind"] as? String, forbiddenKinds.contains(kind) { return false }
        let title = (call["title"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        for name in toolNames {
            let exact = ["glidepath_\(name)", "mcp__glidepath__\(name)", "glidepath.\(name)",
                         "\(name) (glidepath MCP Server)", "glidepath/\(name)"]
            if exact.contains(title) { return true }
        }
        return false
    }

    private struct JSONObject: @unchecked Sendable {
        let value: [String: Any]
        init(_ value: [String: Any]) { self.value = value }
    }
}
