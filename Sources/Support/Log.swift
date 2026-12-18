import Foundation

/// A plain diagnostic log at ~/Library/Logs/Glidepath/glidepath.log.
/// Never logs keys, audio, frames or what the user says.
enum Log {
    private static let queue = DispatchQueue(label: "glidepath.log")
    nonisolated(unsafe) private static var handle: FileHandle? = {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Glidepath", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("glidepath.log")
        // Start fresh past 2 MB.
        if let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int, size > 2_000_000 {
            try? FileManager.default.removeItem(at: file)
        }
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        let handle = try? FileHandle(forWritingTo: file)
        _ = try? handle?.seekToEnd()
        return handle
    }()

    nonisolated(unsafe) private static let formatter: ISO8601DateFormatter = { // thread-safe for formatting
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withTime, .withFractionalSeconds, .withColonSeparatorInTime]
        return f
    }()

    static func info(_ message: String) {
        let line = "\(formatter.string(from: Date())) \(message)\n"
        queue.async { try? handle?.write(contentsOf: Data(line.utf8)) }
        NSLog("Glidepath: %@", message)
    }
}
