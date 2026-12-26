// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Foundation
import SQLite3

public enum SQLiteValue: Equatable, Sendable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)

    /// A row value as it goes back into a statement.
    public init(_ value: JSONValue) {
        switch value {
        case .null: self = .null
        case .bool(let flag): self = .integer(flag ? 1 : 0)
        case .int(let number): self = .integer(number)
        case .double(let number): self = .real(number)
        case .string(let text): self = .text(text)
        case .array, .object: self = .null
        }
    }
}

public struct SQLiteError: Error, LocalizedError, Sendable {
    public let code: Int32
    /// What SQLite reported, without the statement text.
    public let message: String
    /// The statement that failed, for diagnostics.
    public let statement: String
    public var errorDescription: String? { message }
}

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A connection. Opened read-only unless told otherwise; read-only is enforced twice,
/// by the open flags and by `query_only`, which SQLite itself checks on every statement.
public final class Database {
    private var handle: OpaquePointer?
    public let path: String

    /// A read that has to take the database's shared lock, so a connection that cannot really
    /// read shows it here rather than in the middle of a caller's work.
    private static let probe = "SELECT count(*) FROM sqlite_master"

    public init(path: String, readOnly: Bool = true) throws {
        self.path = path
        let opened = readOnly ? try Database.openReadOnly(path).handle : try Database.connect(path, immutable: false, readOnly: false)
        handle = opened
        sqlite3_busy_timeout(opened, 5000)
    }

    /// The name to open `path` under for reading only: the path itself, or the same as an
    /// immutable file when that is the only way SQLite will read it (see `openReadOnly`).
    public static func nameForReading(_ path: String) throws -> String {
        let (opened, name) = try openReadOnly(path)
        sqlite3_close_v2(opened)
        return name
    }

    /// A database in WAL mode whose owner has quit has no -shm file beside it, and SQLite then
    /// refuses to read it through a read-only connection ("unable to open database file").
    /// Nothing has such a database open, so it is safe to read as an immutable file instead.
    /// Returns the connection and the name it was opened under, so that a second database can
    /// be attached under the same kind of name.
    private static func openReadOnly(_ path: String) throws -> (handle: OpaquePointer, name: String) {
        let opened = try connect(path, immutable: false, readOnly: true)
        try allowReadingOnly(opened, path: path)
        if sqlite3_exec(opened, probe, nil, nil, nil) != SQLITE_CANTOPEN { return (opened, path) }
        sqlite3_close_v2(opened)
        let immutable = try connect(path, immutable: true, readOnly: true)
        try allowReadingOnly(immutable, path: path)
        guard sqlite3_exec(immutable, probe, nil, nil, nil) == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(immutable))
            sqlite3_close_v2(immutable)
            throw UserError("Cannot open database \(path): \(message)")
        }
        return (immutable, immutableName(path))
    }

    private static func immutableName(_ path: String) -> String {
        let encoded = path.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "?", with: "%3F").replacingOccurrences(of: "#", with: "%23")
        return "file:\(encoded)?immutable=1"
    }

    private static func connect(_ path: String, immutable: Bool, readOnly: Bool) throws -> OpaquePointer {
        // Always with the URI flag on: it changes nothing for a plain path, and lets a database
        // attached later be named the same way.
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_URI
        let name = immutable ? immutableName(path) : path
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(name, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            if let handle { sqlite3_close(handle) }
            throw UserError("Cannot open database \(path): \(message)")
        }
        return opened
    }

    private static func allowReadingOnly(_ handle: OpaquePointer, path: String) throws {
        guard sqlite3_exec(handle, "PRAGMA query_only = ON", nil, nil, nil) == SQLITE_OK else {
            sqlite3_close_v2(handle)
            throw UserError("Cannot open database \(path): \(String(cString: sqlite3_errmsg(handle)))")
        }
    }

    deinit { close() }

    public func close() {
        if let handle { sqlite3_close_v2(handle) }
        handle = nil
    }

    private func failure(_ context: String) -> SQLiteError {
        let reason = sqlite3_errmsg(handle).map { String(cString: $0) } ?? "SQLite error"
        return SQLiteError(code: sqlite3_errcode(handle), message: reason, statement: context)
    }

    /// True between BEGIN and COMMIT/ROLLBACK.
    public var isInTransaction: Bool { sqlite3_get_autocommit(handle) == 0 }

    public func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure(sql) }
    }

    /// Runs one statement with bound values and steps it to completion.
    public func run(_ sql: String, _ params: [SQLiteValue] = []) throws {
        let statement = try prepare(sql, params)
        defer { sqlite3_finalize(statement) }
        let rc = sqlite3_step(statement)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw failure(sql) }
    }

    /// Every row, as an object from column name to value in the statement's column order.
    public func query(_ sql: String, _ params: [SQLiteValue] = []) throws -> [JSONObject] {
        let statement = try prepare(sql, params)
        defer { sqlite3_finalize(statement) }
        var rows: [JSONObject] = []
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_DONE { return rows }
            guard rc == SQLITE_ROW else { throw failure(sql) }
            rows.append(try readRow(statement, context: sql))
        }
    }

    public func first(_ sql: String, _ params: [SQLiteValue] = []) throws -> JSONObject? {
        try query(sql, params).first
    }

    public func count(_ sql: String, _ params: [SQLiteValue] = []) throws -> Int {
        Int(try first(sql, params)?["n"]?.int ?? 0)
    }

    private func prepare(_ sql: String, _ params: [SQLiteValue]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let prepared = statement else {
            throw failure(sql)
        }
        for (index, param) in params.enumerated() {
            let position = Int32(index + 1)
            let rc: Int32
            switch param {
            case .null: rc = sqlite3_bind_null(prepared, position)
            case .integer(let value): rc = sqlite3_bind_int64(prepared, position, value)
            case .real(let value): rc = sqlite3_bind_double(prepared, position, value)
            case .text(let value): rc = sqlite3_bind_text(prepared, position, value, -1, transient)
            }
            guard rc == SQLITE_OK else {
                sqlite3_finalize(prepared)
                throw failure(sql)
            }
        }
        return prepared
    }

    private func readRow(_ statement: OpaquePointer, context: String) throws -> JSONObject {
        var row = JSONObject()
        for column in 0..<sqlite3_column_count(statement) {
            let name = String(cString: sqlite3_column_name(statement, column))
            switch sqlite3_column_type(statement, column) {
            case SQLITE_INTEGER: row[name] = .int(sqlite3_column_int64(statement, column))
            case SQLITE_FLOAT: row[name] = .double(sqlite3_column_double(statement, column))
            case SQLITE_TEXT:
                if let text = sqlite3_column_text(statement, column) {
                    row[name] = .string(String(cString: text))
                } else {
                    row[name] = .string("")
                }
            case SQLITE_NULL: row[name] = .null
            default:
                // Binary data cannot be represented in the export; fail loudly rather than corrupt it.
                throw UserError("A value in column \"\(name)\" is binary data, which an export cannot carry.", detail: "Statement: \(context)")
            }
        }
        return row
    }

    /// A consistent copy of a (possibly live, WAL-mode) database through SQLite's online backup API.
    /// The copy is left as one plain file that opens read-only anywhere.
    public static func snapshot(from source: String, to target: String) throws {
        try FileManager.default.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let src = try Database(path: source, readOnly: true)
        defer { src.close() }
        var destination: OpaquePointer?
        guard sqlite3_open_v2(target, &destination, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let dst = destination else {
            if let destination { sqlite3_close(destination) }
            throw UserError("Cannot create \(target).")
        }
        do {
            guard let backup = sqlite3_backup_init(dst, "main", src.handle, "main") else {
                throw UserError("Cannot start the backup of \(source): \(String(cString: sqlite3_errmsg(dst)))")
            }
            let step = sqlite3_backup_step(backup, -1)
            let finish = sqlite3_backup_finish(backup)
            guard step == SQLITE_DONE, finish == SQLITE_OK else {
                throw UserError("The backup of \(source) did not complete (\(step)/\(finish)).")
            }
            // The copy inherits the source's WAL flag, and a WAL database cannot be opened without its side files.
            // While this write handle is still open, turn the copy into a plain database.
            guard sqlite3_exec(dst, "PRAGMA journal_mode = DELETE", nil, nil, nil) == SQLITE_OK else {
                throw UserError("Cannot finish the copy of \(source): \(String(cString: sqlite3_errmsg(dst)))")
            }
        } catch {
            sqlite3_close_v2(dst)
            throw error
        }
        sqlite3_close_v2(dst)
        // Nothing holds the copy any more, so whatever the WAL mode left beside it can go.
        for sidecar in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: target + sidecar) {
            try? FileManager.default.removeItem(atPath: target + sidecar)
        }
    }
}

/// The columns of `table` in declaration order, or an empty list when the table is absent.
public func tableColumns(_ db: Database, _ schema: String, _ table: String) throws -> [String] {
    try db.query("PRAGMA \(quote(schema)).table_info(\(quote(table)))").compactMap { $0["name"]?.string }
}

public func tableExists(_ db: Database, _ schema: String, _ table: String) throws -> Bool {
    try db.first("SELECT 1 AS n FROM \(quote(schema)).sqlite_master WHERE type = 'table' AND name = ?", [.text(table)]) != nil
}

/// A trusted identifier (validated by the caller), quoted for SQLite.
public func quote(_ identifier: String) -> String {
    "\"\(identifier.replacingOccurrences(of: "\"", with: "\"\""))\""
}

/// A plain INSERT of one row's `kept` columns. Constraint violations surface to the caller.
public func insertRow(_ db: Database, _ schema: String, _ table: String, _ row: JSONObject, _ kept: [String]) throws {
    let sql = "INSERT INTO \(quote(schema)).\(quote(table)) (\(kept.map(quote).joined(separator: ", "))) VALUES (\(kept.map { _ in "?" }.joined(separator: ", ")))"
    try db.run(sql, kept.map { SQLiteValue(row[$0] ?? .null) })
}

/// A plain UPDATE of the columns in `changes`, for the rows where every column in `where` holds the value given.
public func updateRow(_ db: Database, _ schema: String, _ table: String, _ changes: JSONObject, _ whereClause: JSONObject) throws {
    let assignments = changes.pairs
    let conditions = whereClause.pairs
    let sql = "UPDATE \(quote(schema)).\(quote(table)) SET \(assignments.map { "\(quote($0.0)) = ?" }.joined(separator: ", ")) WHERE \(conditions.map { "\(quote($0.0)) = ?" }.joined(separator: " AND "))"
    try db.run(sql, (assignments + conditions).map { SQLiteValue($0.1) })
}

/// The columns of `row` that exist on the target, and the ones that had to be dropped.
public func intersectColumns(_ row: JSONObject, _ target: [String]) -> (kept: [String], dropped: [String]) {
    let present = Set(target)
    return (row.keys.filter { present.contains($0) }, row.keys.filter { !present.contains($0) })
}

/// Rows of `table` whose `column` is in `values`, chunked to stay under SQLite's variable limit.
public func rowsWhereIn(_ db: Database, _ schema: String, _ table: String, _ column: String, _ values: [String]) throws -> [JSONObject] {
    var rows: [JSONObject] = []
    var offset = 0
    while offset < values.count {
        let chunk = values[offset..<min(offset + 500, values.count)]
        let placeholders = chunk.map { _ in "?" }.joined(separator: ", ")
        rows += try db.query(
            "SELECT * FROM \(quote(schema)).\(quote(table)) WHERE \(quote(column)) IN (\(placeholders))",
            chunk.map { .text($0) }
        )
        offset += 500
    }
    return rows
}
