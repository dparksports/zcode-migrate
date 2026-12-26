// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Foundation

public enum ImportStep: String, Sendable {
    case verifying, planning, backingUp, writingSessions, writingTasks, finishing
}

/// Fault injection for tests: called between write phases, inside the transaction.
public final class ImportHooks {
    public var afterSessions: (() throws -> Void)?
    public var afterTasks: (() throws -> Void)?
    public init() {}
}

public struct ImportOptions {
    public var archive: URL
    public var zcodeHome: String
    /// Folder mappings, each `OLD=NEW`.
    public var map: [String] = []
    public var apply = false
    public var allowRunning = false
    public var allowUnresolved = false
    /// Mapped paths the user chose to import as they are, even though they do not exist here.
    public var allowedUnresolved: Set<String> = []
    public var allowNewerSource = false
    public var runningMarkers: [String] = defaultRunningMarkers()
    public var hooks = ImportHooks()
    public var progress: (@Sendable (ImportStep) -> Void)?

    public init(archive: URL, zcodeHome: String, map: [String] = [], apply: Bool = false, allowRunning: Bool = false,
                allowUnresolved: Bool = false, allowedUnresolved: Set<String> = [], allowNewerSource: Bool = false,
                runningMarkers: [String]? = nil, hooks: ImportHooks = ImportHooks(), progress: (@Sendable (ImportStep) -> Void)? = nil) {
        self.archive = archive
        self.zcodeHome = zcodeHome
        self.map = map
        self.apply = apply
        self.allowRunning = allowRunning
        self.allowUnresolved = allowUnresolved
        self.allowedUnresolved = allowedUnresolved
        self.allowNewerSource = allowNewerSource
        self.runningMarkers = runningMarkers ?? defaultRunningMarkers()
        self.hooks = hooks
        self.progress = progress
    }
}

// ---- The plan --------------------------------------------------------------------------------

public struct MapEntry: Sendable, Equatable {
    public let from: String
    public let to: String
    public let reason: String?
}

public struct UnresolvedPath: Sendable, Equatable, Identifiable {
    /// What the path is needed for, for display.
    public let label: String
    public let original: String
    /// The path as it would be written, after mapping.
    public let mapped: String
    /// The task that needs the folder, when it is a task's own folder rather than a project's.
    public let taskID: String?
    public let sessionID: String?
    public var id: String { mapped }

    public init(label: String, original: String, mapped: String, taskID: String? = nil, sessionID: String? = nil) {
        self.label = label
        self.original = original
        self.mapped = mapped
        self.taskID = taskID
        self.sessionID = sessionID
    }
}

public struct ProjectPlan: Sendable, Identifiable {
    public enum Action: String, Sendable { case merge, create, repoint }
    public var id: String { sourceID }
    public let sourceID: String
    public let action: Action
    public let name: String
    public let renamed: Bool
    /// The project's id on this Mac.
    public let targetID: String
    public let source: JSONObject
    /// The project's folders after mapping, whether it is created or merged.
    public let roots: [String]
    /// Root rows written for a project that is created.
    public let rootRows: [JSONObject]
    /// Root rows added to a project that already exists here.
    public let addRoots: [JSONObject]
    /// For a project an earlier import left without a folder: each of its folders that is found now, and where it is.
    public var moves: [RootMove] = []
}

/// A project folder that is found now, and where the project had it before.
public struct RootMove: Sendable, Equatable {
    public let from: String
    public let to: String
}

public struct Placement: Sendable {
    public let workspacePath: String
    public let identity: String?
    public let key: String
    public let demote: Bool
    public let repoPath: String?
}

public struct TableRows: Sendable {
    public let table: String
    public let kept: [String]
    public let rows: [JSONObject]
}

public struct SessionPlan: Sendable, Identifiable {
    public enum Action: String, Sendable { case insert, skip, repoint }
    public var id: String
    public let action: Action
    /// "exists", "purged" or "parent purged" for a skipped session.
    public let reason: String?
    public let row: JSONObject
    public let kept: [String]
    public var tables: [TableRows]
    /// For a conversation already here that is pointed at its folder: the columns that change.
    public var changes: JSONObject = [:]
}

public struct TaskPlan: Sendable, Identifiable {
    public enum Action: String, Sendable { case insert, skip, repoint }
    public var id: String { taskID }
    public let taskID: String
    public let action: Action
    /// "exists" or "purged" for a skipped task.
    public let reason: String?
    public let title: String
    public let row: JSONObject
    public let kept: [String]
    public let sessions: [SessionPlan]
    /// For a task already here that is pointed at its folder: the columns that change, and `sessions` holds those of
    /// its conversations that change too.
    public var changes: JSONObject = [:]
}

public struct GroupPlan: Sendable {
    public let table: String
    public let kept: [String]
    public let rows: [JSONObject]
}

/// A group row names its task by the task's workspace key: when the task is pointed at a new folder, these are the
/// columns of that row that change.
public struct GroupMove: Sendable {
    public let table: String
    public let taskID: String
    public let from: String
    public let changes: JSONObject
}

public struct AutomationPlan: Sendable, Identifiable {
    public enum Action: String, Sendable { case insert, skip }
    public var id: String { row["automation_id"]?.string ?? "" }
    public let action: Action
    public let reason: String?
    public let row: JSONObject
    public let kept: [String]
}

public struct ImportCounts: Sendable, Equatable {
    public var projectsCreated = 0
    public var projectsMerged = 0
    public var tasksImported = 0
    public var tasksExisting = 0
    public var tasksPurged = 0
    public var sessionsImported = 0
    public var sessionsExisting = 0
    public var messages = 0
    public var parts = 0
    public var inputsWithNewIds = 0
    public var projectsRepointed = 0
    public var tasksRepointed = 0
    public var sessionsRepointed = 0
    public var groupRows = 0
    public var automations = 0
    public var snapshots = 0
}

/// Everything an import would do, decided before anything is written.
public struct ImportPlan: Sendable {
    public let maps: [MapEntry]
    public let projects: [ProjectPlan]
    public let tasks: [TaskPlan]
    /// Every session to write, parents first.
    public let sessions: [SessionPlan]
    public let placements: [String: Placement]
    public let presentTaskIDs: Set<String>
    public let groups: [GroupPlan]
    public let groupMoves: [GroupMove]
    public let automations: [AutomationPlan]
    /// Rows an --apply would write. Zero means there is nothing to back up for.
    public let writes: Int
    public let unresolved: [UnresolvedPath]
    public let blocked: Bool
    public let passthroughColumns: [String]
    public let droppedColumns: [String: [String]]
    public let warnings: [String]
    public let sourceVersion: String?
    public let targetVersion: String?
    public var counts: ImportCounts
}

public struct ImportResult {
    public let applied: Bool
    /// An --apply that found nothing to write: no backup taken, no transaction opened.
    public let noop: Bool
    public var plan: ImportPlan
    public let archive: Archive
    public let stores: Stores
    public let backupDir: String?
}

// ---- Entry point -----------------------------------------------------------------------------

/// Merges an export into a ZCode data root. Without `apply` it only plans, and reads nothing
/// but. With `apply` the whole import is one transaction over both databases: it commits
/// completely or not at all.
public func runImport(_ options: ImportOptions) throws -> ImportResult {
    options.progress?(.verifying)
    let archive = try openArchive(at: options.archive)
    let stores = Stores(dataRoot: resolvePath(options.zcodeHome))
    for path in [stores.tasksIndex, stores.cliDb] where !isFile(path) {
        throw UserError("ZCode database not found: \(path)", detail: "Start ZCode once on this computer so it creates its databases, then import.")
    }
    if options.apply, !options.allowRunning, try isAppRunning(options.runningMarkers) {
        throw UserError("ZCode appears to be running.", detail: "Quit ZCode before importing: the importer must be the only writer. Or pass --allow-running.")
    }

    // One connection over both databases: the whole import commits or rolls back together.
    let db = try Database(path: stores.tasksIndex, readOnly: !options.apply)
    defer { db.close() }
    // For reading, the second database gets the same treatment as the first.
    try db.run("ATTACH DATABASE ? AS cli", [.text(options.apply ? stores.cliDb : try Database.nameForReading(stores.cliDb))])
    options.progress?(.planning)
    let plan = try buildPlan(db: db, archive: archive, stores: stores, options: options)
    if !options.apply || plan.blocked {
        return ImportResult(applied: false, noop: false, plan: plan, archive: archive, stores: stores, backupDir: nil)
    }
    if plan.writes == 0 {
        return ImportResult(applied: true, noop: true, plan: plan, archive: archive, stores: stores, backupDir: nil)
    }

    options.progress?(.backingUp)
    let backupDir = try backupTargets(stores, archive)
    try applyPlan(db: db, plan: plan, hooks: options.hooks, progress: options.progress)
    options.progress?(.finishing)
    var finished = plan
    finished.counts.snapshots = try publishSnapshots(archive: archive, stores: stores, plan: plan)
    let result = ImportResult(applied: true, noop: false, plan: finished, archive: archive, stores: stores, backupDir: backupDir)
    let report = JSON.stringify(.object(summarize(result)), pretty: true) + "\n"
    try Data(report.utf8).write(to: URL(fileURLWithPath: join(backupDir, "import-report.json")))
    return result
}

// ---- Planning --------------------------------------------------------------------------------

private struct TargetProject {
    let row: JSONObject
    let primary: String?
    let roots: [String]
}

private func buildPlan(db: Database, archive: Archive, stores: Stores, options: ImportOptions) throws -> ImportPlan {
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    var warnings = archive.warnings
    var unresolved: [UnresolvedPath] = []
    var passthroughColumns = Set<String>()
    var droppedColumns: [String: [String]] = [:]
    var counts = ImportCounts()

    // ---- Archive contents -------------------------------------------------------------------
    let projectsDocument = try archive.readJson("projects.json").object ?? [:]
    let tasks = try archive.readJson("tasks.json").object?["tasks"]?.array ?? []
    for task in tasks { _ = try assertTaskID(task["task_id"], "tasks.json") }
    var sessionFiles: [String: JSONObject] = [:]
    for relPath in archive.listFiles("sessions/") {
        let taskID = relPath.split(separator: "/").last.map { String($0.dropLast(".json".count)) } ?? ""
        _ = try assertTaskID(.string(taskID), "export sessions/")
        if let file = try archive.readJson(relPath).object { sessionFiles[taskID] = file }
    }
    let automations = archive.listFiles("automations.json").isEmpty ? [] : (try archive.readJson("automations.json").object?["automations"]?.array ?? []).compactMap { $0.object }
    let groups = projectsDocument["groups"]?.object ?? [:]

    // ---- Target schema and version ----------------------------------------------------------
    let columns = try checkTargetSchema(db: db, hasTranscripts: !sessionFiles.isEmpty, hasAutomations: !automations.isEmpty)
    let sourceVersion = archive.appVersion
    let targetVersion = try detectAppVersion(db, "cli")
    if !options.allowNewerSource, compareVersions(sourceVersion, targetVersion) > 0 {
        throw UserError("The export was made with ZCode \(sourceVersion ?? "?"), which is newer than ZCode \(targetVersion ?? "?") on this computer.", detail: "Upgrade ZCode on this computer first. --allow-newer-source imports anyway, in a direction that is not supported.")
    }

    // ---- Path maps: explicit, data root, then git-remote matching ---------------------------
    var maps: [MapEntry] = try options.map.map(parseMapOption)
    if let oldDataRoot = archive.dataRoot, resolvePath(oldDataRoot) != stores.dataRoot {
        maps.append(MapEntry(from: resolvePath(oldDataRoot), to: stores.dataRoot, reason: "data root"))
    }
    var mapper = PathMapper(maps.map { PathMapper.Entry(from: $0.from, to: $0.to, reason: $0.reason) })

    let targetProjects = try readTargetProjects(db)
    let archiveRoots = projectsDocument["project_roots"]?.array ?? []
    let archiveRootInfo = projectsDocument["roots"]?.object ?? [:]
    for rootValue in archiveRoots {
        guard let root = rootValue.object, let oldPath = root["root_path"]?.string, !isDirectory(mapper.map(oldPath) ?? "") else { continue }
        guard let remote = archiveRootInfo[oldPath]?.object?["gitRemote"]?.string, !remote.isEmpty else { continue }
        var candidates: [String] = []
        for project in targetProjects {
            for rootPath in project.roots where isDirectory(rootPath) && gitOriginURL(at: rootPath) == remote {
                candidates.append(rootPath)
            }
        }
        if candidates.count == 1 {
            maps.append(MapEntry(from: oldPath, to: candidates[0], reason: "same git remote"))
        } else if candidates.count > 1 {
            warnings.append("\(candidates.count) folders on this computer share the git remote of \(oldPath); add --map to choose one.")
        }
    }
    mapper = PathMapper(maps.map { PathMapper.Entry(from: $0.from, to: $0.to, reason: $0.reason) })

    // ---- Projects: match by folders, never overwrite ----------------------------------------
    let byPrimary = Dictionary(targetProjects.compactMap { project in project.primary.map { ($0, project) } }, uniquingKeysWith: { first, _ in first })
    var liveNames = Set(targetProjects.compactMap { $0.row["name"]?.string })
    var usedIDs = Set(try db.query("SELECT project_id FROM projects").compactMap { $0["project_id"]?.string })
    var projectIDMap: [String: String] = [:]
    var primaryBySourceProject: [String: String] = [:]
    var rootsByProject: [String: [JSONObject]] = [:]
    for rootValue in archiveRoots {
        guard let root = rootValue.object, let projectID = root["project_id"]?.string else { continue }
        rootsByProject[projectID, default: []].append(root)
    }

    var projects: [ProjectPlan] = []
    for projectValue in projectsDocument["projects"]?.array ?? [] {
        guard let project = projectValue.object, let sourceID = project["project_id"]?.string else { continue }
        let originalRoots = (rootsByProject[sourceID] ?? []).sorted { ($0["position"]?.double ?? 0) < ($1["position"]?.double ?? 0) }
        for root in originalRoots {
            guard let oldPath = root["root_path"]?.string else { continue }
            let mapped = mapper.map(oldPath) ?? oldPath
            if !isDirectory(mapped) {
                unresolved.append(UnresolvedPath(label: "folder of project \"\(project["name"]?.string ?? sourceID)\"", original: oldPath, mapped: mapped))
            }
        }
        let roots = originalRoots.map { root -> JSONObject in
            var copy = root
            copy["root_path"] = .string(mapper.map(root["root_path"]?.string ?? "") ?? "")
            return copy
        }
        let primary = roots.first { $0["is_primary"]?.int == 1 }?["root_path"]?.string ?? roots.first?["root_path"]?.string
        // A project on this computer with the file's own project id is that project, brought over by an earlier import
        // of this file: ids are minted once, when a project is made. It is never imported a second time. A folder of it
        // that is not on this computer is pointed at the one found now.
        if let earlier = targetProjects.first(where: { $0.row["project_id"]?.string == sourceID }) {
            var moves: [RootMove] = []
            for path in earlier.roots {
                let to = mapper.map(path) ?? path
                if !isDirectory(path), to != path, isDirectory(to) { moves.append(RootMove(from: path, to: to)) }
            }
            projectIDMap[sourceID] = earlier.row["project_id"]?.string
            primaryBySourceProject[sourceID] = moves.first { $0.from == earlier.primary }?.to ?? earlier.primary
            if !moves.isEmpty {
                counts.projectsRepointed += 1
                projects.append(ProjectPlan(sourceID: sourceID, action: .repoint, name: earlier.row["name"]?.string ?? sourceID, renamed: false,
                                            targetID: earlier.row["project_id"]?.string ?? sourceID, source: project, roots: roots.compactMap { $0["root_path"]?.string },
                                            rootRows: roots, addRoots: [], moves: moves))
                continue
            }
            // As a project matched by its folder does, it gains the folders it lacks; only ones that are here.
            let have = Set(earlier.roots)
            counts.projectsMerged += 1
            projects.append(ProjectPlan(sourceID: sourceID, action: .merge, name: earlier.row["name"]?.string ?? sourceID, renamed: false,
                                        targetID: earlier.row["project_id"]?.string ?? sourceID, source: project, roots: earlier.roots, rootRows: [],
                                        addRoots: roots.filter { root in
                                            let path = root["root_path"]?.string ?? ""
                                            return !have.contains(path) && isDirectory(path)
                                        }.map { root in
                                            var copy = root
                                            copy["is_primary"] = .int(0)
                                            return copy
                                        }))
            continue
        }
        if let primary, let existing = byPrimary[primary] {
            projectIDMap[sourceID] = existing.row["project_id"]?.string
            primaryBySourceProject[sourceID] = existing.primary
            let have = Set(existing.roots)
            counts.projectsMerged += 1
            projects.append(ProjectPlan(sourceID: sourceID, action: .merge, name: existing.row["name"]?.string ?? sourceID, renamed: false,
                                        targetID: existing.row["project_id"]?.string ?? sourceID, source: project, roots: existing.roots, rootRows: [],
                                        addRoots: roots.filter { !have.contains($0["root_path"]?.string ?? "") }.map { root in
                                            var copy = root
                                            copy["is_primary"] = .int(0)
                                            return copy
                                        }))
            continue
        }
        let id = !usedIDs.contains(sourceID) ? sourceID : randomUUID()
        usedIDs.insert(id)
        let name = uniqueName(project["name"]?.string ?? sourceID, liveNames)
        liveNames.insert(name)
        projectIDMap[sourceID] = id
        primaryBySourceProject[sourceID] = primary
        counts.projectsCreated += 1
        projects.append(ProjectPlan(sourceID: sourceID, action: .create, name: name, renamed: name != (project["name"]?.string ?? sourceID),
                                    targetID: id, source: project, roots: roots.compactMap { $0["root_path"]?.string }, rootRows: roots, addRoots: roots))
    }

    // ---- Tasks and their session trees ------------------------------------------------------
    let existingTasks = Dictionary(try db.query("SELECT * FROM tasks WHERE COALESCE(host_id, '') IN ('', 'local')").map { ($0["task_id"]?.string ?? "", $0) }, uniquingKeysWith: { first, _ in first })
    let existingTaskIDs = Set(existingTasks.keys)
    let purgedTaskIDs = Set(try tableExists(db, "main", "task_purge") ? db.query("SELECT task_id FROM task_purge").compactMap { $0["task_id"]?.string } : [])
    let allSessionIDs = sessionFiles.values.flatMap { ($0["session"]?.array ?? []).compactMap { $0["id"].string } }
    let existingSessions = Dictionary(try rowsWhereIn(db, "cli", "session", "id", allSessionIDs).map { ($0["id"]?.string ?? "", $0) }, uniquingKeysWith: { first, _ in first })
    let existingSessionIDs = Set(existingSessions.keys)
    let purgedSessionIDs = Set(try tableExists(db, "cli", "session_purge") ? db.query("SELECT session_id FROM session_purge").compactMap { $0["session_id"]?.string } : [])
    let automationIDs = Set(automations.compactMap { $0["automation_id"]?.string })
    // ZCode names the notice of a finished background task from a counter that starts again at 1 with every launch
    // (`runtime_command_6`), so every computer has such ids, each for one of its own conversations. An input of the
    // file whose id is taken here comes in under a new one (`inputIDAssigner`).
    let inputIDForTarget = columns.transcripts["session_input"] != nil ? inputIDAssigner(db) : nil

    var placements: [String: Placement] = [:]
    var taskPlan: [TaskPlan] = []
    var sessionPlan: [SessionPlan] = []
    for taskValue in tasks {
        guard let task = taskValue.object else { continue }
        let taskID = try assertTaskID(task["task_id"], "tasks.json")
        let file = sessionFiles[taskID]
        let identity = nonEmpty(task["workspace_identity"] ?? .null)
        // A worktree task cannot keep its worktree: the directory does not exist here. It becomes an ordinary task of its repository.
        let demote = nonEmpty(task["worktree_root"] ?? .null) != nil
        let ownerPath = (file?["session"]?.array ?? []).compactMap { $0["owner_project_path"].string }.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let repoPath = ownerPath.map { mapper.map($0) ?? $0 } ?? task["project_id"]?.string.flatMap { primaryBySourceProject[$0] }
        let workspacePath = demote && repoPath != nil ? repoPath! : (mapper.map(task["workspace_path"]?.string ?? "") ?? "")
        let placement = Placement(workspacePath: workspacePath, identity: identity, key: workspaceKey(workspacePath, identity), demote: demote, repoPath: repoPath)
        placements[taskID] = placement

        let title = task["title"]?.string ?? ""
        if existingTaskIDs.contains(taskID) {
            // A task an earlier import left without a folder on this computer is pointed at the folder, now that it is here.
            let current = existingTasks[taskID] ?? JSONObject()
            let changes = isDirectory(current["workspace_path"]?.string ?? "") ? nil : taskPathChanges(current, placement: placement, mapper: mapper, targetColumns: columns.tasks, warnings: &warnings)
            if let changes {
                var pointed: [SessionPlan] = []
                for session in (file?["session"]?.array ?? []).compactMap({ $0.object }) {
                    guard let sessionID = session["id"]?.string, existingSessions[sessionID] != nil, !purgedSessionIDs.contains(sessionID) else { continue }
                    if let sessionChanges = sessionPathChanges(existingSessions[sessionID] ?? JSONObject(), placement: placement, mapper: mapper, targetColumns: columns.session) {
                        pointed.append(SessionPlan(id: sessionID, action: .repoint, reason: nil, row: existingSessions[sessionID] ?? JSONObject(), kept: [], tables: [], changes: sessionChanges))
                    }
                }
                counts.tasksRepointed += 1
                counts.sessionsRepointed += pointed.count
                let shown = current["title"]?.string ?? ""
                taskPlan.append(TaskPlan(taskID: taskID, action: .repoint, reason: nil, title: shown, row: current, kept: [], sessions: pointed, changes: changes))
                continue
            }
            // What is already here stays where it is: its group rows are keyed by where the task is on this computer,
            // not by where the file would put it.
            let here = current["workspace_path"]?.string ?? ""
            let identityHere = nonEmpty(current["workspace_identity"] ?? .null)
            placements[taskID] = Placement(workspacePath: here, identity: identityHere, key: current["workspace_key"]?.string ?? workspaceKey(here, identityHere), demote: false, repoPath: nil)
            counts.tasksExisting += 1
            taskPlan.append(TaskPlan(taskID: taskID, action: .skip, reason: "exists", title: title, row: task, kept: [], sessions: []))
            continue
        }
        if purgedTaskIDs.contains(taskID) {
            counts.tasksPurged += 1
            taskPlan.append(TaskPlan(taskID: taskID, action: .skip, reason: "purged", title: title, row: task, kept: [], sessions: []))
            continue
        }

        let row = buildTaskRow(task, placement: placement, mapper: mapper, projectIDMap: projectIDMap, automationIDs: automationIDs, warnings: &warnings)
        if !isDirectory(row["workspace_path"]?.string ?? "") {
            unresolved.append(UnresolvedPath(label: "folder of task \"\(title)\"", original: task["workspace_path"]?.string ?? "", mapped: row["workspace_path"]?.string ?? "", taskID: taskID))
        }
        let taskColumns = intersectColumns(row, columns.tasks)
        for column in taskColumns.kept where !KNOWN_TASK_COLUMNS.contains(column) { passthroughColumns.insert(column) }
        if !taskColumns.dropped.isEmpty { droppedColumns["tasks"] = taskColumns.dropped }

        var sessions: [SessionPlan] = []
        if let file {
            for session in parentsFirst((file["session"]?.array ?? []).compactMap { $0.object }) {
                let sessionID = try assertTaskID(session["id"], "sessions of task \(taskID)")
                func skipped(_ reason: String) -> SessionPlan {
                    if reason == "exists" { counts.sessionsExisting += 1 }
                    return SessionPlan(id: sessionID, action: .skip, reason: reason, row: session, kept: [], tables: [])
                }
                if existingSessionIDs.contains(sessionID) {
                    sessions.append(skipped("exists"))
                    continue
                }
                // session_purge_* triggers abort these inserts; honour the deletion instead of failing the import.
                if purgedSessionIDs.contains(sessionID) {
                    sessions.append(skipped("purged"))
                    continue
                }
                if let parent = session["parent_id"]?.string, purgedSessionIDs.contains(parent) {
                    sessions.append(skipped("parent purged"))
                    continue
                }
                let sessionRow = buildSessionRow(session, placement: placement, mapper: mapper)
                if !isDirectory(sessionRow["directory"]?.string ?? "") {
                    unresolved.append(UnresolvedPath(label: "session folder of task \"\(title)\"", original: session["directory"]?.string ?? "", mapped: sessionRow["directory"]?.string ?? "", taskID: taskID, sessionID: sessionID))
                }
                var entry = SessionPlan(id: sessionID, action: .insert, reason: nil, row: sessionRow, kept: intersectColumns(sessionRow, columns.session).kept, tables: [])
                for table in TRANSCRIPT_TABLES {
                    guard let targetColumns = columns.transcripts[table.table] else { continue }
                    let order = table.order.filter { targetColumns.contains($0) }
                    let rows = orderBy(order)((file[table.table]?.array ?? []).filter { $0["session_id"].string == sessionID }.compactMap { $0.object })
                    if rows.isEmpty { continue }
                    var written = rows
                    if let inputIDForTarget, table.table == "session_input" {
                        written = try rows.map { try inputIDForTarget($0, sessionID) }
                        counts.inputsWithNewIds += zip(written, rows).filter { $0 != $1 }.count
                    }
                    entry.tables.append(TableRows(table: table.table, kept: intersectColumns(rows[0], targetColumns).kept, rows: written))
                    if table.table == "message" { counts.messages += rows.count }
                    if table.table == "part" { counts.parts += rows.count }
                }
                sessions.append(entry)
                sessionPlan.append(entry)
                counts.sessionsImported += 1
            }
        }
        counts.tasksImported += 1
        taskPlan.append(TaskPlan(taskID: taskID, action: .insert, reason: nil, title: title, row: row, kept: taskColumns.kept, sessions: sessions))
    }
    if counts.inputsWithNewIds > 0 {
        warnings.append("\(counts.inputsWithNewIds) session_input row(s) have an id this computer already has for another conversation, and are imported under new ids.")
    }

    // ---- Groups: only for tasks that are (or become) present --------------------------------
    let presentTaskIDs = Set(taskPlan.filter { $0.reason != "purged" }.map { $0.taskID })
    var keyByWorkspace: [String: String] = [:]
    for task in tasks.compactMap({ $0.object }) {
        if let taskID = task["task_id"]?.string, presentTaskIDs.contains(taskID), let key = task["workspace_key"]?.string, let placement = placements[taskID] {
            keyByWorkspace[key] = placement.key
        }
    }
    func rekey(_ row: JSONObject) -> JSONObject {
        var copy = row
        if let placement = placements[row["task_id"]?.string ?? ""] {
            copy["workspace_key"] = .string(placement.key)
            copy["workspace_path"] = .string(placement.workspacePath)
        }
        return copy
    }
    func objects(_ key: String) -> [JSONObject] { (groups[key]?.array ?? []).compactMap { $0.object } }
    let groupIDs = Set(objects("task_groups").compactMap { $0["group_id"]?.string })
    var groupRows: [String: [JSONObject]] = [:]
    groupRows["task_groups"] = objects("task_groups")
    groupRows["task_group_view_node_orders"] = objects("task_group_view_node_orders").filter { row in
        let key = row["node_key"]?.string ?? ""
        return groupIDs.contains(key) || presentTaskIDs.contains(key)
    }
    // A group row names its task by the task's workspace key, so it follows a task that is pointed at a new folder
    // (`groupMoves`) instead of a second row being written beside it.
    let repointedIDs = Set(taskPlan.filter { $0.action == .repoint }.map { $0.taskID })
    func stillMember(_ row: JSONObject) -> Bool {
        guard let taskID = row["task_id"]?.string else { return false }
        return presentTaskIDs.contains(taskID) && !repointedIDs.contains(taskID)
    }
    groupRows["task_group_members"] = objects("task_group_members").filter(stillMember).map(rekey)
    groupRows["task_group_admissions"] = objects("task_group_admissions").filter(stillMember).map(rekey)
    var groupMoves: [GroupMove] = []
    for table in ["task_group_members", "task_group_admissions"] {
        guard !repointedIDs.isEmpty, try tableExists(db, "main", table) else { continue }
        for taskID in repointedIDs.sorted() {
            guard let placement = placements[taskID] else { continue }
            for row in try db.query("SELECT * FROM \(table) WHERE task_id = ?", [.text(taskID)]) {
                var changes: JSONObject = ["workspace_key": .string(placement.key)]
                if table == "task_group_members" { changes["workspace_path"] = .string(placement.workspacePath) }
                for column in changes.keys where changes[column] == row[column] { changes.remove(column) }
                if !changes.isEmpty { groupMoves.append(GroupMove(table: table, taskID: taskID, from: row["workspace_key"]?.string ?? "", changes: changes)) }
            }
        }
    }
    groupRows["task_group_workspace_bootstraps"] = objects("task_group_workspace_bootstraps").compactMap { row in
        guard let key = row["workspace_key"]?.string, let mapped = keyByWorkspace[key] else { return nil }
        var copy = row
        copy["workspace_key"] = .string(mapped)
        return copy
    }

    // Rows already on this Mac are left alone; everything else is inserted with a plain INSERT,
    // so a constraint violation fails the import instead of quietly dropping a row.
    var groupPlan: [GroupPlan] = []
    for table in GROUP_TABLES {
        let candidates = groupRows[table] ?? []
        if candidates.isEmpty { continue }
        guard try tableExists(db, "main", table) else {
            warnings.append("This ZCode has no \(table) table; \(candidates.count) row(s) are dropped.")
            continue
        }
        let key = GROUP_KEYS[table] ?? []
        let keyOf = { (row: JSONObject) in JSON.stringify(.array(key.map { row[$0] ?? .null })) }
        let existing = Set(try db.query("SELECT \(key.joined(separator: ", ")) FROM \(quote(table))").map(keyOf))
        let fresh = candidates.filter { !existing.contains(keyOf($0)) }
        let targetColumns = try tableColumns(db, "main", table)
        groupPlan.append(GroupPlan(table: table, kept: intersectColumns(fresh.first ?? [:], targetColumns).kept, rows: fresh))
        counts.groupRows += fresh.count
    }

    // ---- Automations: definition only, paused ------------------------------------------------
    let existingAutomationIDs = Set(try db.query("SELECT automation_id FROM automations").compactMap { $0["automation_id"]?.string })
    let automationColumns = try tableColumns(db, "main", "automations")
    let automationPlan: [AutomationPlan] = automations.map { automation in
        var row = automation
        for (key, value) in AUTOMATION_PAUSED.pairs { row[key] = value }
        row["updated_at"] = .int(now)
        row["workspace_path"] = .string(mapper.map(automation["workspace_path"]?.string ?? "") ?? "")
        row["workspace_key"] = .string(workspaceKey(row["workspace_path"]?.string ?? "", automation["workspace_identity"]?.string))
        row["additional_directories"] = mapJsonArray(automation["additional_directories"] ?? .null, mapper)
        row["project_id"] = nonEmpty(automation["project_id"] ?? .null).flatMap { projectIDMap[$0].map { .string($0) } } ?? (automation["project_id"] ?? .null)
        row["host_id"] = "local"
        let exists = existingAutomationIDs.contains(automation["automation_id"]?.string ?? "")
        if !exists { counts.automations += 1 }
        return AutomationPlan(action: exists ? .skip : .insert, reason: exists ? "exists" : nil, row: row, kept: intersectColumns(row, automationColumns).kept)
    }

    // ---- Outcome ----------------------------------------------------------------------------
    var unresolvedByPath: [String: UnresolvedPath] = [:]
    var uniqueUnresolved: [UnresolvedPath] = []
    for entry in unresolved where unresolvedByPath[entry.mapped] == nil {
        unresolvedByPath[entry.mapped] = entry
        uniqueUnresolved.append(entry)
    }
    let blocking = options.allowUnresolved ? [] : uniqueUnresolved.filter { !options.allowedUnresolved.contains($0.mapped) }
    if !uniqueUnresolved.isEmpty {
        warnings.append("\(uniqueUnresolved.count) path(s) do not exist on this computer. Add --map OLD=NEW for each, or pass --allow-unresolved to keep the old paths.")
    }
    return ImportPlan(
        maps: maps,
        projects: projects,
        tasks: taskPlan,
        sessions: sessionPlan,
        placements: placements,
        presentTaskIDs: presentTaskIDs,
        groups: groupPlan,
        groupMoves: groupMoves,
        automations: automationPlan,
        // …and what an earlier import left without a folder, now that it is found.
        writes: projects.filter { $0.action == .create || !$0.addRoots.isEmpty || !$0.moves.isEmpty }.count + sessionPlan.count + counts.tasksImported + counts.groupRows + counts.automations
            + counts.tasksRepointed + counts.sessionsRepointed + groupMoves.count,
        unresolved: uniqueUnresolved,
        blocked: !blocking.isEmpty,
        passthroughColumns: passthroughColumns.sorted(),
        droppedColumns: droppedColumns,
        warnings: warnings,
        sourceVersion: sourceVersion,
        targetVersion: targetVersion,
        counts: counts
    )
}

private struct TargetColumns {
    let tasks: [String]
    let session: [String]
    let transcripts: [String: [String]]
}

private func checkTargetSchema(db: Database, hasTranscripts: Bool, hasAutomations: Bool) throws -> TargetColumns {
    func require(_ schema: String, _ table: String, _ required: [String]) throws {
        let store = schema == "cli" ? "session" : "task index"
        guard try tableExists(db, schema, table) else {
            throw UserError("This ZCode has no \(table) table in its \(store) database.", detail: "It is too old for this export. Upgrade ZCode on this computer, start it once, then import.")
        }
        let have = Set(try tableColumns(db, schema, table))
        let missing = required.filter { !have.contains($0) }
        if !missing.isEmpty {
            throw UserError("This ZCode's \(table) table lacks \(missing.joined(separator: ", ")).", detail: "It is too old for this export. Upgrade ZCode on this computer, start it once, then import.")
        }
    }
    try require("main", "hosts", ["host_id"])
    try require("main", "projects", ["project_id", "host_id", "name", "position", "deleted", "created_at", "updated_at"])
    try require("main", "project_roots", ["project_id", "root_path", "position"])
    try require("main", "tasks", ["workspace_key", "workspace_path", "task_id", "title", "created_at", "updated_at", "meta_json"])
    var transcripts: [String: [String]] = [:]
    if hasTranscripts {
        try require("cli", "session", ["id", "directory"])
        try require("cli", "message", ["id", "session_id", "data"])
        try require("cli", "part", ["id", "message_id", "session_id", "data"])
    }
    for table in TRANSCRIPT_TABLES {
        transcripts[table.table] = try tableExists(db, "cli", table.table) ? tableColumns(db, "cli", table.table) : nil
    }
    if hasAutomations { try require("main", "automations", ["automation_id", "workspace_key", "workspace_path", "enabled"]) }
    return TargetColumns(tasks: try tableColumns(db, "main", "tasks"), session: try tableColumns(db, "cli", "session"), transcripts: transcripts)
}

private func parseMapOption(_ entry: String) throws -> MapEntry {
    guard let separator = entry.firstIndex(of: "="), separator != entry.startIndex, entry.index(after: separator) != entry.endIndex else {
        throw UserError("--map expects OLD=NEW, got \"\(entry)\".")
    }
    return MapEntry(from: resolvePath(String(entry[entry.startIndex..<separator])), to: resolvePath(String(entry[entry.index(after: separator)...])), reason: "--map")
}

private func isTruthy(_ value: JSONValue) -> Bool {
    switch value {
    case .null: return false
    case .bool(let flag): return flag
    case .int(let number): return number != 0
    case .double(let number): return number != 0
    case .string(let text): return !text.isEmpty
    case .array, .object: return true
    }
}

private func buildTaskRow(_ task: JSONObject, placement: Placement, mapper: PathMapper, projectIDMap: [String: String], automationIDs: Set<String>, warnings: inout [String]) -> JSONObject {
    // Start from the exported row so columns this tool does not know about travel untouched.
    var row = task
    let demote = placement.demote && placement.repoPath != nil
    row["workspace_path"] = .string(placement.workspacePath)
    row["workspace_key"] = .string(placement.key)
    let rootSource = nonEmpty(task["root_path"] ?? .null).map { JSONValue.string($0) } ?? (task["workspace_path"] ?? .null)
    row["root_path"] = demote ? .string(placement.repoPath!) : (mapper.map(rootSource.string).map { JSONValue.string($0) } ?? rootSource)
    row["execution_directories"] = placement.demote ? .null : mapJsonArray(task["execution_directories"] ?? .null, mapper)
    row["worktree_root"] = .null
    row["host_id"] = "local"
    let projectID = nonEmpty(task["project_id"] ?? .null)
    row["project_id"] = projectID != nil ? (projectIDMap[projectID!].map { JSONValue.string($0) } ?? .null) : (task["project_id"] ?? .null)
    // Only OWNERSHIP_DECIDED survives. DELETE and TITLE bits are intents the reconciler would replay against the imported session.
    row["handoff_pending"] = .int(isTruthy(row["project_id"] ?? .null) ? OWNERSHIP_DECIDED : ((task["handoff_pending"]?.int ?? 0) & OWNERSHIP_DECIDED))
    let automationID = nonEmpty(task["cron_automation_id"] ?? .null)
    row["cron_automation_id"] = automationID.flatMap({ automationIDs.contains($0) ? $0 : nil }).map { JSONValue.string($0) } ?? .null
    row["off_peak_task_id"] = .null
    row["meta_json"] = .string(rewriteMeta(task["meta_json"] ?? .null, mapper: mapper, workspacePath: placement.workspacePath, taskID: task["task_id"]?.string ?? "", warnings: &warnings))
    for column in TARGET_ASSIGNED_TASK_COLUMNS { row.remove(column) }
    return row
}

/// Decides the id each `session_input` row is written under: its own, unless this computer already has it for
/// another conversation. A new id keeps the old one and names its conversation, so that the row can be traced back
/// and its id is not easily taken again; should it be, a number is added until the id is free. Ids given out here
/// are remembered, so that no row after them takes one. Nothing an import writes refers to an input's id:
/// `session_target`, the one table with such a column, is not carried.
private func inputIDAssigner(_ db: Database) -> (_ row: JSONObject, _ sessionID: String) throws -> JSONObject {
    let onTarget = { (id: String) in try db.first("SELECT 1 FROM cli.session_input WHERE id = ?", [.text(id)]) != nil }
    var given = Set<String>()
    return { row, sessionID in
        guard let old = row["id"]?.string, try onTarget(old) else { return row }
        var id = "\(old):\(sessionID)"
        var number = 2
        while try onTarget(id) || given.contains(id) {
            id = "\(old):\(sessionID):\(number)"
            number += 1
        }
        given.insert(id)
        var copy = row
        copy["id"] = .string(id)
        return copy
    }
}

/// The columns of a task already on this computer that change when it is pointed at its folder: only those that
/// hold a path; everything else about the task stays as this computer has it. Nil when the folder this import has
/// for the task is not here, or is the one the task already has.
private func taskPathChanges(_ current: JSONObject, placement: Placement, mapper: PathMapper, targetColumns: [String], warnings: inout [String]) -> JSONObject? {
    let workspacePath = placement.workspacePath
    guard workspacePath != (current["workspace_path"]?.string ?? ""), isDirectory(workspacePath) else { return nil }
    var candidate: JSONObject = [:]
    func note(_ column: String, _ value: JSONValue) { if value != current[column] { candidate[column] = value } }
    note("workspace_path", .string(workspacePath))
    note("workspace_key", .string(placement.key))
    let currentRoot = nonEmpty(current["root_path"] ?? .null) ?? (current["workspace_path"]?.string ?? "")
    note("root_path", .string(placement.demote && placement.repoPath != nil ? placement.repoPath! : (mapper.map(currentRoot) ?? currentRoot)))
    note("execution_directories", placement.demote ? .null : mapJsonArray(current["execution_directories"] ?? .null, mapper))
    note("meta_json", .string(rewriteMeta(current["meta_json"] ?? .null, mapper: mapper, workspacePath: workspacePath, taskID: current["task_id"]?.string ?? "", warnings: &warnings)))
    let kept = intersectColumns(candidate, targetColumns).kept
    return kept.isEmpty ? nil : JSONObject(kept.map { ($0, candidate[$0] ?? .null) })
}

/// The same for a conversation of that task.
private func sessionPathChanges(_ current: JSONObject, placement: Placement, mapper: PathMapper, targetColumns: [String]) -> JSONObject? {
    guard let directory = current["directory"]?.string, !isDirectory(directory) else { return nil }
    let row = buildSessionRow(current, placement: placement, mapper: mapper)
    guard let mapped = row["directory"]?.string, isDirectory(mapped) else { return nil }
    var changes: JSONObject = [:]
    for column in ["directory", "path", "owner_project_path", "project_id"] where targetColumns.contains(column) {
        if row[column] != current[column] { changes[column] = row[column] }
    }
    return changes.isEmpty ? nil : changes
}

private func buildSessionRow(_ session: JSONObject, placement: Placement, mapper: PathMapper) -> JSONObject {
    var row = session
    let pathColumns = ["directory", "path", "owner_project_path"]
    if let repoPath = placement.repoPath, placement.demote {
        row["directory"] = .string(repoPath)
        for column in ["path", "owner_project_path"] where session.keys.contains(column) { row[column] = .string(repoPath) }
    } else {
        for column in pathColumns where session.keys.contains(column) {
            let original = session[column] ?? .null
            row[column] = mapper.map(original.string).map { JSONValue.string($0) } ?? original
        }
    }
    let moved = pathColumns.contains { column in session.keys.contains(column) && row[column] != session[column] }
    let basis = nonEmpty(row["owner_project_path"] ?? .null) ?? row["directory"]?.string
    // project_id is a slug of the owning directory; it must follow the directory or the session stops matching its workspace.
    if let projectID = row["project_id"]?.string, let basis, moved || projectID.isEmpty {
        row["project_id"] = .string(projectIdFromDirectory(basis))
    }
    return row
}

private func rewriteMeta(_ metaJSON: JSONValue, mapper: PathMapper, workspacePath: String, taskID: String, warnings: inout [String]) -> String {
    guard let text = metaJSON.string, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return metaJSON.string ?? "null" }
    guard let parsed = try? JSON.parse(text), var copy = parsed.object else {
        warnings.append("meta_json of task \(taskID) is not valid JSON; kept as is.")
        return text
    }
    if copy["workspacePath"]?.string != nil { copy["workspacePath"] = .string(workspacePath) }
    if var changeSummary = copy["changeSummary"]?.object, let files = changeSummary["files"]?.array {
        changeSummary["files"] = .array(files.map { file in
            guard var updated = file.object, let path = updated["path"]?.string else { return file }
            updated["path"] = mapper.map(path).map { JSONValue.string($0) } ?? .string(path)
            return .object(updated)
        })
        copy["changeSummary"] = .object(changeSummary)
    }
    if copy["status"]?.string == RUNNING { copy.remove("status") }
    // Nothing is waiting for an answer on the machine the task was exported from.
    copy.remove("pendingInteraction")
    return JSON.stringify(.object(copy))
}

/// Rewrites each element of a JSON array of paths; anything that is not that stays as it was.
private func mapJsonArray(_ value: JSONValue, _ mapper: PathMapper) -> JSONValue {
    guard let text = value.string, !text.trimmingCharacters(in: .whitespaces).isEmpty, let parsed = try? JSON.parse(text), let items = parsed.array else { return value }
    return .string(JSON.stringify(.array(items.map { item in
        guard let path = item.string else { return item }
        return mapper.map(path).map { JSONValue.string($0) } ?? item
    })))
}

private func uniqueName(_ name: String, _ liveNames: Set<String>) -> String {
    if !liveNames.contains(name) { return name }
    var n = 2
    while true {
        let candidate = n == 2 ? "\(name) (imported)" : "\(name) (imported \(n))"
        if !liveNames.contains(candidate) { return candidate }
        n += 1
    }
}

/// Live local projects with their folders.
private func readTargetProjects(_ db: Database) throws -> [TargetProject] {
    let projects = try db.query("SELECT * FROM projects WHERE host_id = 'local' AND deleted = 0 ORDER BY position, created_at")
    let roots = try db.query("SELECT * FROM project_roots ORDER BY position")
    return projects.map { row in
        let own = roots.filter { $0["project_id"]?.string == row["project_id"]?.string }
        let primary = own.first { $0["is_primary"]?.int == 1 }?["root_path"]?.string ?? own.first?["root_path"]?.string
        return TargetProject(row: row, primary: primary, roots: own.compactMap { $0["root_path"]?.string })
    }
}

// ---- Applying --------------------------------------------------------------------------------

private func applyPlan(db: Database, plan: ImportPlan, hooks: ImportHooks, progress: (@Sendable (ImportStep) -> Void)?) throws {
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    try db.exec("PRAGMA foreign_keys = ON")
    try db.exec("PRAGMA busy_timeout = 5000")
    try db.exec("BEGIN IMMEDIATE")
    do {
        let hostsColumns = try tableColumns(db, "main", "hosts")
        if try db.first("SELECT 1 AS n FROM hosts WHERE host_id = 'local'") == nil {
            try db.exec(hostsColumns.contains("kind") ? "INSERT INTO hosts (host_id, kind, position) VALUES ('local', 'local', 0)" : "INSERT INTO hosts (host_id) VALUES ('local')")
        }

        var position = try db.first("SELECT COALESCE(MAX(position), -1) AS p FROM projects WHERE host_id = 'local'")?["p"]?.int ?? -1
        for project in plan.projects {
            if project.action == .create {
                position += 1
                var row = project.source
                row["project_id"] = .string(project.targetID)
                row["host_id"] = "local"
                row["name"] = .string(project.name)
                row["position"] = .int(position)
                row["deleted"] = .int(0)
                row["deleted_at"] = .null
                row["updated_at"] = .int(now)
                try write(db, "main", "projects", row, nil)
                for root in project.rootRows {
                    var copy = root
                    copy["project_id"] = .string(project.targetID)
                    try write(db, "main", "project_roots", copy, nil)
                }
            } else if project.action == .repoint {
                // A folder an earlier import could not find, now that it is here.
                for move in project.moves {
                    try rewrite(db, "main", "project_roots", ["root_path": .string(move.to)], ["project_id": .string(project.targetID), "root_path": .string(move.from)], project.name)
                }
            } else {
                var rootPosition = try db.first("SELECT COALESCE(MAX(position), -1) AS p FROM project_roots WHERE project_id = ?", [.text(project.targetID)])?["p"]?.int ?? -1
                for root in project.addRoots {
                    rootPosition += 1
                    var copy = root
                    copy["project_id"] = .string(project.targetID)
                    copy["position"] = .int(rootPosition)
                    try write(db, "main", "project_roots", copy, nil)
                }
            }
        }

        // Sessions before tasks: an index row without its session would show as orphaned.
        progress?(.writingSessions)
        for session in plan.sessions {
            try write(db, "cli", "session", session.row, session.kept)
            for table in session.tables {
                for row in table.rows { try write(db, "cli", table.table, row, table.kept) }
            }
        }
        for task in plan.tasks where task.action == .repoint {
            for session in task.sessions { try rewrite(db, "cli", "session", session.changes, ["id": .string(session.id)], session.id) }
        }
        try hooks.afterSessions?()

        for automation in plan.automations where automation.action == .insert {
            try write(db, "main", "automations", automation.row, automation.kept)
        }

        progress?(.writingTasks)
        for task in plan.tasks {
            if task.action == .insert {
                try write(db, "main", "tasks", task.row, task.kept)
            } else if task.action == .repoint {
                // Only the paths of a task already here change, and only because its folder was not here.
                try rewrite(db, "main", "tasks", task.changes, ["task_id": .string(task.taskID)], task.taskID)
            }
        }
        try hooks.afterTasks?()

        for move in plan.groupMoves {
            try rewrite(db, "main", move.table, move.changes, ["workspace_key": .string(move.from), "task_id": .string(move.taskID)], move.taskID)
        }
        for group in plan.groups {
            for row in group.rows { try write(db, "main", group.table, row, group.kept) }
        }

        try db.exec("COMMIT")
    } catch {
        if db.isInTransaction { try? db.exec("ROLLBACK") }
        if let error = error as? UserError { throw error }
        throw UserError("Import failed and was rolled back: \(describe(error))", detail: "Both databases are exactly as they were before the import.")
    }
}

/// A plain INSERT of one row. Without `kept`, every column of `row` that exists on the target is written.
/// Changes the given columns of the rows selected by `where`, naming the row in what goes wrong as `write` does.
private func rewrite(_ db: Database, _ schema: String, _ table: String, _ changes: JSONObject, _ where: JSONObject, _ identity: String) throws {
    do {
        try updateRow(db, schema, table, changes, `where`)
    } catch let error as SQLiteError {
        throw SQLiteError(code: error.code, message: "\(schema).\(table) \(identity): \(error.message)", statement: error.statement)
    }
}

private func write(_ db: Database, _ schema: String, _ table: String, _ row: JSONObject, _ kept: [String]?) throws {
    let columns = try kept ?? intersectColumns(row, tableColumns(db, schema, table)).kept
    do {
        try insertRow(db, schema, table, row, columns)
    } catch let error as SQLiteError {
        let identity = row["id"] ?? row["task_id"] ?? row["session_id"] ?? row["automation_id"] ?? row["project_id"] ?? row["group_id"] ?? ""
        // The bare id, as it is written in the row, without JSON quotes.
        let shown = identity.string ?? identity.description
        throw SQLiteError(code: error.code, message: "\(schema).\(table) \(shown): \(error.message)", statement: error.statement)
    }
}

// ---- What is here without its folder ---------------------------------------------------------

/// The tasks on this computer whose folder is not here: what an import brought over before its folders arrived.
public struct TasksWithoutFolder: Sendable, Equatable {
    public struct Folder: Sendable, Equatable {
        /// The folder the tasks point at, as it was on the other computer.
        public let path: String
        public let project: String?
        public let taskCount: Int
    }

    public let taskCount: Int
    public let projectCount: Int
    public let folders: [Folder]
    public static let none = TasksWithoutFolder(taskCount: 0, projectCount: 0, folders: [])
}

/// The tasks on this computer whose folder is not here. ZCode starts a task's commands in that folder, so such a task
/// can run none of them, and a project without its main folder gets no new task. Read only: nothing here needs ZCode
/// to be closed.
public func tasksWithoutFolder(zcodeHome: String) throws -> TasksWithoutFolder {
    let stores = Stores(dataRoot: expandHome(zcodeHome))
    guard isFile(stores.tasksIndex) else { return .none }
    let db = try Database(path: stores.tasksIndex)
    defer { db.close() }
    let rows = try db.query(
        "SELECT tasks.workspace_path, projects.name AS project FROM tasks LEFT JOIN projects ON projects.project_id = tasks.project_id "
            + "WHERE COALESCE(tasks.host_id, '') IN ('', 'local') AND COALESCE(tasks.deleted, 0) = 0"
    )
    var byFolder: [String: TasksWithoutFolder.Folder] = [:]
    for row in rows {
        let path = row["workspace_path"]?.string ?? ""
        guard !isDirectory(path) else { continue }
        byFolder[path] = TasksWithoutFolder.Folder(path: path, project: row["project"]?.string, taskCount: (byFolder[path]?.taskCount ?? 0) + 1)
    }
    let folders = byFolder.values.sorted { $0.path < $1.path }
    return TasksWithoutFolder(taskCount: folders.reduce(0) { $0 + $1.taskCount }, projectCount: Set(folders.compactMap(\.project)).count, folders: folders)
}

func describe(_ error: Error) -> String {
    if let error = error as? LocalizedError, let description = error.errorDescription { return description }
    return (error as NSError).localizedDescription
}

// ---- Backups and files outside the databases --------------------------------------------------

private func backupTargets(_ stores: Stores, _ archive: Archive) throws -> String {
    let createdAt = Date()
    let dir = join(stores.dataRoot, "import-backups", "\(formatStamp(createdAt))-\(randomUUID().prefix(8))")
    var files = JSONObject()
    for (name, source) in [("tasks-index.sqlite", stores.tasksIndex), ("db.sqlite", stores.cliDb)] {
        let target = join(dir, name)
        try Database.snapshot(from: source, to: target)
        // Verify the file that will actually be restored from.
        let check = try Database(path: target)
        defer { check.close() }
        let result = try check.first("PRAGMA integrity_check")?["integrity_check"]?.string
        if result != "ok" {
            throw UserError("The backup of \(name) failed its integrity check (\(result ?? "?")). Nothing was imported.")
        }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: target))
        files[name] = .object(["bytes": .int(Int64(bytes.count)), "sha256": .string(sha256Hex(bytes))])
    }
    let restore = [
        "Quit ZCode.",
        "Delete \(join(stores.dataRoot, "v2", "tasks-index.sqlite-wal")) and \(join(stores.dataRoot, "v2", "tasks-index.sqlite-shm")) if present.",
        "Delete \(join(stores.dataRoot, "cli", "db", "db.sqlite-wal")) and \(join(stores.dataRoot, "cli", "db", "db.sqlite-shm")) if present.",
        "Copy tasks-index.sqlite to \(join(stores.dataRoot, "v2", "tasks-index.sqlite")).",
        "Copy db.sqlite to \(join(stores.dataRoot, "cli", "db", "db.sqlite")).",
        "Start ZCode.",
    ]
    let document: JSONValue = [
        "format": "zcode-import-backup",
        "version": .int(1),
        "createdAt": .string(isoNow(createdAt)),
        "dataRoot": .string(stores.dataRoot),
        "export": .object(["path": .string(archive.name), "createdAt": archive.createdAt.map { .string($0) } ?? .null, "appVersion": archive.appVersion.map { .string($0) } ?? .null]),
        "files": .object(files),
        "restore": .array(restore.map { .string($0) }),
    ]
    try Data((JSON.stringify(document, pretty: true) + "\n").utf8).write(to: URL(fileURLWithPath: join(dir, "backup.json")))
    return dir
}

/// Imported-from-Claude snapshots go back to the directory their (possibly remapped) workspace hashes to.
private func publishSnapshots(archive: Archive, stores: Stores, plan: ImportPlan) throws -> Int {
    var written = 0
    for relPath in archive.listFiles("snapshots/") {
        guard let name = relPath.split(separator: "/").last else { continue }
        let taskID = name.replacingOccurrences(of: "(\\.deleted)?\\.json$", with: "", options: .regularExpression)
        guard let placement = plan.placements[taskID], plan.presentTaskIDs.contains(taskID) else { continue }
        let target = join(stores.sessionsDir, workspaceHash(placement.workspacePath, placement.identity), String(name))
        if isFile(target) { continue }
        try FileManager.default.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try archive.readBytes(relPath).write(to: URL(fileURLWithPath: target))
        written += 1
    }
    return written
}

/// The plan without row payloads: what `--json` prints and what lands in the backup directory as import-report.json.
public func summarize(_ result: ImportResult) -> JSONObject {
    var counts = JSONObject()
    counts["projectsCreated"] = .int(Int64(result.plan.counts.projectsCreated))
    counts["projectsMerged"] = .int(Int64(result.plan.counts.projectsMerged))
    counts["tasksImported"] = .int(Int64(result.plan.counts.tasksImported))
    counts["tasksExisting"] = .int(Int64(result.plan.counts.tasksExisting))
    counts["tasksPurged"] = .int(Int64(result.plan.counts.tasksPurged))
    counts["sessionsImported"] = .int(Int64(result.plan.counts.sessionsImported))
    counts["sessionsExisting"] = .int(Int64(result.plan.counts.sessionsExisting))
    counts["messages"] = .int(Int64(result.plan.counts.messages))
    counts["parts"] = .int(Int64(result.plan.counts.parts))
    counts["inputsWithNewIds"] = .int(Int64(result.plan.counts.inputsWithNewIds))
    counts["projectsRepointed"] = .int(Int64(result.plan.counts.projectsRepointed))
    counts["tasksRepointed"] = .int(Int64(result.plan.counts.tasksRepointed))
    counts["sessionsRepointed"] = .int(Int64(result.plan.counts.sessionsRepointed))
    counts["groupRows"] = .int(Int64(result.plan.counts.groupRows))
    counts["automations"] = .int(Int64(result.plan.counts.automations))
    counts["snapshots"] = .int(Int64(result.plan.counts.snapshots))
    var dropped: JSONObject = [:]
    // Tables in name order, so that the report is the same every time; columns in the order they were exported.
    for table in result.plan.droppedColumns.keys.sorted() { dropped[table] = .array(result.plan.droppedColumns[table]?.map { .string($0) } ?? []) }
    return [
        "format": "zcode-import-report",
        "version": .int(1),
        "applied": .bool(result.applied),
        "noop": .bool(result.noop),
        "backupDir": result.backupDir.map { .string($0) } ?? .null,
        "export": .object([
            "path": .string(result.archive.name),
            "createdAt": result.archive.createdAt.map { .string($0) } ?? .null,
            "appVersion": result.archive.appVersion.map { .string($0) } ?? .null,
        ]),
        "dataRoot": .string(result.stores.dataRoot),
        "maps": .array(result.plan.maps.map { ["from": .string($0.from), "to": .string($0.to), "reason": $0.reason.map { .string($0) } ?? .null] }),
        "unresolved": .array(result.plan.unresolved.map { ["label": .string($0.label), "original": .string($0.original), "mapped": .string($0.mapped)] }),
        // Exactly the plan of the JavaScript tool, field for field: an optional field is left out
        // rather than written as null, and `sessions` belongs to inserted tasks only.
        "projects": .array(result.plan.projects.map { project in
            var entry: JSONObject = ["action": .string(project.action.rawValue), "name": .string(project.name)]
            if project.action == .create { entry["renamed"] = .bool(project.renamed) }
            entry["id"] = .string(project.targetID)
            if project.action == .merge {
                entry["roots"] = .array(project.roots.map { .string($0) })
                entry["addRoots"] = .array(project.addRoots.map { .object($0) })
            } else if project.action == .repoint {
                entry["roots"] = .array(project.rootRows.map { .object($0) })
                entry["moves"] = .array(project.moves.map { ["from": .string($0.from), "to": .string($0.to)] })
            } else {
                // A project that is created here takes its folder rows as exported, with the paths mapped.
                entry["roots"] = .array(project.rootRows.map { .object($0) })
            }
            return .object(entry)
        }),
        "tasks": .array(result.plan.tasks.map { task in
            var entry: JSONObject = ["action": .string(task.action.rawValue)]
            if let reason = task.reason { entry["reason"] = .string(reason) }
            entry["taskId"] = .string(task.taskID)
            entry["title"] = .string(task.title)
            if task.action == .insert {
                entry["sessions"] = .array(task.sessions.map { session in
                    var summary: JSONObject = ["id": .string(session.id), "action": .string(session.action.rawValue)]
                    if let reason = session.reason { summary["reason"] = .string(reason) }
                    return .object(summary)
                })
            }
            return .object(entry)
        }),
        "groups": .array(result.plan.groups.map { ["table": .string($0.table), "kept": .array($0.kept.map { .string($0) }), "rows": .int(Int64($0.rows.count))] }),
        "automations": .array(result.plan.automations.map { automation in
            var entry: JSONObject = ["automation_id": automation.row["automation_id"] ?? .null, "action": .string(automation.action.rawValue)]
            if let reason = automation.reason { entry["reason"] = .string(reason) }
            return .object(entry)
        }),
        "passthroughColumns": .array(result.plan.passthroughColumns.map { .string($0) }),
        "droppedColumns": .object(dropped),
        "warnings": .array(result.plan.warnings.map { .string($0) }),
        "counts": .object(counts),
    ]
}

// ---- Undo ------------------------------------------------------------------------------------

/// A backup taken before an import was applied.
public struct ImportBackup: Sendable, Equatable, Identifiable {
    public var id: String { dir }
    public let dir: String
    public let createdAt: Date
    public let exportCreatedAt: Date?
    public let exportPath: String
    /// When this backup was put back, which undid the import it was taken for.
    public let restoredAt: Date?
}

/// Every import backup under a data root, newest first, undone ones included.
public func listBackups(_ stores: Stores) -> [ImportBackup] {
    let root = join(stores.dataRoot, "import-backups")
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
    let formatter = ISO8601DateFormatter()
    func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        return formatter.date(from: text.replacingOccurrences(of: "\\.\\d+", with: "", options: .regularExpression))
    }
    return names.compactMap { name in
        let dir = join(root, name)
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: join(dir, "backup.json"))),
              let document = try? JSON.parse(data).object, document["format"]?.string == "zcode-import-backup" else { return nil }
        return ImportBackup(
            dir: dir,
            createdAt: date(document["createdAt"]?.string) ?? Date(timeIntervalSince1970: 0),
            exportCreatedAt: date(document["export"]?.object?["createdAt"]?.string),
            exportPath: document["export"]?.object?["path"]?.string ?? "",
            restoredAt: date(document["restoredAt"]?.string)
        )
    }.sorted { $0.createdAt > $1.createdAt }
}

/// Puts both databases back exactly as they were before an import, and records that it did, so
/// that nothing offers to undo the same import twice. ZCode must be quit.
public func restoreBackup(_ stores: Stores, _ backup: ImportBackup) throws {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: join(backup.dir, "backup.json"))),
          let document = try? JSON.parse(data).object, let files = document["files"]?.object else {
        throw UserError("The backup \(backup.dir) has no readable backup.json.")
    }
    let targets = [("tasks-index.sqlite", stores.tasksIndex), ("db.sqlite", stores.cliDb)]
    // Verify every file before touching anything.
    var verified: [(source: String, target: String)] = []
    for (name, target) in targets {
        let source = join(backup.dir, name)
        guard let expected = files[name]?.object, let bytes = try? Data(contentsOf: URL(fileURLWithPath: source)),
              expected["sha256"]?.string == sha256Hex(bytes) else {
            throw UserError("The backup file \(name) is missing or does not match its recorded hash.", detail: "Nothing was changed.")
        }
        verified.append((source, target))
    }
    for (source, target) in verified {
        for sidecar in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: target + sidecar) {
            try FileManager.default.removeItem(atPath: target + sidecar)
        }
        if FileManager.default.fileExists(atPath: target) { try FileManager.default.removeItem(atPath: target) }
        try FileManager.default.copyItem(atPath: source, toPath: target)
    }
    // The databases are back by now, so a backup that cannot be marked is not a failed restore.
    var record = document
    record["restoredAt"] = .string(isoNow(Date()))
    try? Data((JSON.stringify(.object(record), pretty: true) + "\n").utf8).write(to: URL(fileURLWithPath: join(backup.dir, "backup.json")))
}

// ---- Environment -----------------------------------------------------------------------------

/// ZCode's single-instance lock, as Chromium's ProcessSingleton leaves it: a symlink named
/// "<hostname>-<pid>" that survives a crash, hence the liveness check.
public func defaultRunningMarkers() -> [String] {
    [join(NSHomeDirectory(), "Library", "Application Support", "ZCode", "SingletonLock")]
}

public func isAppRunning(_ markers: [String]) throws -> Bool {
    for marker in markers {
        let attributes = try? FileManager.default.attributesOfItem(atPath: marker)
        guard let attributes else { continue }
        let isSymlink = (attributes[.type] as? FileAttributeType) == .typeSymbolicLink
        if !isSymlink { return true }
        let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: marker)) ?? ""
        let pid = Int32(target.split(separator: "-").last ?? "")
        guard let pid, pid > 0 else { return true }
        if kill(pid, 0) == 0 || errno == EPERM { return true }
    }
    return false
}

private func formatStamp(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    return formatter.string(from: date)
}
