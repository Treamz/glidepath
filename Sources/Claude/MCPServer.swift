import Foundation
import Network

/// A tiny MCP server (Streamable HTTP, JSON responses) on 127.0.0.1, so Claude Code
/// can call Glidepath's tools. Every request must carry a per-launch bearer token.
@MainActor
final class MCPServer {
    private(set) var port: UInt16 = 0
    let token = UUID().uuidString + UUID().uuidString
    var tools: [ToolSpec] = []
    var handleTool: ToolHandler = { _, _ in ToolOutcome(json: ["error": "Not ready"]) }

    private var listener: NWListener?

    var url: String { "http://127.0.0.1:\(port)/mcp" }

    private var starting: Task<Void, Error>?

    func start() async throws {
        if listener != nil, port != 0 { return }
        if let starting { return try await starting.value }
        let task = Task { try await self.listen() }
        starting = task
        defer { starting = nil }
        try await task.value
    }

    private func listen() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.accept(connection) }
        }
        self.listener = listener
        final class Once: @unchecked Sendable { var done = false } // touched on the main queue only
        port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            let once = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !once.done { once.done = true; continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let error):
                    if !once.done { once.done = true; continuation.resume(throwing: error) }
                case .cancelled:
                    if !once.done { once.done = true; continuation.resume(throwing: ClaudeError(message: "Tool server stopped")) }
                default: break
                }
            }
            listener.start(queue: .main)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = 0
    }

    // MARK: HTTP

    private func accept(_ connection: NWConnection) {
        connection.start(queue: .main)
        read(connection, buffer: Data())
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            Task { @MainActor in
                guard let self else { connection.cancel(); return }
                if let request = HTTPRequest(buffer) {
                    await self.respond(to: request, on: connection)
                } else if complete || error != nil || buffer.count > 8 << 20 {
                    connection.cancel()
                } else {
                    self.read(connection, buffer: buffer)
                }
            }
        }
    }

    private func respond(to request: HTTPRequest, on connection: NWConnection) async {
        guard request.headers["authorization"] == "Bearer \(token)" else {
            send(connection, status: "401 Unauthorized", body: nil); return
        }
        guard request.method == "POST", request.path.hasPrefix("/mcp") else {
            send(connection, status: "405 Method Not Allowed", body: nil); return
        }
        guard let message = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            send(connection, status: "400 Bad Request", body: nil); return
        }
        // Notifications and responses get no reply body.
        guard let id = message["id"] else {
            send(connection, status: "202 Accepted", body: nil); return
        }
        let method = message["method"] as? String ?? ""
        let params = message["params"] as? [String: Any] ?? [:]
        var reply: [String: Any] = ["jsonrpc": "2.0", "id": id]

        switch method {
        case "initialize":
            reply["result"] = [
                "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "glidepath", "version": "0.2.0"],
                "instructions": "Tools that see and operate the user's Mac screen.",
            ]
        case "ping":
            reply["result"] = [String: Any]()
        case "tools/list":
            reply["result"] = ["tools": tools.map(\.mcp)]
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            let outcome = await handleTool(name, args)
            var content: [[String: Any]] = [["type": "text", "text": outcome.jsonString]]
            if let jpeg = outcome.imageJPEG {
                content.append(["type": "image", "data": jpeg.base64EncodedString(), "mimeType": "image/jpeg"])
            }
            reply["result"] = ["content": content, "isError": outcome.isError]
        default:
            reply["error"] = ["code": -32601, "message": "Method not found: \(method)"]
        }
        let body = try? JSONSerialization.data(withJSONObject: reply)
        send(connection, status: "200 OK", body: body)
    }

    private func send(_ connection: NWConnection, status: String, body: Data?) {
        var head = "HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Length: \(body?.count ?? 0)\r\n"
        if body != nil { head += "Content-Type: application/json\r\n" }
        head += "\r\n"
        var data = Data(head.utf8)
        if let body { data.append(body) }
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }
}

/// Just enough HTTP/1.1 to read one request with a Content-Length body.
private struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    init?(_ data: Data) {
        guard let range = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[..<range.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ") ?? []
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = max(0, min(Int(headers["content-length"] ?? "0") ?? 0, 8 << 20))
        let bodyStart = range.upperBound
        guard data.count - bodyStart >= length else { return nil }
        method = String(first[0])
        path = String(first[1])
        self.headers = headers
        body = data.subdata(in: bodyStart..<(bodyStart + length))
    }
}
