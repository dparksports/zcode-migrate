// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Foundation

public struct ExportOptions {
    public var zcodeHome: String
    public var out: URL
    public var metadataOnly = false
    public var includeAutomations = false
    public var force = false
    /// Receives short status lines while the export runs, for a progress display.
    public var progress: (@Sendable (String) -> Void)?

    public init(zcodeHome: String, out: URL, metadataOnly: Bool = false, includeAutomations: Bool = false, force: Bool = false, progress: (@Sendable (String) -> Void)? = nil) {
        self.zcodeHome = zcodeHome
        self.out = out
        self.metadataOnly = metadataOnly
        self.includeAutomations = includeAutomations
        self.force = force
        self.progress = progress
    }
}

public struct ExportResult {
    public let outDir: URL
    public let manifest: JSONObject
}

/// Group tables whose rows are scoped to exported tasks: table, scoping column, value source.
private let GROUP_SCOPES: [(table: String, column: String, source: String)] = [
    ("task_group_members", "task_id", "taskIds"),
    ("task_group_admissions", "task_id", "taskIds"),
    ("task_group_workspace_bootstraps", "workspace_key", "workspaceKeys"),
    ("task_group_view_node_orders", "node_key", "nodeKeys"),
]

/// Copies projects, tasks and their conversations out of a ZCode data root, reading only.
/// Both databases are snapshotted first, so ZCode may stay open while this runs.
public func runExport(_ options: ExportOptions) throws -> ExportResult {
    let stores = Stores(dataRoot: resolvePath(options.zcodeHome))
    for path in [stores.tasksIndex, stores.cliDb] where !isFile(path) {
        throw UserError("ZCode database not found: \(path)")
    }
    // One transfer file can stand for the whole export: it is made beside the file, then packed into it.
    let asOneFile = isTransferFile(options.out)
    if asOneFile {
        try assertOutputFile(options.out, force: options.force)
    } else {
        try assertOutputDir(options.out, force: options.force)
    }

    let staging = makeTemporaryDirectory("zcode-export-")
    defer { try? FileManager.default.removeItem(at: staging) }
    let indexSnapshot = join(staging.path, "tasks-index.sqlite")
    let cliSnapshot = join(staging.path, "db.sqlite")
    try Database.snapshot(from: stores.tasksIndex, to: indexSnapshot)
    try Database.snapshot(from: stores.cliDb, to: cliSnapshot)
    let index = try Database(path: indexSnapshot)
    let cli = try Database(path: cliSnapshot)
    defer { index.close(); cli.close() }
    let folder = asOneFile ? URL(fileURLWithPath: join(staging.path, "export")) : options.out
    let result = try buildArchive(index: index, cli: cli, stores: stores, outDir: folder, options: options)
    if asOneFile {
        // The folder the file goes into may not exist yet, as it would not for a folder the tool writes itself.
        try FileManager.default.createDirectory(at: options.out.deletingLastPathComponent(), withIntermediateDirectories: true)
        try TransferFile.write(directory: folder, to: options.out)
    }
    return ExportResult(outDir: options.out, manifest: result.manifest)
}

/// Whether a destination names a transfer file: the whole export as one file, which the apps open.
public func isTransferFile(_ destination: URL) -> Bool {
    destination.path.lowercased().hasSuffix(".\(TransferFile.fileExtension)")
}

private func assertOutputFile(_ file: URL, force: Bool) throws {
    guard !force, isFile(file.path) else { return }
    throw UserError("Output file exists: \(file.path)", detail: "Pass --force to overwrite it.")
}

private func makeTemporaryDirectory(_ prefix: String) -> URL {
    let url = URL(fileURLWithPath: join(NSTemporaryDirectory(), "\(prefix)\(randomUUID())", "x")).deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func assertOutputDir(_ outDir: URL, force: Bool) throws {
    let path = outDir.path
    if isFile(path) { throw UserError("Output path exists and is not a directory: \(path)") }
    let existing = isDirectory(path) ? try FileManager.default.contentsOfDirectory(atPath: path) : []
    if !existing.isEmpty && !force {
        throw UserError("Output directory is not empty: \(path)", detail: "Pass --force to write into it anyway.")
    }
}

private func buildArchive(index: Database, cli: Database, stores: Stores, outDir: URL, options: ExportOptions) throws -> ExportResult {
    var warnings: [String] = []
    var counts: JSONObject = ["projects": .int(0), "roots": .int(0), "tasks": .int(0), "sessions": .int(0), "message": .int(0), "part": .int(0), "snapshots": .int(0), "automations": .int(0)]
    let writer = ArchiveWriter(root: outDir)

    // ---- Projects and their folders --------------------------------------------------------
    let projects = try index.query("SELECT * FROM projects WHERE host_id = 'local' AND deleted = 0 ORDER BY position, created_at, project_id")
    let projectIDs = Set(projects.compactMap { $0["project_id"]?.string })
    let roots = try index.query("SELECT * FROM project_roots ORDER BY project_id, position").filter { projectIDs.contains($0["project_id"]?.string ?? "") }

    var rootInfo = JSONObject()
    var rootPaths: [String] = []
    for rootPath in roots.compactMap({ $0["root_path"]?.string }) where !rootPaths.contains(rootPath) {
        rootPaths.append(rootPath)
        rootInfo[rootPath] = .object(try describeRoot(rootPath))
    }
    counts["projects"] = .int(Int64(projects.count))
    counts["roots"] = .int(Int64(roots.count))

    // ---- Tasks -----------------------------------------------------------------------------
    let purgedTaskIDs = Set(try tableExists(index, "main", "task_purge") ? index.query("SELECT task_id FROM task_purge").compactMap { $0["task_id"]?.string } : [])
    var tasks = try index.query(
        """
        SELECT * FROM tasks
        WHERE deleted = 0
          AND COALESCE(host_id, '') IN ('', 'local')
          AND COALESCE(cli_deleted, 0) = 0
          AND COALESCE(workspace_identity, '') NOT LIKE 'remote:%'
        ORDER BY created_at, task_id
        """
    ).filter { task in
        guard let taskID = task["task_id"]?.string else { return false }
        if purgedTaskIDs.contains(taskID) { return false }
        _ = try assertTaskID(.string(taskID), "tasks table")
        return true
    }

    var detached = 0
    var wasRunning = 0
    for position in tasks.indices {
        if let projectID = tasks[position]["project_id"]?.string, !projectIDs.contains(projectID) {
            // Its project was removed from the sidebar or belongs to a remote host; the task stays reachable as uncategorized.
            tasks[position]["project_id"] = .null
            detached += 1
        }
        if tasks[position]["task_status"]?.string == RUNNING {
            tasks[position]["task_status"] = .null
            tasks[position]["meta_json"] = .string(withoutRunningStatus(tasks[position]["meta_json"] ?? .null))
            wasRunning += 1
        }
    }
    if detached > 0 { warnings.append("\(detached) task(s) belonged to removed or remote projects and are exported as uncategorized.") }
    if wasRunning > 0 { warnings.append("\(wasRunning) task(s) were running at export time and are exported as idle.") }
    counts["tasks"] = .int(Int64(tasks.count))

    // ---- Groups ----------------------------------------------------------------------------
    let taskIDs = tasks.compactMap { $0["task_id"]?.string }
    var nodeKeys = taskIDs
    var groups = JSONObject()
    let taskGroups = try index.query("SELECT * FROM task_groups ORDER BY created_at, group_id")
    groups["task_groups"] = .array(taskGroups.map { .object($0) })
    for group in taskGroups {
        if let id = group["group_id"]?.string, !nodeKeys.contains(id) { nodeKeys.append(id) }
    }
    var workspaceKeys: [String] = []
    for task in tasks { if let key = task["workspace_key"]?.string, !workspaceKeys.contains(key) { workspaceKeys.append(key) } }
    let scope: [String: [String]] = ["taskIds": taskIDs, "workspaceKeys": workspaceKeys, "nodeKeys": nodeKeys]
    for (table, column, source) in GROUP_SCOPES {
        groups[table] = .array(try tableExists(index, "main", table) ? rowsWhereIn(index, "main", table, column, scope[source] ?? []).map { .object($0) } : [])
    }

    // ---- Session trees ---------------------------------------------------------------------
    let transcriptTables = try TRANSCRIPT_TABLES.filter { try tableExists(cli, "main", $0.table) }
    var leftBehindTotals = JSONObject()
    if !options.metadataOnly {
        for (position, task) in tasks.enumerated() {
            options.progress?("Reading conversations: task \(position + 1) of \(tasks.count)")
            guard let taskID = task["task_id"]?.string, let file = try readSessionTree(cli, taskID, transcriptTables) else { continue }
            counts["sessions"] = .int((counts["sessions"]?.int ?? 0) + Int64(file["session"]?.array?.count ?? 0))
            counts["message"] = .int((counts["message"]?.int ?? 0) + Int64(file["message"]?.array?.count ?? 0))
            counts["part"] = .int((counts["part"]?.int ?? 0) + Int64(file["part"]?.array?.count ?? 0))
            for (table, n) in file["leftBehind"]?.object?.pairs ?? [] {
                leftBehindTotals[table] = .int((leftBehindTotals[table]?.int ?? 0) + (n.int ?? 0))
            }
            try writer.writeJson("sessions/\(taskID).json", .object(file), compact: true)
        }
    }
    if !leftBehindTotals.isEmpty {
        let listing = leftBehindTotals.pairs.map { "\($0.0)=\($0.1.int ?? 0)" }.joined(separator: ", ")
        warnings.append("Not carried by this prototype: \(listing) rows of workflow journals and usage records.")
    }
    if !options.metadataOnly, try tableExists(cli, "main", "session") {
        let adopted = try cli.count(
            """
            SELECT count(*) AS n FROM session
            WHERE (parent_id IS NULL OR parent_id = '')
              AND COALESCE(workspace_id, '') = ''
              AND id NOT IN (SELECT value FROM json_each(?))
            """,
            [.text(JSON.stringify(.array(taskIDs.map { .string($0) })))]
        )
        if adopted > 0 { warnings.append("\(adopted) CLI session(s) have no task row and were not exported.") }
    }

    // ---- Imported-from-Claude snapshot files (conversation backups: not part of a metadata-only export) ----
    if !options.metadataOnly {
        for task in tasks {
            for found in try findSnapshots(stores.sessionsDir, task) {
                try writer.copy("snapshots/\(found.hash)/\(found.name)", from: URL(fileURLWithPath: found.path))
                counts["snapshots"] = .int((counts["snapshots"]?.int ?? 0) + 1)
            }
        }
    }

    // ---- Automations (opt-in) --------------------------------------------------------------
    var automations: [JSONObject] = []
    if options.includeAutomations, try tableExists(index, "main", "automations") {
        let available = Set(try tableColumns(index, "main", "automations"))
        // A local workspace_key is its path: automations bind to a project root or to a task's workspace.
        var keys = workspaceKeys
        for rootPath in rootPaths where !keys.contains(rootPath) { keys.append(rootPath) }
        automations = try index.query(
            "SELECT * FROM automations WHERE COALESCE(host_id, '') IN ('', 'local') AND workspace_key IN (SELECT value FROM json_each(?))",
            [.text(JSON.stringify(.array(keys.map { .string($0) })))]
        ).map { row in
            var definition = JSONObject()
            for column in AUTOMATION_DEFINITION_COLUMNS where available.contains(column) && row.keys.contains(column) {
                definition[column] = row[column]
            }
            return definition
        }
        if !automations.isEmpty { try writer.writeJson("automations.json", ["automations": .array(automations.map { .object($0) })]) }
    }
    counts["automations"] = .int(Int64(automations.count))

    // ---- Index files and manifest ----------------------------------------------------------
    try writer.writeJson("projects.json", ["projects": .array(projects.map { .object($0) }), "project_roots": .array(roots.map { .object($0) }), "roots": .object(rootInfo), "groups": .object(groups)])
    try writer.writeJson("tasks.json", ["tasks": .array(tasks.map { .object($0) })])
    let manifest = try writer.finish([
        "createdAt": .string(isoNow()),
        "appVersion": (try detectAppVersion(cli, "main")).map { .string($0) } ?? .null,
        "platform": "darwin",
        "dataRoot": .string(stores.dataRoot),
        "schema": .object([
            "tasksIndexMigrations": .array(try migrationIDs(index, "schema_migration").map { .string($0) }),
            "tasksSchemaMigrations": .array(try migrationIDs(index, "tasks_schema_migration").map { .string($0) }),
            "cliMigrations": .array(try migrationIDs(cli, "schema_migration").map { .string($0) }),
        ]),
        "options": .object(["transcripts": .bool(!options.metadataOnly), "automations": .bool(options.includeAutomations)]),
        "counts": .object(counts),
        "warnings": .array(warnings.map { .string($0) }),
    ])
    return ExportResult(outDir: outDir, manifest: manifest)
}

private func migrationIDs(_ db: Database, _ table: String) throws -> [String] {
    try tableExists(db, "main", table) ? db.query("SELECT id FROM \(quote(table)) ORDER BY id").compactMap { $0["id"]?.string } : []
}

/// Records whether a project root still exists and which git remote it has, for matching on the new machine.
private func describeRoot(_ rootPath: String) throws -> JSONObject {
    guard isDirectory(rootPath) else { return ["exists": .bool(false), "gitRemote": .null] }
    return ["exists": .bool(true), "gitRemote": gitOriginURL(at: rootPath).map { .string($0) } ?? .null]
}

private func withoutRunningStatus(_ metaJSON: JSONValue) -> String {
    guard let text = metaJSON.string, let parsed = try? JSON.parse(text), var meta = parsed.object else { return metaJSON.string ?? "null" }
    if meta["status"]?.string == RUNNING { meta.remove("status") }
    return JSON.stringify(.object(meta))
}

private func readSessionTree(_ cli: Database, _ taskID: String, _ transcriptTables: [TranscriptTable]) throws -> JSONObject? {
    // The task's session plus every descendant: subagent and workflow children have no task row of their own.
    let queried = try cli.query(
        """
        WITH RECURSIVE tree(id) AS (
          SELECT id FROM session WHERE id = ?
          UNION
          SELECT session.id FROM session JOIN tree ON session.parent_id = tree.id
        )
        SELECT session.* FROM session JOIN tree ON tree.id = session.id
        """,
        [.text(taskID)]
    )
    if queried.isEmpty { return nil }
    let session = parentsFirst(queried)

    // Rows are written grouped by session, parents first, so the file reads as a conversation.
    var file: JSONObject = ["taskId": .string(taskID), "session": .array(session.map { .object($0) }), "leftBehind": .object([:])]
    let sessionIDs = session.compactMap { $0["id"]?.string }
    let rank = Dictionary(sessionIDs.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    for table in transcriptTables {
        let available = Set(try tableColumns(cli, "main", table.table))
        let order = table.order.filter { available.contains($0) }
        var rows = try rowsWhereIn(cli, "main", table.table, "session_id", sessionIDs)
        rows = stableSort(rows) { lhs, rhs in
            let left = rank[lhs["session_id"]?.string ?? ""] ?? 0
            let right = rank[rhs["session_id"]?.string ?? ""] ?? 0
            if left != right { return left < right }
            for column in order {
                let comparison = compareValues(lhs[column] ?? .null, rhs[column] ?? .null)
                if comparison != 0 { return comparison < 0 }
            }
            return false
        }
        file[table.table] = .array(rows.map { .object($0) })
    }
    var leftBehind = JSONObject()
    for (table, columns) in LEFT_BEHIND {
        guard try tableExists(cli, "main", table) else { continue }
        let n = try columns.reduce(0) { sum, column in try sum + rowsWhereIn(cli, "main", table, column, sessionIDs).count }
        if n > 0 { leftBehind[table] = .int(Int64(n)) }
    }
    file["leftBehind"] = .object(leftBehind)
    return file
}

private func findSnapshots(_ sessionsDir: String, _ task: JSONObject) throws -> [(hash: String, name: String, path: String)] {
    guard let taskID = task["task_id"]?.string else { return [] }
    let names = ["\(taskID).json", "\(taskID).deleted.json"]
    let expected = workspaceHash(task["workspace_path"]?.string ?? "", task["workspace_identity"]?.string)
    var hashes = [expected]
    // Older layouts may have hashed the workspace differently; fall back to a one-level scan.
    let siblings = (try? FileManager.default.contentsOfDirectory(atPath: sessionsDir)) ?? [String]()
    for entry in siblings where entry != expected { hashes.append(entry) }
    var found: [(hash: String, name: String, path: String)] = []
    for hash in hashes {
        for name in names {
            let path = join(sessionsDir, hash, name)
            if isFile(path) { found.append((hash, name, path)) }
        }
        if !found.isEmpty { break }
    }
    return found
}

// ---- What an export contains, for display ----------------------------------------------------------------

public struct ProjectSummary: Sendable, Equatable, Identifiable {
    public var id: String { sourceID }
    public let sourceID: String
    public let name: String
    /// The project's folders as they were on the old Mac.
    public let folders: [String]
    /// Folders that did not exist there at export time.
    public let missingFolders: [String]
    public let taskCount: Int
}

public struct ExportSummary: Sendable, Equatable {
    public let projects: [ProjectSummary]
    /// Tasks that belong to no project.
    public let uncategorizedTasks: Int
    public let totalTasks: Int
    public let sessions: Int
    public let messages: Int
    public let parts: Int
    /// Scheduled automations in the export, when they were included.
    public let automations: Int
    public let hasTranscripts: Bool
    public let appVersion: String?
    public let dataRoot: String?
    public let warnings: [String]
}

/// Reads back what an export put in its two index files, so a user with several projects can see at a glance that all are in.
public func summarizeExport(_ archive: Archive) throws -> ExportSummary {
    let projectsDocument = try archive.readJson("projects.json").object ?? [:]
    let tasks = try archive.readJson("tasks.json").object?["tasks"]?.array ?? []
    let roots = projectsDocument["project_roots"]?.array ?? []
    let rootInfo = projectsDocument["roots"]?.object ?? [:]

    let projects: [ProjectSummary] = (projectsDocument["projects"]?.array ?? []).compactMap { value in
        guard let project = value.object, let id = project["project_id"]?.string else { return nil }
        let folders = roots.compactMap { root -> String? in
            guard let root = root.object, root["project_id"]?.string == id else { return nil }
            return root["root_path"]?.string
        }
        let taskCount = tasks.filter { $0["project_id"].string == id }.count
        let missing = folders.filter { folder in
            guard let info = rootInfo[folder]?.object else { return false }
            return info["exists"]?.bool == false
        }
        return ProjectSummary(sourceID: id, name: project["name"]?.string ?? id, folders: folders, missingFolders: missing, taskCount: taskCount)
    }
    let counts = archive.manifest["counts"]?.object
    let number = { (key: String) in Int(counts?[key]?.int ?? 0) }
    let options = archive.manifest["options"]?.object
    return ExportSummary(
        projects: projects,
        uncategorizedTasks: tasks.filter { $0["project_id"].string.map { !$0.isEmpty } != true }.count,
        totalTasks: tasks.count,
        sessions: number("sessions"),
        messages: number("message"),
        parts: number("part"),
        automations: number("automations"),
        hasTranscripts: options?["transcripts"]?.bool ?? true,
        appVersion: archive.appVersion,
        dataRoot: archive.dataRoot,
        warnings: archive.warnings + (archive.manifest["warnings"]?.array ?? []).compactMap { $0.string }
    )
}
