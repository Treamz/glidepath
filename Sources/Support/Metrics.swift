import Foundation

/// Latency numbers in the log, named like the build brief:
/// capture_ms, first_action_ms (end of the user's words → first tool call), action_apply_ms.
enum Metrics {
    nonisolated(unsafe) private static var heardAt: Date?
    nonisolated(unsafe) private static var waitingForFirstAction = false
    private static let lock = NSLock()

    /// The user finished saying or typing a request.
    static func userRequestEnded() {
        lock.withLock {
            heardAt = Date()
            waitingForFirstAction = true
        }
    }

    /// A model asked for a tool.
    static func toolCalled(_ name: String) {
        let first: Int? = lock.withLock {
            guard waitingForFirstAction, let heardAt else { return nil }
            waitingForFirstAction = false
            return Int(Date().timeIntervalSince(heardAt) * 1000)
        }
        if let first { Log.info("latency first_action_ms=\(first) tool=\(name)") }
    }

    static func action(_ name: String, applyMs: Int, ok: Bool) {
        Log.info("latency action_apply_ms=\(applyMs) tool=\(name) ok=\(ok)")
    }

    static func capture(ms: Int, bytes: Int) {
        // Every frame would flood the log; one in twenty is enough to see the trend.
        lock.withLock { captures += 1 }
        if lock.withLock({ captures % 20 == 1 }) { Log.info("latency capture_ms=\(ms) jpeg_kb=\(bytes / 1024)") }
    }
    nonisolated(unsafe) private static var captures = 0
}
