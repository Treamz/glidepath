import Foundation

/// Claude through the Messages API with streaming tool use. Each tool runs the moment
/// its block finishes streaming, while Claude is still writing the next one.
@MainActor
final class ClaudeAPIBrain: ClaudeBrain {
    var onText: (String) -> Void = { _ in }
    var onFinish: (Result<String, Error>) -> Void = { _ in }
    private(set) var isBusy = false
    var acceptsTools: Bool { isBusy }
    /// Bumped on every run and every cancel; tool tasks from an older run don't execute.
    private var generation = 0

    private let apiKey: String
    private let model: String
    private let system: String
    private let tools: [[String: Any]]
    private let handleTool: ToolHandler
    private let context: ContextProvider

    private var history: [[String: Any]] = []
    private var additions: [String] = []
    private var runTask: Task<Void, Never>?
    private var wasCancelled = false

    init(apiKey: String, model: String, system: String, tools: [ToolSpec],
         handleTool: @escaping ToolHandler, context: @escaping ContextProvider) {
        self.apiKey = apiKey
        self.model = model
        self.system = system
        var rendered = tools.map(\.claude)
        // Cache the long, fixed prefix (system + tools) across turns.
        if var last = rendered.popLast() {
            last["cache_control"] = ["type": "ephemeral"]
            rendered.append(last)
        }
        self.tools = rendered
        self.handleTool = handleTool
        self.context = context
    }

    func send(_ text: String) {
        if isBusy {
            additions.append(text)
            return
        }
        isBusy = true
        generation += 1
        runTask = Task { [weak self] in await self?.run(firstMessage: text) }
    }

    func cancel() {
        generation += 1
        runTask?.cancel()
        runTask = nil
        additions.removeAll()
        if isBusy { wasCancelled = true }
        isBusy = false
    }

    func shutdown() { cancel() }

    // MARK: The loop

    private func run(firstMessage: String) async {
        let screen = await context()
        var note = ""
        if wasCancelled { note = "(The user stopped the previous task.)\n"; wasCancelled = false }
        appendUser([["type": "text", "text": "\(note)<screen>\n\(screen)\n</screen>\n\n\(firstMessage)"]])

        var finalText = ""
        do {
            for _ in 0..<40 {
                try Task.checkCancellation()
                let turn = try await streamTurn()
                try Task.checkCancellation()
                finalText = turn.text
                // An empty assistant turn would make every later request invalid.
                guard !turn.blocks.isEmpty else { break }
                history.append(["role": "assistant", "content": turn.blocks])
                var results = turn.results
                if !additions.isEmpty {
                    results.append(["type": "text", "text": additions.map { "The user added: \($0)" }.joined(separator: "\n")])
                    additions.removeAll()
                }
                if turn.stopReason != "tool_use" && results.isEmpty { break }
                if results.isEmpty { break }
                appendUser(results)
            }
            trimHistory()
            additions.removeAll()
            isBusy = false
            runTask = nil
            onFinish(.success(finalText))
        } catch is CancellationError {
            // cancel() already reset the state.
        } catch {
            if Task.isCancelled { return }
            isBusy = false
            runTask = nil
            onFinish(.failure(error))
        }
    }

    private struct Turn {
        var blocks: [[String: Any]] = []
        var results: [[String: Any]] = []
        var text = ""
        var stopReason = ""
    }

    /// One streamed request. Tools start as soon as their input is complete.
    private func streamTurn() async throws -> Turn {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        let body: [String: Any] = [
            "model": model,
            "max_tokens": 2048,
            "stream": true,
            "system": [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]],
            "tools": tools,
            "messages": history,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            var errorText = ""
            for try await line in bytes.lines { errorText += line; if errorText.count > 2000 { break } }
            throw ClaudeError(message: "Claude API \(http.statusCode): \(Self.errorMessage(errorText))")
        }

        var turn = Turn()
        var current: [String: Any]?
        var partialJSON = ""
        var textBuffer = ""
        // Tools run one after another, in the order Claude wrote them.
        var toolChain: Task<JSONList, Never>?

        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String else { continue }

            switch type {
            case "content_block_start":
                current = event["content_block"] as? [String: Any]
                partialJSON = ""
                textBuffer = ""
            case "content_block_delta":
                guard let delta = event["delta"] as? [String: Any] else { break }
                if let text = delta["text"] as? String {
                    textBuffer += text
                    onText(text)
                } else if let json = delta["partial_json"] as? String {
                    partialJSON += json
                }
            case "content_block_stop":
                guard var block = current else { break }
                current = nil
                if block["type"] as? String == "text" {
                    block["text"] = textBuffer
                    turn.text += textBuffer
                    if !textBuffer.isEmpty { turn.blocks.append(block) }
                } else if block["type"] as? String == "tool_use" {
                    let parsed = (try? JSONSerialization.jsonObject(with: Data((partialJSON.isEmpty ? "{}" : partialJSON).utf8))) as? [String: Any]
                    let input = parsed ?? [:]
                    block["input"] = input
                    turn.blocks.append(block)
                    let id = block["id"] as? String ?? ""
                    let name = block["name"] as? String ?? ""
                    let previous = toolChain
                    let handler = handleTool
                    let args = JSONBox(input)
                    let runGeneration = generation
                    let truncated = parsed == nil
                    toolChain = Task { @MainActor [weak self] in
                        var done = await previous?.value.items ?? []
                        let outcome: ToolOutcome
                        if truncated {
                            // Never act on cut-off arguments: a missing x/y would click the corner.
                            outcome = ToolOutcome(json: ["error": "The tool input was malformed or cut off; call the tool again."])
                        } else if self?.generation != runGeneration {
                            outcome = ToolOutcome(json: ["error": "Stopped by the user. Do not continue."])
                        } else {
                            outcome = await handler(name, args.value)
                        }
                        done.append(Self.toolResult(id: id, outcome: outcome))
                        return JSONList(items: done)
                    }
                }
            case "message_delta":
                if let delta = event["delta"] as? [String: Any], let reason = delta["stop_reason"] as? String {
                    turn.stopReason = reason
                }
            case "error":
                let message = (event["error"] as? [String: Any])?["message"] as? String ?? "unknown"
                throw ClaudeError(message: "Claude API: \(message)")
            default:
                break
            }
        }
        turn.results = await toolChain?.value.items ?? []
        return turn
    }

    /// JSON objects only ever touched on the main actor, passed between its tasks.
    private struct JSONList: @unchecked Sendable { var items: [[String: Any]] }
    private struct JSONBox: @unchecked Sendable {
        let value: [String: Any]
        init(_ value: [String: Any]) { self.value = value }
    }

    // MARK: History

    private func appendUser(_ content: [[String: Any]]) {
        // Consecutive user turns (after a cancelled run) are merged into one.
        if var last = history.last, last["role"] as? String == "user", var blocks = last["content"] as? [[String: Any]] {
            blocks.append(contentsOf: content)
            last["content"] = blocks
            history[history.count - 1] = last
        } else {
            history.append(["role": "user", "content": content])
        }
    }

    /// Keeps cost down: old screenshots become a placeholder, and very old turns go.
    private func trimHistory() {
        var imagesKept = 0
        for i in stride(from: history.count - 1, through: 0, by: -1) {
            guard var blocks = history[i]["content"] as? [[String: Any]] else { continue }
            for j in blocks.indices where blocks[j]["type"] as? String == "tool_result" {
                guard var inner = blocks[j]["content"] as? [[String: Any]],
                      inner.contains(where: { $0["type"] as? String == "image" }) else { continue }
                imagesKept += 1
                if imagesKept > 1 {
                    inner.removeAll { $0["type"] as? String == "image" }
                    inner.append(["type": "text", "text": "[old screenshot removed]"])
                    blocks[j]["content"] = inner
                }
            }
            history[i]["content"] = blocks
        }
        // Drop whole exchanges from the front, always starting again at a plain user message.
        while history.count > 60 {
            history.removeFirst()
            while let first = history.first, !Self.isPlainUserMessage(first) { history.removeFirst() }
        }
    }

    private static func isPlainUserMessage(_ message: [String: Any]) -> Bool {
        guard message["role"] as? String == "user", let blocks = message["content"] as? [[String: Any]] else { return false }
        return !blocks.contains { $0["type"] as? String == "tool_result" }
    }

    private static func toolResult(id: String, outcome: ToolOutcome) -> [String: Any] {
        var content: [[String: Any]] = [["type": "text", "text": outcome.jsonString]]
        if let jpeg = outcome.imageJPEG {
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]])
        }
        var result: [String: Any] = ["type": "tool_result", "tool_use_id": id, "content": content]
        if outcome.isError { result["is_error"] = true }
        return result
    }

    private static func errorMessage(_ body: String) -> String {
        if let data = body.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = (object["error"] as? [String: Any])?["message"] as? String { return message }
        return String(body.prefix(300))
    }
}
