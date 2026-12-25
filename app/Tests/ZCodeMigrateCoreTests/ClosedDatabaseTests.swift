// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Foundation
import Testing
import ZCodeMigrateCore
import TestWorld

@Suite("Reading a database that ZCode is not using")
struct ClosedDatabaseTests {
    private func makeDatabase() throws -> String {
        let path = join(NSTemporaryDirectory(), "zcode-closed-\(UUID().uuidString.prefix(6))", "db.sqlite")
        try createDatabase(path, "CREATE TABLE t (x)")
        let db = try Database(path: path, readOnly: false)
        try db.run("INSERT INTO t VALUES (1)")
        try db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        db.close()
        return path
    }

    @Test("a WAL database with no side files beside it is read, and nothing is created beside it")
    func closedOwner() throws {
        let path = try makeDatabase()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let folder = (path as NSString).deletingLastPathComponent
        // What ZCode's own SQLite leaves when it quits: one file, no -wal and no -shm.
        for sidecar in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + sidecar) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == ["db.sqlite"])

        let db = try Database(path: path)
        #expect(try db.count("SELECT count(*) AS n FROM t") == 1)
        db.close()
        // Reading it changed nothing on disk.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == ["db.sqlite"])
        #expect((try Data(contentsOf: URL(fileURLWithPath: path)))[18] == 2, "still a WAL database")
    }

    @Test("a read-only connection still refuses to write")
    func stillReadOnly() throws {
        let path = try makeDatabase()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        for sidecar in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + sidecar) }
        let db = try Database(path: path)
        defer { db.close() }
        #expect(throws: (any Error).self) { try db.run("INSERT INTO t VALUES (2)") }
    }

    @Test("a file that is not a database is reported as that, not as missing")
    func notADatabase() throws {
        let path = join(NSTemporaryDirectory(), "zcode-closed-\(UUID().uuidString.prefix(6)).sqlite")
        try Data("hello".utf8).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        let db = try Database(path: path)
        defer { db.close() }
        #expect(throws: (any Error).self) { try db.count("SELECT count(*) FROM sqlite_master") }
    }
}
