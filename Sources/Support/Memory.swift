import Foundation
import SQLite3

/// Local memory in SQLite (~/Library/Application Support/Glidepath/glidepath.sqlite3):
/// sessions, the requests made in them with their outcome, and permanent notes the agent was
/// asked to remember. Nothing here leaves the Mac except the notes, which go into the prompts.
@MainActor
final class Memory {
    static let shared = Memory()

    struct Note: Identifiable, Equatable {
        let id: Int64
        let at: Date
        let text: String
    }

    struct TaskEntry: Identifiable, Equatable {
        let id: Int64
        let at: Date
        let request: String
        let outcome: String
        let status: String
    }

    /// Notes are capped so the prompt stays small.
    static let maxNotes = 100
    static let maxNoteLength = 500

    private var db: OpaquePointer?
    private var sessionID: Int64 = 0

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Glidepath", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("glidepath.sqlite3").path
        guard sqlite3_open(path, &db) == SQLITE_OK else { Log.info("memory: cannot open database"); return }
        exec("""
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS sessions (id INTEGER PRIMARY KEY, started REAL NOT NULL, ended REAL, mode TEXT, agent TEXT);
        CREATE TABLE IF NOT EXISTS tasks (id INTEGER PRIMARY KEY, session INTEGER NOT NULL, at REAL NOT NULL,
            request TEXT NOT NULL, outcome TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'running');
        CREATE TABLE IF NOT EXISTS memory (id INTEGER PRIMARY KEY, at REAL NOT NULL, note TEXT NOT NULL);
        CREATE INDEX IF NOT EXISTS tasks_at ON tasks(at);
        """)
    }

    // MARK: Sessions and tasks

    func beginSession(mode: String, agent: String) {
        run("INSERT INTO sessions (started, mode, agent) VALUES (?, ?, ?)", [Date().timeIntervalSince1970, mode, agent])
        sessionID = sqlite3_last_insert_rowid(db)
    }

    func endSession() {
        guard sessionID != 0 else { return }
        run("UPDATE sessions SET ended = ? WHERE id = ?", [Date().timeIntervalSince1970, sessionID])
        run("UPDATE tasks SET status = 'interrupted' WHERE session = ? AND status = 'running'", [sessionID])
        sessionID = 0
    }

    /// Records a request; returns its id for the outcome later.
    @discardableResult
    func beginTask(_ request: String) -> Int64 {
        guard sessionID != 0 else { return 0 }
        run("UPDATE tasks SET status = 'superseded' WHERE session = ? AND status = 'running'", [sessionID])
        run("INSERT INTO tasks (session, at, request) VALUES (?, ?, ?)",
            [sessionID, Date().timeIntervalSince1970, Redactor.redact(String(request.prefix(2000)))])
        return sqlite3_last_insert_rowid(db)
    }

    func finishLatestTask(outcome: String, status: String) {
        guard sessionID != 0 else { return }
        run("""
            UPDATE tasks SET outcome = ?, status = ? WHERE id = (SELECT id FROM tasks WHERE session = ? AND status = 'running' ORDER BY id DESC LIMIT 1)
            """, [Redactor.redact(String(outcome.prefix(2000))), status, sessionID])
    }

    func recentTasks(limit: Int = 30) -> [TaskEntry] {
        query("SELECT id, at, request, outcome, status FROM tasks ORDER BY id DESC LIMIT ?", [limit]) { row in
            TaskEntry(id: sqlite3_column_int64(row, 0), at: Date(timeIntervalSince1970: sqlite3_column_double(row, 1)),
                      request: Self.text(row, 2), outcome: Self.text(row, 3), status: Self.text(row, 4))
        }
    }

    /// The last task that never finished, to offer picking it up again. `interrupted` is a
    /// clean quit; `stopped` is the user pressing Stop; `running` is a crash or a kill.
    func unfinishedTask() -> TaskEntry? {
        query("SELECT id, at, request, outcome, status FROM tasks WHERE status IN ('interrupted', 'stopped', 'running') AND at > ? ORDER BY id DESC LIMIT 1",
              [Date().addingTimeInterval(-6 * 3600).timeIntervalSince1970]) { row in
            TaskEntry(id: sqlite3_column_int64(row, 0), at: Date(timeIntervalSince1970: sqlite3_column_double(row, 1)),
                      request: Self.text(row, 2), outcome: Self.text(row, 3), status: Self.text(row, 4))
        }.first
    }

    func markResumed(_ id: Int64) { run("UPDATE tasks SET status = 'resumed' WHERE id = ?", [id]) }

    // MARK: Permanent memory

    func remember(_ note: String) -> String {
        let clean = Redactor.redact(note.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !clean.isEmpty else { return "Nothing to remember." }
        guard clean.count <= Self.maxNoteLength else { return "Too long; keep a note under \(Self.maxNoteLength) characters." }
        guard notes().count < Self.maxNotes else { return "Permanent memory is full (\(Self.maxNotes) notes); ask the user to remove some in Settings." }
        run("INSERT INTO memory (at, note) VALUES (?, ?)", [Date().timeIntervalSince1970, clean])
        return "Remembered."
    }

    func notes() -> [Note] {
        query("SELECT id, at, note FROM memory ORDER BY id", []) { row in
            Note(id: sqlite3_column_int64(row, 0), at: Date(timeIntervalSince1970: sqlite3_column_double(row, 1)), text: Self.text(row, 2))
        }
    }

    func forget(_ id: Int64) { run("DELETE FROM memory WHERE id = ?", [id]) }

    func resetAll() {
        exec("DELETE FROM memory; DELETE FROM tasks; DELETE FROM sessions;")
    }

    /// The notes as a prompt section, or "" when there are none.
    func promptSection() -> String {
        let list = notes()
        guard !list.isEmpty else { return "" }
        return "\n\nThings the user asked you to remember:\n" + list.map { "- \($0.text)" }.joined(separator: "\n")
    }

    // MARK: SQLite

    private func exec(_ sql: String) {
        guard let db else { return }
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            Log.info("memory: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    private func prepare(_ sql: String, _ args: [Any]) -> OpaquePointer? {
        guard let db else { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            Log.info("memory: \(String(cString: sqlite3_errmsg(db)))")
            return nil
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, arg) in args.enumerated() {
            let index = Int32(i + 1)
            switch arg {
            case let v as Int64: sqlite3_bind_int64(statement, index, v)
            case let v as Int: sqlite3_bind_int64(statement, index, Int64(v))
            case let v as Double: sqlite3_bind_double(statement, index, v)
            case let v as String: sqlite3_bind_text(statement, index, v, -1, transient)
            default: sqlite3_bind_null(statement, index)
            }
        }
        return statement
    }

    private func run(_ sql: String, _ args: [Any]) {
        guard let statement = prepare(sql, args) else { return }
        defer { sqlite3_finalize(statement) }
        if sqlite3_step(statement) != SQLITE_DONE, let db { Log.info("memory: \(String(cString: sqlite3_errmsg(db)))") }
    }

    private func query<T>(_ sql: String, _ args: [Any], _ map: (OpaquePointer) -> T) -> [T] {
        guard let statement = prepare(sql, args) else { return [] }
        defer { sqlite3_finalize(statement) }
        var rows: [T] = []
        while sqlite3_step(statement) == SQLITE_ROW { rows.append(map(statement)) }
        return rows
    }

    private static func text(_ row: OpaquePointer, _ column: Int32) -> String {
        guard let c = sqlite3_column_text(row, column) else { return "" }
        return String(cString: c)
    }
}
