import Foundation

/// `Glidepath --mcp-bridge`: a stdio MCP server for agents that can't reach MCP over HTTP
/// (Gemini CLI). Each JSON-RPC line from stdin is posted to the running app's local MCP
/// server, and its reply is written back as one line. URL and token come from the environment.
enum MCPBridge {
    static func run() -> Never {
        let env = ProcessInfo.processInfo.environment
        guard let urlString = env["GLIDEPATH_MCP_URL"], let url = URL(string: urlString),
              let token = env["GLIDEPATH_MCP_TOKEN"] else {
            FileHandle.standardError.write(Data("glidepath bridge: GLIDEPATH_MCP_URL and GLIDEPATH_MCP_TOKEN are required\n".utf8))
            exit(2)
        }
        let session = URLSession(configuration: .ephemeral)
        while let line = readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 120
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.httpBody = Data(line.utf8)

            final class Box: @unchecked Sendable { var data: Data?; var status = 0 }
            let box = Box()
            let done = DispatchSemaphore(value: 0)
            session.dataTask(with: request) { data, response, _ in
                box.data = data
                box.status = (response as? HTTPURLResponse)?.statusCode ?? 0
                done.signal()
            }.resume()
            done.wait()

            if box.status == 200, var body = box.data, !body.isEmpty {
                body.append(0x0A)
                FileHandle.standardOutput.write(body)
            } else if box.status != 202, line.contains("\"id\"") {
                // Tell the agent the request failed rather than leaving it waiting.
                let id = (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])?["id"] ?? NSNull()
                let error: [String: Any] = ["jsonrpc": "2.0", "id": id,
                                            "error": ["code": -32603, "message": "Glidepath is not reachable (HTTP \(box.status))"]]
                if var data = try? JSONSerialization.data(withJSONObject: error) {
                    data.append(0x0A)
                    FileHandle.standardOutput.write(data)
                }
            }
        }
        exit(0)
    }
}
