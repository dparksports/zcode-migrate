// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import { tableExists } from "./sqlite.mjs";

// Tables and columns both directions must agree on. ZCode's installed schema
// is ahead of its public source in places, so nothing here enumerates a whole
// row: rows travel with whatever columns they have, and these lists only name
// the columns whose meaning this tool relies on.

/** `ZCodeTaskPersistStatus`. `running` is transient: nothing is running on the other machine. */
export const RUNNING = "running";

/** `OWNERSHIP_DECIDED` in packages/services/src/project-storage/legacy-tasks.ts. */
export const OWNERSHIP_DECIDED = 8;

/** Transcript tables carried per session tree, with the columns that define their row order. */
export const TRANSCRIPT_TABLES = [
  { table: "message", order: ["sequence", "time_created", "id"] },
  { table: "part", order: ["sequence", "time_created", "id"] },
  { table: "todo", order: ["position"] },
  { table: "session_entry", order: ["time_created", "id"] },
  { table: "session_input", order: ["admitted_sequence", "id"] },
];

/** Session-scoped tables this prototype does not carry: [table, columns holding a session id]. */
export const LEFT_BEHIND = [
  ["session_task_link", ["parent_session_id", "child_session_id"]],
  ["workflow_run", ["parent_session_id"]],
  ["dwf_run", ["parent_session_id"]],
  ["model_usage", ["session_id"]],
  ["turn_usage", ["session_id"]],
  ["tool_usage", ["session_id"]],
  ["input_history", ["session_id"]],
];

/** Columns that define an automation. Everything else is runtime state and is never exported. */
export const AUTOMATION_DEFINITION_COLUMNS = [
  "automation_id", "title", "cron_expr", "prompt", "model", "provider", "mode", "thought_level",
  "model_selection", "workspace_key", "workspace_path", "workspace_identity", "target_task_id",
  "bot_delivery_target", "location_kind", "recurring", "max_runs", "end_at", "schedule_rule",
  "schedule_edited_by_user", "created_at", "project_id", "host_id", "additional_directories",
];

/** How an imported automation starts life: present, but not scheduled until the user enables it. */
export const AUTOMATION_PAUSED = {
  enabled: 0,
  lifecycle_status: "active",
  run_count: 0,
  scheduled_run_count: 0,
  next_run_at: null,
  last_run_at: null,
  running: 0,
  claimed_at: null,
  dispatch_status: "idle",
  dispatch_attempts: 0,
  retry_at: null,
  last_error: null,
};

/** Sorts rows by the given order columns; callers pass only the columns the table has. */
export function orderBy(columns) {
  return (a, b) => {
    for (const column of columns) {
      const left = a[column];
      const right = b[column];
      if (left === right) continue;
      if (left === null || left === undefined) return -1;
      if (right === null || right === undefined) return 1;
      return left < right ? -1 : 1;
    }
    return 0;
  };
}

/** Puts sessions in insert order: a parent always precedes its children. */
export function parentsFirst(sessions) {
  const byId = new Map(sessions.map((session) => [session.id, session]));
  const depth = (session) => {
    let d = 0;
    for (let parent = byId.get(session.parent_id); parent; parent = byId.get(parent.parent_id)) d += 1;
    return d;
  };
  return [...sessions].sort((a, b) => depth(a) - depth(b));
}

/**
 * The newest version any session was written with. The migration ledger only
 * names versions that shipped a migration, so it is the fallback.
 */
export function detectAppVersion(db, schema) {
  if (tableExists(db, schema, "session")) {
    const row = db
      .prepare(`SELECT version FROM ${schema}.session WHERE version IS NOT NULL AND version <> '' ORDER BY time_updated DESC LIMIT 1`)
      .get();
    if (row) return row.version;
  }
  if (tableExists(db, schema, "schema_migration")) {
    const row = db
      .prepare(`SELECT app_version FROM ${schema}.schema_migration WHERE app_version IS NOT NULL ORDER BY time_applied DESC LIMIT 1`)
      .get();
    if (row) return row.app_version;
  }
  return null;
}

/** Compares dotted versions; anything unparseable compares as "unknown" (0) rather than blocking an import. */
export function compareVersions(a, b) {
  const parse = (version) => {
    const match = /^(\d+)\.(\d+)\.(\d+)/.exec(String(version ?? ""));
    return match ? match.slice(1).map(Number) : null;
  };
  const left = parse(a);
  const right = parse(b);
  if (!left || !right) return 0;
  for (let i = 0; i < 3; i += 1) if (left[i] !== right[i]) return left[i] - right[i];
  return 0;
}
