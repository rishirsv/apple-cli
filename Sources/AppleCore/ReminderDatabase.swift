// Store selection and search folding adapted from viticci/remctl (MIT).
// See ThirdPartyNotices/Reminders.txt.
import Foundation
import EventKit
import SQLite3

private let sqliteCopied = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// One read transaction per CLI invocation. SQLite opens the Apple store read-only.
final class ReminderDatabase {
    private let handle: OpaquePointer
    let url: URL

    init(url: URL) throws {
        var database: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let database else {
            sqlite3_close(database)
            throw CLIError("reminders_store_access", Self.accessHint)
        }
        self.handle = database
        self.url = url
        sqlite3_busy_timeout(database, 2000)
        let registered = sqlite3_create_function_v2(database, "apple_fold", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil,
            { ctx, _, values in
                let raw = values.flatMap { sqlite3_value_text($0[0]) }
                let value = raw.map { String(cString: $0) } ?? ""
                let folded = value.decomposedStringWithCompatibilityMapping.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                sqlite3_result_text(ctx, folded, -1, sqliteCopied)
            }, nil, nil, nil)
        guard registered == SQLITE_OK else { throw CLIError("reminders_store", "Could not initialize Reminders search.") }
        _ = try rows("BEGIN")
    }

    deinit { sqlite3_close(handle) }

    private static let accessHint = "Allow Apple CLI in System Settings > Privacy & Security > Full Disk Access, then run the command again."

    static func live() throws -> ReminderDatabase {
        var status = EKEventStore.authorizationStatus(for: .reminder)
        if status == .notDetermined {
            let store = EKEventStore()
            let ready = DispatchSemaphore(value: 0)
            store.requestFullAccessToReminders { _, _ in ready.signal() }
            ready.wait()
            status = EKEventStore.authorizationStatus(for: .reminder)
        }
        guard status == .fullAccess else {
            throw CLIError("reminders_permission", "Allow Apple CLI to access Reminders in System Settings > Privacy & Security > Reminders.")
        }
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.reminders/Container_v1/Stores")
        let entries: [URL]
        do { entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) }
        catch let error as NSError {
            if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                throw CLIError("reminders_store_missing", "Open Reminders and let its accounts sync, then retry.")
            }
            throw CLIError("reminders_store_access", accessHint)
        }
        return try selectStore(entries)
    }

    // Upstream IDs are SQLite primary keys scoped to a single store. Choose
    // consistently using live record counts, rather than merging conflicting IDs.
    static func selectStore(_ entries: [URL]) throws -> ReminderDatabase {
        let candidates = entries.filter { $0.lastPathComponent.hasPrefix("Data-") && $0.pathExtension == "sqlite" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !candidates.isEmpty else { throw CLIError("reminders_store_missing", "Open Reminders and let its accounts sync, then retry.") }
        var selected: ReminderDatabase?, best = [Double](), lastError: Error?
        for candidate in candidates {
            do {
                let db = try ReminderDatabase(url: candidate)
                let score = try db.selectionScore()
                if selected == nil || best.lexicographicallyPrecedes(score) { selected = db; best = score }
            } catch { lastError = error }
        }
        if let selected { return selected }
        throw lastError ?? CLIError("reminders_schema", "No supported Reminders store was found.")
    }

    private func selectionScore() throws -> [Double] {
        func scalar(_ sql: String) throws -> Double {
            (try rows(sql).first?["v"] as? NSNumber)?.doubleValue ?? 0
        }
        func size(_ suffix: String) -> Double {
            ((try? FileManager.default.attributesOfItem(atPath: url.path + suffix)[.size]) as? NSNumber)?.doubleValue ?? 0
        }
        return [try scalar("SELECT count(*) AS v FROM ZREMCDREMINDER WHERE COALESCE(ZMARKEDFORDELETION,0)=0"),
                try scalar("SELECT count(*) AS v FROM ZREMCDREMINDER WHERE COALESCE(ZMARKEDFORDELETION,0)=0 AND COALESCE(ZCOMPLETED,0)=0"),
                try scalar("SELECT count(*) AS v FROM ZREMCDBASELIST WHERE COALESCE(ZMARKEDFORDELETION,0)=0 AND ZNAME != ''"),
                try scalar("SELECT count(*) AS v FROM ZREMCDOBJECT WHERE COALESCE(ZMARKEDFORDELETION,0)=0"),
                (try? scalar("SELECT max(coalesce(ZMODIFIEDDATE,ZLASTMODIFIEDDATE,ZCREATIONDATE,0)) AS v FROM ZREMCDOBJECT")) ?? 0,
                size("-wal") + size("-shm"), size("")]
    }

    func rows(_ sql: String, _ params: [Any] = []) throws -> [[String:Any]] {
        var statement: OpaquePointer?
        func failure() -> CLIError {
            let code = sqlite3_errcode(handle) & 0xff
            if [SQLITE_PERM, SQLITE_AUTH, SQLITE_CANTOPEN, SQLITE_READONLY].contains(code) {
                return CLIError("reminders_store_access", Self.accessHint)
            }
            return CLIError("reminders_database", "Reminders store read failed: " + String(cString: sqlite3_errmsg(handle)))
        }
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_stmt_readonly(statement) != 0, sqlite3_bind_parameter_count(statement) == params.count else {
            throw CLIError("reminders_query","Invalid internal read query.")
        }
        for (i,p) in params.enumerated() {
            let index = Int32(i + 1)
            let rc: Int32
            switch p {
            case let n as Int: rc = sqlite3_bind_int64(statement,index,Int64(n))
            case let s as String: rc = sqlite3_bind_text(statement,index,s,Int32(s.utf8.count),sqliteCopied)
            case is NSNull: rc = sqlite3_bind_null(statement,index)
            default: throw CLIError("reminders_query","Unsupported internal query argument.")
            }
            guard rc == SQLITE_OK else { throw failure() }
        }
        var result = [[String:Any]]()
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_DONE { return result }
            guard rc == SQLITE_ROW else { throw failure() }
            var row = [String:Any]()
            for i in 0..<sqlite3_column_count(statement) {
                let key = String(cString: sqlite3_column_name(statement,i))
                switch sqlite3_column_type(statement,i) {
                case SQLITE_INTEGER: row[key] = Int(sqlite3_column_int64(statement,i))
                case SQLITE_FLOAT: row[key] = sqlite3_column_double(statement,i)
                case SQLITE_TEXT: row[key] = String(decoding: UnsafeBufferPointer(start: sqlite3_column_text(statement,i), count: Int(sqlite3_column_bytes(statement,i))), as: UTF8.self)
                case SQLITE_BLOB:
                    if let bytes = sqlite3_column_blob(statement,i) { row[key] = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement,i))) }
                    else { row[key] = Data() }
                default: row[key] = NSNull()
                }
            }
            result.append(row)
        }
    }
}
