import Foundation
import SQLite3

/// Runs one read-only query on an app's SQLite file through the SQLite library.
///
/// The sqlite3 command-line shell is deliberately not used: it adds `readfile()` and
/// `writefile()`, which reach any file the user can, whatever `-readonly` says. Here the
/// connection is read-only, refuses symlinks and ATTACH, and an authorizer allows only
/// SELECT, reads, ordinary functions and a few read-only pragmas.
enum SQLiteReader {
    static let maxRows = 5_000
    /// Pragmas that only look things up; their argument is a table or index name.
    static let lookupPragmas: Set<String> = [
        "table_info", "table_xinfo", "table_list", "index_list", "index_info", "index_xinfo", "foreign_key_list",
    ]
    /// Pragmas that read a value without an argument, and would set it with one.
    static let valuePragmas: Set<String> = ["user_version", "schema_version", "page_count", "page_size", "encoding"]
    static let deniedFunctions: Set<String> = ["load_extension", "readfile", "writefile", "edit", "fts3_tokenizer"]

    private final class Deadline {
        let at: Double
        init(_ seconds: Double) { at = ProcessInfo.processInfo.systemUptime + seconds }
    }

    /// The rows as a JSON array of objects, columns in query order.
    static func query(_ file: URL, _ sql: String, timeout: Double = 30) throws -> String {
        var db: OpaquePointer?
        // NOFOLLOW refuses a symlink anywhere in the path. The folders were already checked
        // to be inside the container, so resolve them (macOS's /var is itself a link) and
        // keep refusing a database file that is a link.
        // Foundation maps /private/var back to /var, so ask realpath(3).
        guard let folder = realpath(file.deletingLastPathComponent().path, nil) else {
            throw LeanSimError.invalid("No folder for \(file.lastPathComponent).")
        }
        defer { free(folder) }
        let path = URL(fileURLWithPath: String(cString: folder)).appendingPathComponent(file.lastPathComponent).path
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(db)
            throw LeanSimError.invalid("Cannot open \(file.lastPathComponent) as SQLite: \(message)")
        }
        defer { sqlite3_close(db) }
        sqlite3_limit(db, SQLITE_LIMIT_ATTACHED, 0)
        sqlite3_set_authorizer(db, { _, action, first, second, _, _ in
            switch action {
            case SQLITE_SELECT, SQLITE_READ, SQLITE_RECURSIVE:
                return SQLITE_OK
            case SQLITE_FUNCTION:
                let name = second.map { String(cString: $0).lowercased() } ?? ""
                return SQLiteReader.deniedFunctions.contains(name) ? SQLITE_DENY : SQLITE_OK
            case SQLITE_PRAGMA:
                let name = first.map { String(cString: $0).lowercased() } ?? ""
                if SQLiteReader.lookupPragmas.contains(name) { return SQLITE_OK }
                // With a value (pragma user_version = 3) these write.
                return second == nil && SQLiteReader.valuePragmas.contains(name) ? SQLITE_OK : SQLITE_DENY
            default:
                return SQLITE_DENY
            }
        }, nil)
        let deadline = Deadline(timeout)
        return try withExtendedLifetime(deadline) {
            sqlite3_progress_handler(db, 10_000, { context in
                guard let context else { return 0 }
                let deadline = Unmanaged<Deadline>.fromOpaque(context).takeUnretainedValue()
                return ProcessInfo.processInfo.systemUptime > deadline.at ? 1 : 0
            }, Unmanaged.passUnretained(deadline).toOpaque())

            var statement: OpaquePointer?
            var tail: UnsafePointer<CChar>?
            let prepared = sql.withCString { sqlite3_prepare_v2(db, $0, -1, &statement, &tail) }
            defer { sqlite3_finalize(statement) }
            guard prepared == SQLITE_OK, let statement else {
                throw LeanSimError.invalid("SQL refused: \(String(cString: sqlite3_errmsg(db))). Only read-only SELECT queries are allowed.")
            }
            if let tail, !String(cString: tail).trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: ";"))).isEmpty {
                throw LeanSimError.invalid("Run one statement at a time.")
            }
            guard sqlite3_stmt_readonly(statement) != 0 else {
                throw LeanSimError.invalid("Only read-only queries are allowed.")
            }
            let columns = (0..<sqlite3_column_count(statement)).map { String(cString: sqlite3_column_name(statement, $0)) }
            var rows: [String] = []
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else {
                    let message = step == SQLITE_INTERRUPT ? "timed out after \(Int(timeout)) s" : String(cString: sqlite3_errmsg(db))
                    throw LeanSimError.invalid("Query failed: \(message)")
                }
                guard rows.count < maxRows else { break }
                let fields = try columns.indices.map { index -> String in
                    let i = Int32(index)
                    let value: Any
                    switch sqlite3_column_type(statement, i) {
                    case SQLITE_INTEGER: value = sqlite3_column_int64(statement, i)
                    case SQLITE_FLOAT: value = sqlite3_column_double(statement, i)
                    case SQLITE_TEXT: value = String(cString: sqlite3_column_text(statement, i))
                    case SQLITE_BLOB: value = "<blob, \(sqlite3_column_bytes(statement, i)) bytes>"
                    default: value = NSNull()
                    }
                    return try json(columns[index]) + ":" + json(value)
                }
                rows.append("{" + fields.joined(separator: ",") + "}")
            }
            return "[" + rows.joined(separator: ",\n") + "]"
        }
    }

    private static func json(_ value: Any) throws -> String {
        if let double = value as? Double, !double.isFinite { return "null" }
        let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }
}
