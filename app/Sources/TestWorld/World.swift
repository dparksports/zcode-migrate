// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

// The fixture builders, helpers and the "two Macs" world shared by the acceptance scenarios,
// for the engine and for the app that is built on it.
// This is the Swift twin of the harness in `test/e2e.mjs`; the two are kept in step by hand.
//
// Everything runs in a throwaway directory: two synthetic "Macs" are built from the schema
// fixtures, seeded, exported and imported. The real data directory is never read. Set KEEP=1 to
// leave the directory in place for inspection.

import Foundation
import Testing
import ZCodeMigrateCore

public let APP = "0.18.4"
public let T0: Int64 = 1_798_000_000_000
public let ALPHA_REMOTE = "git@example.com:anna/alpha.git"

// …/app/Tests/ZCodeMigrateCoreTests/Support.swift → up three levels is the package, four is the repository.
public let packageRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
public let repositoryRoot = packageRoot.deletingLastPathComponent()

public enum DDL {
    public static let index = try! String(contentsOf: repositoryRoot.appendingPathComponent("test/fixtures/schema/tasks-index.sql"), encoding: .utf8)
    public static let cli = try! String(contentsOf: repositoryRoot.appendingPathComponent("test/fixtures/schema/cli-db.sql"), encoding: .utf8)
}

// ---- Fixture builders ------------------------------------------------------------------------

public struct Seed: ExpressibleByArrayLiteral {
    public var statements: [(String, [JSONValue])] = []

    public init(arrayLiteral elements: (String, [JSONValue])...) { statements = elements }
    public init(_ statements: [(String, [JSONValue])]) { self.statements = statements }
}

public func createDatabase(_ path: String, _ ddl: String, _ seed: Seed = []) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    let db = try Database(path: path, readOnly: false)
    defer { db.close() }
    try db.exec("PRAGMA journal_mode = WAL")
    try db.exec(ddl)
    for (sql, params) in seed.statements { try db.run(sql, params.map { SQLiteValue($0) }) }
    // Leave the main file holding every row, as after a clean quit.
    try db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
}

public func insert(_ db: Database, _ table: String, _ row: JSONObject) throws {
    try insertRow(db, "main", table, row, row.keys)
}

/// A `session_input` row as ZCode writes the notice of a finished background task, under the id of a runtime command.
public func backgroundNotice(_ id: String, _ sessionID: String) -> JSONObject {
    [
        "id": .string(id), "session_id": .string(sessionID), "kind": .string("backgroundNotification"), "delivery": .string("queue"),
        "payload": .string(JSON.stringify(["text": .string("notice \(id)")])), "admitted_sequence": .int(1), "promoted_sequence": .null,
        "promoted_message_id": .null, "status": .string("promoted"), "status_reason": .null, "time_created": .int(T0), "time_updated": .int(T0),
    ]
}

/// A conversation that is this computer's own, `sess_mine`, with background notices of the given ids.
public func ownConversation(_ db: Database, _ directory: String, _ noticeIDs: [String]) throws {
    try insert(db, "session", [
        "id": .string("sess_mine"), "project_id": .string("p-mine"), "slug": .string("mine"), "directory": .string(directory),
        "title": .string("mine"), "version": .string(APP), "time_created": .int(T0), "time_updated": .int(T0),
    ])
    for id in noticeIDs { try insert(db, "session_input", backgroundNotice(id, "sess_mine")) }
}

public func initGitRepo(_ path: String, _ remote: String?) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try git(["init", "-q", path])
    if let remote { try git(["-C", path, "remote", "add", "origin", remote]) }
}

private func git(_ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = arguments
    let errors = Pipe()
    process.standardError = errors
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw UserError("git \(arguments.joined(separator: " ")) failed", detail: String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }
}

/// Names the type of an object literal, so that a message can be sent to it (`obj([…]).merging(…)`).
public func obj(_ value: JSONObject) -> JSONObject { value }

extension JSONObject {
    /// A copy with `other`'s keys set over it, in the manner of `{ ...base, ...extra }`.
    public func merging(_ other: JSONObject) -> JSONObject {
        var copy = self
        for key in other.keys { copy[key] = other[key] }
        return copy
    }
}

public struct OldPaths {
    public let alpha: String, alphaExtra: String, beta: String, removedRepo: String, defaultWorkspace: String, worktree: String
    public var all: [String] { [alpha, alphaExtra, beta, removedRepo, defaultWorkspace] }
}

public struct NewPaths {
    public let alpha: String, alphaExtra: String, betaExisting: String, beta2: String, removedRepo: String
}

/// The "old Mac": its home, its ZCode data root, and every kind of task the spec distinguishes.
public func seedOldMac(_ home: String) throws -> OldPaths {
    let user = (home as NSString).deletingLastPathComponent
    let paths = OldPaths(
        alpha: join(user, "alpha"),
        alphaExtra: join(user, "alpha-extra"),
        beta: join(user, "beta"),
        removedRepo: join(user, "removed-repo"),
        defaultWorkspace: join(home, "workspace", "default"),
        worktree: join(user, "alpha", ".worktrees", "t4")
    )
    for directory in paths.all + [paths.worktree] {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }
    try initGitRepo(paths.alpha, ALPHA_REMOTE)

    let stores = Stores(dataRoot: home)
    try createDatabase(stores.tasksIndex, DDL.index, [
        ("INSERT INTO schema_migration (id, checksum, app_version, applied_at) VALUES ('0005_projects', 'c', ?, 1)", [.string(APP)]),
        ("INSERT INTO tasks_schema_migration (id, checksum, time_applied) VALUES ('0001_adopt_task_schema', 'c', 1)", []),
        ("INSERT INTO hosts (host_id, kind, position) VALUES ('local', 'local', 0)", []),
        ("INSERT INTO hosts (host_id, kind, target_json, position) VALUES ('remote:ssh:h:22:u', 'server', '{\"host\":\"h\"}', 1)", []),
    ])
    try createDatabase(stores.cliDb, DDL.cli, [
        ("INSERT INTO schema_migration (id, checksum, app_version, time_applied) VALUES ('0001_base_session_store', 'c', ?, 1)", [.string(APP)]),
    ])

    let index = try Database(path: stores.tasksIndex, readOnly: false)
    let cli = try Database(path: stores.cliDb, readOnly: false)
    defer {
        try? index.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        try? cli.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        index.close()
        cli.close()
    }
    let now = T0 + 1000

    func project(_ id: String, _ name: String, _ position: Int64, _ host: String = "local", _ extra: JSONObject = JSONObject()) throws {
        try insert(index, "projects", obj([
            "project_id": .string(id), "host_id": .string(host), "name": .string(name), "position": .int(position),
            "created_at": .int(T0), "updated_at": .int(T0),
        ]).merging(extra))
    }
    try project("p-alpha", "alpha", 0, "local", ["name_overridden": 1])
    try project("p-beta", "beta", 1)
    try project("p-removed", "removed", 2, "local", ["deleted": 1, "deleted_at": .int(T0)])
    try project("p-remote", "remoteproj", 0, "remote:ssh:h:22:u")

    func root(_ projectID: String, _ rootPath: String, _ position: Int64, _ isPrimary: Bool) throws {
        try insert(index, "project_roots", [
            "project_id": .string(projectID), "root_path": .string(rootPath), "position": .int(position), "is_primary": .bool(isPrimary),
        ])
    }
    try root("p-alpha", paths.alpha, 0, true)
    try root("p-alpha", paths.alphaExtra, 1, false)
    try root("p-beta", paths.beta, 0, true)
    try root("p-removed", paths.removedRepo, 0, true)
    try root("p-remote", "/srv/x", 0, true)

    func task(_ id: String, _ path: String, _ extra: JSONObject = JSONObject()) throws {
        try insert(index, "tasks", obj([
            "workspace_key": .string(path), "workspace_path": .string(path), "task_id": .string(id),
            "title": .string("title of \(id)"), "mode": "build", "created_at": .int(T0), "updated_at": .int(now),
            "host_id": "local", "root_path": .string(path), "handoff_pending": 8,
        ]).merging(extra))
    }
    func meta(_ path: String, _ extra: JSONObject = JSONObject()) -> String {
        JSON.stringify(.object(obj([
            "taskId": "x", "workspacePath": .string(path), "mode": "build",
        ]).merging(extra)))
    }
    try task("sess_t1-main", paths.alpha, [
        "title": "Main task",
        "project_id": "p-alpha",
        "task_status": "completed",
        "pinned_revision": "rev-pinned-1",
        "archived_revision": "rev-archived-1",
        "meta_json": .string(meta(paths.alpha, [
            "status": "completed",
            "changeSummary": ["files": [["path": .string(join(paths.alpha, "src/a.ts"))], ["path": "/elsewhere/b.ts"]]],
        ])),
    ])
    try task("sess_t2-arch", paths.alpha, [
        "project_id": "p-alpha",
        "archived": 1,
        // Every pending intent at once; none may survive the import.
        "handoff_pending": .int(1 | 2 | 4 | 8),
    ])
    try task("sess_t3-run", paths.beta, [
        "project_id": "p-beta",
        "task_status": "running",
        "meta_json": .string(meta(paths.beta, ["status": "running", "pendingInteraction": ["kind": "confirm"]])),
    ])
    try task("sess_t4-wt", paths.worktree, [
        "project_id": "p-alpha",
        "worktree_root": .string(paths.worktree),
        "execution_directories": .string(JSON.stringify(.array([.string(paths.alphaExtra), .string("/unmapped/dir")]))),
    ])
    try task("sess_t5-def", paths.defaultWorkspace, ["project_id": nil])
    try task("sess_t6-rm", paths.removedRepo, ["project_id": "p-removed"])
    try task("sess_t7-del", paths.alpha, ["deleted": 1])
    try task("sess_t8-purge", paths.alpha)
    try task("sess_t9-rem", "/srv/x/proj", [
        "host_id": "remote:ssh:h:22:u",
        "workspace_identity": "remote:ssh:h:22:u:/srv/x",
        "project_id": "p-remote",
    ])
    try task("sess_t10-cdel", paths.alpha, ["cli_deleted": 1])
    try task("sess_t11-h0", paths.defaultWorkspace, ["project_id": nil, "handoff_pending": 0])
    try insert(index, "task_purge", ["workspace_key": .string(paths.alpha), "task_id": "sess_t8-purge", "state": "deleted"])

    try insert(index, "task_groups", ["group_id": "g-1", "title": "Focus", "color": "blue", "created_at": .int(T0), "updated_at": .int(T0)])
    for taskID in ["sess_t1-main", "sess_t7-del"] {
        try insert(index, "task_group_members", [
            "group_id": "g-1", "workspace_key": .string(paths.alpha), "workspace_path": .string(paths.alpha), "task_id": .string(taskID),
            "added_at": .int(T0), "created_at": .int(T0), "updated_at": .int(T0),
        ])
    }
    try insert(index, "task_group_admissions", ["workspace_key": .string(paths.alpha), "task_id": "sess_t1-main", "system_kind": "k", "user_organized": 1, "creation_id": "c1"])
    try insert(index, "task_group_workspace_bootstraps", ["workspace_key": .string(paths.alpha), "group_id": "g-1", "created_at": .int(T0), "updated_at": .int(T0)])
    func nodeOrder(_ nodeType: String, _ nodeKey: String, _ sortOrder: Int64) throws {
        try insert(index, "task_group_view_node_orders", [
            "node_type": .string(nodeType), "node_key": .string(nodeKey), "sort_order": .int(sortOrder), "created_at": .int(T0), "updated_at": .int(T0),
        ])
    }
    try nodeOrder("group", "g-1", 0)
    try nodeOrder("task", "sess_t1-main", 0)
    try nodeOrder("task", "sess_t7-del", 1)

    try insert(index, "automations", [
        "automation_id": "a-1",
        "title": "Daily report",
        "cron_expr": "0 9 * * *",
        "prompt": "Summarize yesterday",
        "workspace_key": .string(paths.alpha),
        "workspace_path": .string(paths.alpha),
        "project_id": "p-alpha",
        "host_id": "local",
        "additional_directories": .string(JSON.stringify(.array([.string(paths.alphaExtra)]))),
        "enabled": 1,
        "next_run_at": .int(T0 + 86_400_000),
        "run_count": 5,
        "scheduled_run_count": 5,
        "last_error": "old failure",
        "created_at": .int(T0),
        "updated_at": .int(now),
    ])

    func session(_ id: String, _ directory: String, _ extra: JSONObject = JSONObject()) throws {
        try insert(cli, "session", obj([
            "id": .string(id), "project_id": .string(projectIdFromDirectory(directory)), "slug": .string(id),
            "directory": .string(directory), "path": .string(directory), "title": .string("title of \(id)"), "version": .string(APP),
            "time_created": .int(T0), "time_updated": .int(now),
        ]).merging(extra))
    }
    func message(_ id: String, _ sessionID: String, _ sequence: Int64) throws {
        try insert(cli, "message", [
            "id": .string(id), "session_id": .string(sessionID), "time_created": .int(T0), "time_updated": .int(T0),
            "data": .string(JSON.stringify(["role": "user", "id": .string(id)])), "sequence": .int(sequence),
        ])
    }
    func part(_ id: String, _ messageID: String, _ sessionID: String, _ sequence: Int64) throws {
        try insert(cli, "part", [
            "id": .string(id), "message_id": .string(messageID), "session_id": .string(sessionID), "time_created": .int(T0), "time_updated": .int(T0),
            "data": .string(JSON.stringify(["type": "text", "text": .string(id)])), "sequence": .int(sequence),
        ])
    }

    try session("sess_t1-main", paths.alpha)
    try session("sess_subagent_x", paths.alpha, ["parent_id": "sess_t1-main", "task_type": "subagent_child"])
    try session("sess_t2-arch", paths.alpha)
    try session("sess_t3-run", paths.beta)
    try session("sess_t4-wt", paths.worktree, [
        "owner_project_path": .string(paths.alpha), "project_id": .string(projectIdFromDirectory(paths.alpha)),
    ])
    try session("sess_orphan", paths.alpha) // a CLI session the task index never adopted
    // Written out of order on purpose: order must come from `sequence`, not from physical row order.
    try message("m1", "sess_t1-main", 2)
    try message("m2", "sess_t1-main", 0)
    try message("m3", "sess_t1-main", 1)
    try part("p1", "m2", "sess_t1-main", 0)
    try part("p2", "m2", "sess_t1-main", 1)
    try message("m4", "sess_subagent_x", 0)
    try part("p3", "m4", "sess_subagent_x", 0)
    try message("m5", "sess_t2-arch", 0)
    try message("m6", "sess_t3-run", 0)
    try message("m7", "sess_t4-wt", 0)
    try message("m8", "sess_orphan", 0)
    try insert(cli, "todo", ["session_id": "sess_t1-main", "content": "first", "status": "completed", "priority": "high", "position": 0, "time_created": .int(T0), "time_updated": .int(T0)])
    try insert(cli, "todo", ["session_id": "sess_t1-main", "content": "second", "status": "in_progress", "priority": "medium", "position": 1, "time_created": .int(T0), "time_updated": .int(T0)])
    try insert(cli, "session_entry", ["id": "e1", "session_id": "sess_t1-main", "type": "v4/command_fact", "time_created": .int(T0), "time_updated": .int(T0), "data": "{\"ok\":true}"])
    try insert(cli, "session_input", [
        "id": "i1",
        "session_id": "sess_t1-main",
        "kind": "prompt",
        "delivery": "startNow",
        "payload": "{\"text\":\"hi\"}",
        "admitted_sequence": 0,
        "promoted_message_id": "m2",
        "status": "promoted",
        "time_created": .int(T0),
        "time_updated": .int(T0),
    ])
    try insert(cli, "tool_usage", [
        "id": "u1",
        "session_id": "sess_t1-main",
        "tool_call_id": "c1",
        "tool_name": "bash",
        "status": "completed",
        "started_at": .int(T0),
        "completed_at": .int(T0),
        "output_bytes": 0,
        "stdout_bytes": 0,
        "stderr_bytes": 0,
        "truncated": 0,
        "retry_count": 0,
        "retryable": 0,
        "cancelled_by_user": 0,
    ])

    let snapshotDirectory = join(stores.sessionsDir, workspaceHash(paths.alpha, nil))
    try FileManager.default.createDirectory(atPath: snapshotDirectory, withIntermediateDirectories: true)
    try "{\"meta\":{\"taskId\":\"sess_t1-main\"}}\n".write(toFile: join(snapshotDirectory, "sess_t1-main.json"), atomically: true, encoding: .utf8)
    try "{\"deleted\":true}\n".write(toFile: join(snapshotDirectory, "sess_t1-main.deleted.json"), atomically: true, encoding: .utf8)
    return paths
}

/// The "new Mac": ZCode has run once. `alpha` is already a project here with the
/// same git remote, and the name `beta` is already taken by another folder.
public func seedNewMac(_ home: String, beta2: Bool = true) throws -> NewPaths {
    let user = (home as NSString).deletingLastPathComponent
    let paths = NewPaths(
        alpha: join(user, "alpha"),
        alphaExtra: join(user, "alpha-extra"),
        betaExisting: join(user, "beta-existing"),
        beta2: join(user, "beta2"),
        removedRepo: join(user, "removed-repo")
    )
    try FileManager.default.createDirectory(atPath: join(home, "workspace", "default"), withIntermediateDirectories: true)
    try initGitRepo(paths.alpha, ALPHA_REMOTE)
    for directory in [paths.alphaExtra, paths.betaExisting, paths.removedRepo] {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }
    if beta2 { try FileManager.default.createDirectory(atPath: paths.beta2, withIntermediateDirectories: true) }

    let stores = Stores(dataRoot: home)
    try createDatabase(stores.tasksIndex, DDL.index, [
        ("INSERT INTO schema_migration (id, checksum, app_version, applied_at) VALUES ('0005_projects', 'c', ?, 1)", [.string(APP)]),
    ])
    try createDatabase(stores.cliDb, DDL.cli, [
        ("INSERT INTO schema_migration (id, checksum, app_version, time_applied) VALUES ('0001_base_session_store', 'c', ?, 1)", [.string(APP)]),
    ])
    let db = try Database(path: stores.tasksIndex, readOnly: false)
    defer {
        try? db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        db.close()
    }
    try insert(db, "hosts", ["host_id": "local", "kind": "local", "position": 0])
    try insert(db, "projects", ["project_id": "p-alpha-local", "host_id": "local", "name": "alpha", "position": 0, "created_at": .int(T0), "updated_at": .int(T0)])
    try insert(db, "project_roots", ["project_id": "p-alpha-local", "root_path": .string(paths.alpha), "position": 0, "is_primary": 1])
    try insert(db, "projects", ["project_id": "p-beta-local", "host_id": "local", "name": "beta", "position": 1, "created_at": .int(T0), "updated_at": .int(T0)])
    try insert(db, "project_roots", ["project_id": "p-beta-local", "root_path": .string(paths.betaExisting), "position": 0, "is_primary": 1])
    // The user permanently deleted this task here before importing.
    try insert(db, "task_purge", ["workspace_key": .string(paths.alpha), "task_id": "sess_t2-arch", "state": "deleted"])
    return paths
}

// ---- Helpers ---------------------------------------------------------------------------------

public func hashOf(_ text: String) -> String { sha256Hex(Data(text.utf8)) }

public func fileHash(_ path: String) throws -> String { try sha256Hex(Data(contentsOf: URL(fileURLWithPath: path))) }

/// Every row of every table, as sorted JSON, so two databases can be compared for exact equality.
public func dump(_ path: String) throws -> [String: [String]] {
    let db = try Database(path: path)
    defer { db.close() }
    var out: [String: [String]] = [:]
    for table in try db.query("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name") {
        let name = table["name"]?.string ?? ""
        out[name] = try db.query("SELECT * FROM \(quote(name))").map { JSON.stringify(.object($0)) }.sorted()
    }
    return out
}

public func rows(_ path: String, _ table: String, _ clause: String = "", _ params: [String] = []) throws -> [JSONObject] {
    let db = try Database(path: path)
    defer { db.close() }
    return try db.query("SELECT * FROM \(table) \(clause)", params.map { .text($0) })
}

public func copyTree(_ from: String, _ to: String) throws {
    try FileManager.default.copyItem(atPath: from, toPath: to)
}

/// Rewrites one file of an exported folder and re-hashes it, as a deliberately doctored export would be.
public func doctor(_ archiveDirectory: String, _ relPath: String, _ transform: (JSONValue) -> JSONValue) throws {
    let path = join(archiveDirectory, relPath)
    let original = try JSON.parse(Data(contentsOf: URL(fileURLWithPath: path)))
    let bytes = Data(JSON.stringify(transform(original)).utf8)
    try bytes.write(to: URL(fileURLWithPath: path))
    let manifestPath = join(archiveDirectory, "manifest.json")
    let manifest = try JSON.parse(Data(contentsOf: URL(fileURLWithPath: manifestPath)))
    var files = manifest["files"].object ?? JSONObject()
    if files[relPath] != nil { files[relPath] = ["sha256": .string(sha256Hex(bytes)), "bytes": .int(Int64(bytes.count))] }
    var updated = manifest
    updated["files"] = .object(files)
    try JSON.stringify(updated, pretty: true).write(toFile: manifestPath, atomically: true, encoding: .utf8)
}

/// Asserts that `body` throws an error whose message (or detail) matches the regular expression `pattern`.
public func rejects(_ pattern: String, sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws -> some Any) {
    var caught: Error?
    do {
        _ = try body()
    } catch {
        caught = error
    }
    let text = caught.map { error -> String in
        if let error = error as? UserError { return "\(error.message)\n\(error.detail ?? "")" }
        return (error as NSError).localizedDescription
    } ?? "(no error)"
    let matches = text.range(of: pattern, options: .regularExpression) != nil
    #expect(caught != nil && matches, "expected a rejection matching /\(pattern)/, got: \(text)", sourceLocation: sourceLocation)
}

public func matches(_ text: String, _ pattern: String) -> Bool {
    text.range(of: pattern, options: .regularExpression) != nil
}

// ---- World ------------------------------------------------------------------------------------

/// Everything the scenarios share. The scenarios run one after another (the suite is serialized)
/// and each one that needs the new Mac rebuilds it first.
public final class World {
    public static let shared: World = try! World()

    public let root: String
    public let oldHome: String
    public let newHome: String
    public let oldPaths: OldPaths
    public let oldStores: Stores
    public let sourceMain: JSONObject
    // Both exports are taken while the old Mac is still intact, exactly as a user would.
    public let archive: ExportResult
    public let metadataOnlyArchive: ExportResult
    public private(set) var newPaths: NewPaths!
    public private(set) var newStores: Stores!

    private init() throws {
        // A short suffix, as mkdtemp would use: IMP03 tells two project ids apart by the end of this path,
        // and a project id keeps only the first 80 characters of the slug of a path.
        root = join(FileManager.default.temporaryDirectory.path, "zcode-migrate-test-\(UUID().uuidString.prefix(6))")
        oldHome = join(root, "old-mac", ".zcode")
        newHome = join(root, "new-mac", ".zcode")
        oldPaths = try seedOldMac(oldHome)
        oldStores = Stores(dataRoot: oldHome)
        sourceMain = try rows(oldStores.tasksIndex, "tasks", "WHERE task_id = ?", ["sess_t1-main"])[0]
        archive = try runExport(ExportOptions(zcodeHome: oldHome, out: URL(fileURLWithPath: join(root, "export")), includeAutomations: true))
        metadataOnlyArchive = try runExport(ExportOptions(zcodeHome: oldHome, out: URL(fileURLWithPath: join(root, "export-metadata")), metadataOnly: true))
        if ProcessInfo.processInfo.environment["KEEP"] == nil {
            cleanedUpOnExit.append(root)
            // The handler cannot capture anything, so it works from the global list.
            atexit {
                for root in cleanedUpOnExit { try? FileManager.default.removeItem(atPath: root) }
            }
        }
    }

    /// Options for importing `archive` into the current new Mac.
    public func importOptions(
        archive: URL? = nil, apply: Bool = false, allowRunning: Bool = true, allowUnresolved: Bool = false,
        allowNewerSource: Bool = false, runningMarkers: [String]? = nil, hooks: ImportHooks = ImportHooks()
    ) throws -> ImportOptions {
        // The old Mac's folders are gone by the time anything imports, as they would be on another computer.
        if newStores == nil { try freshTarget() }
        let map = [[oldPaths.beta, newPaths.beta2], [oldPaths.alphaExtra, newPaths.alphaExtra], [oldPaths.removedRepo, newPaths.removedRepo]]
            .map { "\($0[0])=\($0[1])" }
        return ImportOptions(
            archive: archive ?? self.archive.outDir, zcodeHome: newHome, map: map, apply: apply, allowRunning: allowRunning,
            allowUnresolved: allowUnresolved, allowNewerSource: allowNewerSource, runningMarkers: runningMarkers, hooks: hooks
        )
    }

    /// Rebuilds the new Mac from scratch. The old Mac's folders are gone by then, as they would be on another computer.
    public func freshTarget(beta2: Bool = true) throws {
        for directory in oldPaths.all { try? FileManager.default.removeItem(atPath: directory) }
        try? FileManager.default.removeItem(atPath: (newHome as NSString).deletingLastPathComponent)
        newPaths = try seedNewMac(newHome, beta2: beta2)
        newStores = Stores(dataRoot: newHome)
    }

    /// A fresh new Mac with the export fully imported into it.
    @discardableResult
    public func importedTarget() throws -> ImportResult {
        try freshTarget()
        return try runImport(importOptions(apply: true))
    }

    public func taskIn(_ table: String, _ id: String) throws -> JSONObject? {
        try rows(newStores.tasksIndex, table, "WHERE \(table == "tasks" ? "task_id" : "project_id") = ?", [id]).first
    }

    public func openArchive() throws -> Archive { try ZCodeMigrateCore.openArchive(at: archive.outDir) }
}

private var cleanedUpOnExit: [String] = []
