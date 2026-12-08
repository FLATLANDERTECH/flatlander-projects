import Foundation
import SQLite3
import Darwin

// The engine owns this connection on one serial queue. Assignment and its history entry commit together.
final class Journal {
    private var db: OpaquePointer?
    private let lock: Int32
    init(_ directory: URL) throws {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        lock = open(directory.appendingPathComponent("service.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw Issue("Cannot open the service lock.") }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { close(lock); throw Issue("Another sorting service holds the lock.") }
        guard sqlite3_open(directory.appendingPathComponent("Projects.sqlite").path, &db) == SQLITE_OK else {
            sqlite3_close(db); close(lock); throw Issue("Cannot open the project journal.")
        }
        try sql("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA fullfsync=ON; CREATE TABLE IF NOT EXISTS settings(id INTEGER PRIMARY KEY, value TEXT NOT NULL); CREATE TABLE IF NOT EXISTS history(id INTEGER PRIMARY KEY, value TEXT NOT NULL);")
    }
    deinit { sqlite3_close(db); close(lock) }
    private func sql(_ statement: String) throws {
        guard sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else { throw Issue(String(cString: sqlite3_errmsg(db))) }
    }
    private func rows<T: Decodable>(_ query: String, as type: T.Type) throws -> [T] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { throw Issue(String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(stmt) }
        var result: [T] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW, let buffer = sqlite3_column_text(stmt, 0) else { throw Issue("Cannot read the project journal.") }
            result.append(try JSONDecoder().decode(T.self, from: Data(bytes: buffer, count: Int(sqlite3_column_bytes(stmt, 0)))))
        }
    }
    func load() throws -> ProjectState? { try rows("SELECT value FROM settings WHERE id=1", as: ProjectState.self).first }
    func history(limit: Int = 200, offset: Int = 0) throws -> [Entry] {
        try rows("SELECT value FROM history ORDER BY id DESC LIMIT \(limit) OFFSET \(offset)", as: Entry.self)
    }
    private func insert<T: Encodable>(_ statement: String, _ item: T) throws {
        let data = try JSONEncoder().encode(item)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, statement, -1, &stmt, nil) == SQLITE_OK else { throw Issue("Cannot prepare journal update.") }
        defer { sqlite3_finalize(stmt) }
        try data.withUnsafeBytes { bytes in
            guard sqlite3_bind_text(stmt, 1, bytes.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(bytes.count), nil) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_DONE else { throw Issue(String(cString: sqlite3_errmsg(db))) }
            sqlite3_clear_bindings(stmt)
        }
    }
    func save(_ state: ProjectState, entry: Entry?) throws {
        try sql("BEGIN IMMEDIATE")
        do {
            var snapshot = state
            snapshot.history = []
            try insert("INSERT OR REPLACE INTO settings(id,value) VALUES(1,?)", snapshot)
            if let entry { try insert("INSERT INTO history(value) VALUES(?)", entry) }
            try sql("COMMIT")
        } catch {
            try? sql("ROLLBACK")
            throw error
        }
    }
}
