import Foundation

/// Runs Glidepath's tools for Claude. Supplied by the Agent, which applies Stop and locking.
typealias ToolHandler = @MainActor (_ name: String, _ args: [String: Any]) async -> ToolOutcome
/// Builds the text snapshot of the frontmost window sent with each user message.
typealias ContextProvider = @MainActor () async -> String

/// Claude as a turn-based operator: the API with a key, or the user's Claude Code.
@MainActor
protocol ClaudeBrain: AnyObject {
    /// Text Claude says, piece by piece.
    var onText: (String) -> Void { get set }
    /// The run finished; the argument is its final text (may be empty), or an error.
    var onFinish: (Result<String, Error>) -> Void { get set }
    var isBusy: Bool { get }
    /// False once a run was cancelled: tool calls still in flight from it must be refused.
    var acceptsTools: Bool { get }

    /// Start a task, or, while one runs, add to it ("The user added: …").
    func send(_ text: String)
    /// Abandon the current run. History stays usable for the next one.
    func cancel()
    func shutdown()
}

struct ClaudeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
