// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Foundation

// Tables and columns both directions must agree on. ZCode's installed schema is ahead of its
// public source in places, so nothing here enumerates a whole row: rows travel with whatever
// columns they have, and these lists only name the columns whose meaning this tool relies on.

/// `ZCodeTaskPersistStatus`. `running` is transient: nothing is running on the other machine.
public let RUNNING = "running"

/// `OWNERSHIP_DECIDED` in packages/services/src/project-storage/legacy-tasks.ts.
public let OWNERSHIP_DECIDED: Int64 = 8

public struct TranscriptTable: Sendable {
    public let table: String
    public let order: [String]
}

/// Transcript tables carried per session tree, with the columns that define their row order.
public let TRANSCRIPT_TABLES: [TranscriptTable] = [
    TranscriptTable(table: "message", order: ["sequence", "time_created", "id"]),
    TranscriptTable(table: "part", order: ["sequence", "time_created", "id"]),
    TranscriptTable(table: "todo", order: ["position"]),
    TranscriptTable(table: "session_entry", order: ["time_created", "id"]),
    TranscriptTable(table: "session_input", order: ["admitted_sequence", "id"]),
]

/// Session-scoped tables this prototype does not carry: table, and the columns holding a session id.
public let LEFT_BEHIND: [(table: String, columns: [String])] = [
    ("session_task_link", ["parent_session_id", "child_session_id"]),
    ("workflow_run", ["parent_session_id"]),
    ("dwf_run", ["parent_session_id"]),
    ("model_usage", ["session_id"]),
    ("turn_usage", ["session_id"]),
    ("tool_usage", ["session_id"]),
    ("input_history", ["session_id"]),
]

/// Columns that define an automation. Everything else is runtime state and is never exported.
public let AUTOMATION_DEFINITION_COLUMNS: [String] = [
    "automation_id", "title", "cron_expr", "prompt", "model", "provider", "mode", "thought_level",
    "model_selection", "workspace_key", "workspace_path", "workspace_identity", "target_task_id",
    "bot_delivery_target", "location_kind", "recurring", "max_runs", "end_at", "schedule_rule",
    "schedule_edited_by_user", "created_at", "project_id", "host_id", "additional_directories",
]

/// How an imported automation starts life: present, but not scheduled until the user enables it.
public let AUTOMATION_PAUSED: JSONObject = [
    "enabled": .int(0),
    "lifecycle_status": "active",
    "run_count": .int(0),
    "scheduled_run_count": .int(0),
    "next_run_at": .null,
    "last_run_at": .null,
    "running": .int(0),
    "claimed_at": .null,
    "dispatch_status": "idle",
    "dispatch_attempts": .int(0),
    "retry_at": .null,
    "last_error": .null,
]

public let GROUP_TABLES = ["task_groups", "task_group_members", "task_group_admissions", "task_group_workspace_bootstraps", "task_group_view_node_orders"]

/// The columns that identify a row of each group table, i.e. what makes re-importing it a no-op.
public let GROUP_KEYS: [String: [String]] = [
    "task_groups": ["group_id"],
    "task_group_view_node_orders": ["node_type", "node_key"],
    "task_group_members": ["workspace_key", "task_id"],
    "task_group_admissions": ["workspace_key", "task_id"],
    "task_group_workspace_bootstraps": ["workspace_key"],
]

/// `tasks` columns the target database assigns itself: the trigger
/// `task_organization_revisions_insert` overwrites them on every insert.
public let TARGET_ASSIGNED_TASK_COLUMNS = ["pinned_revision", "archived_revision"]

/// `tasks` columns this tool either sets itself or knows to be portable. Anything else is carried
/// as-is and reported.
public let KNOWN_TASK_COLUMNS: Set<String> = [
    "workspace_key", "workspace_path", "workspace_identity", "task_id", "title", "title_overridden", "task_status",
    "provider", "mode", "model", "migration_source", "forked_from_task_id", "created_at", "updated_at", "unread_at",
    "last_unread_at", "pinned", "archived", "unarchived_at", "deleted", "meta_json", "searchable_text",
    "cron_automation_id", "off_peak_task_id", "host_id", "root_path", "project_id", "execution_directories",
    "sort_order", "handoff_pending", "worktree_root",
]

/// Sorts rows by the given order columns, keeping the incoming order for equal keys.
public func orderBy(_ columns: [String]) -> ([JSONObject]) -> [JSONObject] {
    { rows in stableSort(rows) { lhs, rhs in
        for column in columns {
            let order = compareValues(lhs[column] ?? .null, rhs[column] ?? .null)
            if order != 0 { return order < 0 }
        }
        return false
    } }
}

/// Sessions in insert order: a parent always precedes its children.
public func parentsFirst(_ sessions: [JSONObject]) -> [JSONObject] {
    let byId = Dictionary(sessions.compactMap { session in session["id"]?.string.map { ($0, session) } }, uniquingKeysWith: { first, _ in first })
    func depth(_ session: JSONObject) -> Int {
        var nested = 0
        var current = session
        var visited = Set<String>()
        while let parentID = current["parent_id"]?.string, !visited.contains(parentID), let parent = byId[parentID] {
            visited.insert(parentID)
            nested += 1
            current = parent
        }
        return nested
    }
    let depths = Dictionary(sessions.compactMap { session in session["id"]?.string.map { ($0, depth(session)) } }, uniquingKeysWith: { first, _ in first })
    return stableSort(sessions) { lhs, rhs in
        let left = lhs["id"]?.string.flatMap { depths[$0] } ?? 0
        let right = rhs["id"]?.string.flatMap { depths[$0] } ?? 0
        return left < right
    }
}

/// The newest version any session was written with. The migration ledger only names versions
/// that shipped a migration, so it is the fallback.
public func detectAppVersion(_ db: Database, _ schema: String) throws -> String? {
    if try tableExists(db, schema, "session") {
        if let row = try db.first("SELECT version FROM \(quote(schema)).session WHERE version IS NOT NULL AND version <> '' ORDER BY time_updated DESC LIMIT 1") {
            return row["version"]?.string
        }
    }
    if try tableExists(db, schema, "schema_migration") {
        if let row = try db.first("SELECT app_version FROM \(quote(schema)).schema_migration WHERE app_version IS NOT NULL ORDER BY time_applied DESC LIMIT 1") {
            return row["app_version"]?.string
        }
    }
    return nil
}

/// Compares dotted versions; anything unparseable compares as "unknown" (0) rather than blocking an import.
public func compareVersions(_ lhs: String?, _ rhs: String?) -> Int {
    func parse(_ version: String?) -> [Int]? {
        guard let version,
              let match = version.range(of: #"^(\d+)\.(\d+)\.(\d+)"#, options: .regularExpression),
              case let numbers = version[match].split(separator: ".").compactMap({ Int($0) }),
              numbers.count == 3
        else { return nil }
        return numbers
    }
    guard let left = parse(lhs), let right = parse(rhs) else { return 0 }
    for index in 0..<3 where left[index] != right[index] { return left[index] < right[index] ? -1 : 1 }
    return 0
}

/// The task id is used in file paths, so it gets the same restriction ZCode applies.
public let TASK_ID_PATTERN = try! NSRegularExpression(pattern: "^[A-Za-z0-9_-]+$")

public func isValidTaskID(_ taskID: String?) -> Bool {
    guard let taskID else { return false }
    let range = NSRange(taskID.startIndex..., in: taskID)
    return TASK_ID_PATTERN.firstMatch(in: taskID, range: range) != nil
}

/// `new Date().toISOString()`: UTC, millisecond precision, a trailing `Z`.
public func isoNow(_ date: Date = Date()) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

public func randomUUID() -> String {
    UUID().uuidString.lowercased()
}
