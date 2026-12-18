import Foundation

/// Claude through the user's own Claude Code (their Pro or Max plan, no API key).
/// One headless `claude -p` process per session, speaking stream-json, with
/// Glidepath's tools offered over a local MCP server and every built-in tool turned off.
@MainActor
final class ClaudeCodeBrain: ClaudeBrain {
    var onText: (String) -> Void = { _ in }
    var onFinish: (Result<String, Error>) -> Void = { _ in }
    private(set) var isBusy = false

    private let model: String
    private let system: String
    private let server: MCPServer
    private let context: ContextProvider

    private var process: Process?
    private var stdin: FileHandle?
    private var lineBuffer = Data()
    private var lastText = ""
    private var stderrTail = ""
    private var wasCancelled = false

    init(model: String, system: String, server: MCPServer, context: @escaping ContextProvider) {
        self.model = model
        self.system = system
        self.server = server
        self.context = context
    }

    func send(_ text: String) {
        Task { await self.deliver(text) }
    }

    private func deliver(_ text: String) async {
        do {
            try await ensureProcess()
        } catch {
            onFinish(.failure(error))
            return
        }
        let message: String
        if isBusy {
            // Claude Code queues it and reads it right after the current step.
            message = "The user added: \(text)"
        } else {
            let screen = await context()
            var note = ""
            if wasCancelled { note = "(The user stopped the previous task.)\n"; wasCancelled = false }
            message = "\(note)<screen>\n\(screen)\n</screen>\n\n\(text)"
            isBusy = true
            lastText = ""
        }
        write(["type": "user", "message": ["role": "user", "content": [["type": "text", "text": message]]]])
    }

    func cancel() {
        guard isBusy else { return }
        isBusy = false
        wasCancelled = true
        write(["type": "control_request", "request_id": UUID().uuidString, "request": ["subtype": "interrupt"]])
    }

    func shutdown() {
        isBusy = false
        process?.terminationHandler = nil
        process?.terminate()
        process = nil
        stdin = nil
    }

    // MARK: Process

    private func ensureProcess() async throws {
        if let process, process.isRunning { return }
        try await server.start()
        guard let executable = Self.findClaude() else {
            throw ClaudeError(message: "Claude Code is not installed (no `claude` found). Install it, or switch Claude to API key in Settings.")
        }

        let mcp: [String: Any] = ["mcpServers": ["glidepath": [
            "type": "http", "url": server.url, "headers": ["Authorization": "Bearer \(server.token)"],
        ]]]
        let mcpJSON = String(data: try JSONSerialization.data(withJSONObject: mcp), encoding: .utf8) ?? "{}"

        let workdir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Glidepath/claude", isDirectory: true)
        try? FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: true)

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
            "--mcp-config", mcpJSON,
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
            Task { @MainActor in self?.consume(data) }
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let text = String(data: handle.availableData, encoding: .utf8) ?? ""
            Task { @MainActor in
                guard let self else { return }
                self.stderrTail = String((self.stderrTail + text).suffix(600))
            }
        }
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            Task { @MainActor in self?.processEnded(status: status) }
        }
        try process.run()
        self.process = process
        stdin = input.fileHandleForWriting
    }

    private func processEnded(status: Int32) {
        process = nil
        stdin = nil
        guard isBusy else { return }
        isBusy = false
        let detail = stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
        onFinish(.failure(ClaudeError(message: "Claude Code exited (\(status))\(detail.isEmpty ? "" : ": \(detail)")")))
    }

    private func write(_ object: [String: Any]) {
        guard let stdin, var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(0x0A)
        try? stdin.write(contentsOf: data)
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
            let blocks = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            for block in blocks where block["type"] as? String == "text" {
                if let text = block["text"] as? String, !text.isEmpty {
                    lastText = text
                    if isBusy { onText(text + " ") }
                }
            }
        case "result":
            // A result for an interrupted run arrives after cancel(); it is not news.
            guard isBusy else { return }
            isBusy = false
            if event["is_error"] as? Bool == true {
                let message = event["result"] as? String ?? (event["subtype"] as? String ?? "error")
                onFinish(.failure(ClaudeError(message: "Claude Code: \(message)")))
            } else {
                onFinish(.success(event["result"] as? String ?? lastText))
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
