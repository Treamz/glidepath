import Foundation

/// Builds the operator agent the user picked, with its own locked-down working folder.
@MainActor
enum Operators {
    static func make(_ backend: ClaudeTransport, settings: Settings, system: String, tools: [ToolSpec],
                     server: MCPServer, handler: @escaping ToolHandler, context: @escaping ContextProvider) throws -> ClaudeBrain {
        server.tools = tools
        server.handleTool = handler
        switch backend {
        case .demo:
            return DemoBrain(handleTool: handler)
        case .api:
            return ClaudeAPIBrain(apiKey: settings.anthropicKey.trimmingCharacters(in: .whitespacesAndNewlines),
                                  model: settings.claudeModel, system: system, tools: tools,
                                  handleTool: handler, context: context)
        case .claudeCode:
            return ClaudeCodeBrain(model: settings.claudeCodeModel, system: system, server: server, context: context)
        case .codex:
            return CodexBrain(model: settings.codexModel, system: system, server: server, context: context)
        case .openCode:
            guard let exe = findOpenCode() else { throw ClaudeError(message: "OpenCode is not installed.") }
            let dir = try workdir("opencode")
            try writeOpenCodeConfig(in: dir, system: system)
            return ACPBrain(launch: .init(name: "OpenCode", executable: exe, arguments: ["acp"], workdir: dir,
                                          model: settings.openCodeModel, loginHint: "run `opencode auth login` in Terminal",
                                          requiredMode: "glidepath"),
                            server: server, context: context)
        case .geminiCLI:
            guard let exe = findGeminiCLI() else { throw ClaudeError(message: "Gemini CLI is not installed.") }
            let dir = try workdir("gemini")
            try writeGeminiConfig(in: dir, system: system)
            var args = ["--acp", "--skip-trust"]
            let model = settings.geminiCLIModel.trimmingCharacters(in: .whitespaces)
            if !model.isEmpty { args += ["-m", model] }
            return ACPBrain(launch: .init(name: "Gemini CLI", executable: exe, arguments: args, workdir: dir,
                                          model: "", loginHint: "run `gemini` once in Terminal and sign in with Google"),
                            server: server, context: context)
        }
    }

    private static func workdir(_ name: String) throws -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Glidepath/agents/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A primary agent that may use nothing but Glidepath's MCP tools: every other action is denied
    /// (agent rules are applied last, so they win over the user's own config).
    private static func writeOpenCodeConfig(in dir: URL, system: String) throws {
        let config: [String: Any] = [
            "$schema": "https://opencode.ai/config.json",
            "default_agent": "glidepath",
            // Repeated at the top level, so even a session that isn't on our agent can't run anything else.
            "permissions": [
                ["action": "*", "resource": "*", "effect": "deny"],
                ["action": "glidepath_*", "resource": "*", "effect": "allow"],
            ],
            "agents": [
                "glidepath": [
                    "mode": "primary",
                    "description": "Operates the Mac through Glidepath's screen tools only",
                    "system": system,
                    "permissions": [
                        ["action": "*", "resource": "*", "effect": "deny"],
                        ["action": "glidepath_*", "resource": "*", "effect": "allow"],
                    ],
                ],
            ],
        ]
        let folder = dir.appendingPathComponent(".opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: folder.appendingPathComponent("opencode.jsonc"), options: .atomic)
    }

    /// Gemini CLI: its built-in tools excluded, our prompt as the folder's GEMINI.md.
    /// Anything still asking for permission that isn't a Glidepath tool is refused by ACPBrain.
    private static func writeGeminiConfig(in dir: URL, system: String) throws {
        let builtins = ["run_shell_command", "write_file", "replace", "edit", "read_file", "read_many_files", "glob",
                        "search_file_content", "grep_search", "list_directory", "web_fetch", "google_web_search",
                        "save_memory", "write_todos", "activate_skill"]
        // An allowlist, not just a denylist: "core" names the only built-in tools allowed, and none of
        // ours is built in, so no built-in tool is left. Only the glidepath MCP server may load.
        let settings: [String: Any] = [
            "tools": ["core": ["glidepath_only"], "exclude": builtins],
            "mcp": ["allowed": ["glidepath"]],
            "extensions": ["disabled": ["*"]],
        ]
        let folder = dir.appendingPathComponent(".gemini", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted])
            .write(to: folder.appendingPathComponent("settings.json"), options: .atomic)
        try Data(system.utf8).write(to: dir.appendingPathComponent("GEMINI.md"), options: .atomic)
    }

    static func findOpenCode() -> URL? {
        let home = NSHomeDirectory()
        return ["\(home)/.opencode/bin/opencode", "/opt/homebrew/bin/opencode", "/usr/local/bin/opencode", "\(home)/.local/bin/opencode"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    static func findGeminiCLI() -> URL? {
        let home = NSHomeDirectory()
        return ["/opt/homebrew/bin/gemini", "/usr/local/bin/gemini", "\(home)/.local/bin/gemini", "\(home)/.npm-global/bin/gemini"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    static func isInstalled(_ backend: ClaudeTransport) -> Bool {
        switch backend {
        case .api, .demo: true
        case .claudeCode: ClaudeCodeBrain.findClaude() != nil
        case .openCode: findOpenCode() != nil
        case .codex: CodexBrain.findCodex() != nil
        case .geminiCLI: findGeminiCLI() != nil
        }
    }
}
