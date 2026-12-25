// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import { execFile } from "node:child_process";
import { mkdtemp, readdir, readFile, rm, stat } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { promisify } from "node:util";
import { ArchiveWriter, assertJsonSafe, assertTaskId } from "./archive.mjs";
import { UserError } from "./errors.mjs";
import { workspaceHash } from "./paths.mjs";
import { locateStores } from "./stores.mjs";
import { isTransferFile, openTransferFile, writeTransferFile } from "./transfer-file.mjs";
import {
  AUTOMATION_DEFINITION_COLUMNS,
  LEFT_BEHIND,
  RUNNING,
  TRANSCRIPT_TABLES,
  detectAppVersion,
  orderBy,
  parentsFirst,
} from "./tables.mjs";
import {
  openReadOnly,
  quoteIdent,
  rowsWhereIn,
  snapshotDatabase,
  tableColumns,
  tableExists,
} from "./sqlite.mjs";

const execFileAsync = promisify(execFile);

/** Group tables whose rows are scoped to exported tasks: [table, scoping column, value source]. */
const GROUP_TABLES = [
  ["task_group_members", "task_id", "taskIds"],
  ["task_group_admissions", "task_id", "taskIds"],
  ["task_group_workspace_bootstraps", "workspace_key", "workspaceKeys"],
  ["task_group_view_node_orders", "node_key", "nodeKeys"],
];

/**
 * Exports to a folder, or, when `out` ends in ".zcodetransfer", to the one file
 * the ZCode Transfer apps move between computers. Either way the result can read
 * back what was written, for the report.
 */
export async function runExport({ zcodeHome, out, metadataOnly = false, includeAutomations = false, force = false }) {
  const stores = locateStores(resolve(zcodeHome));
  for (const path of [stores.tasksIndex, stores.cliDb]) {
    if (!(await isFile(path))) throw new UserError(`ZCode database not found: ${path}`);
  }
  const target = resolve(out);
  const single = isTransferFile(target);
  const staging = await mkdtemp(join(tmpdir(), "zcode-export-"));
  // A transfer file is packed from a private folder, which goes away with the database snapshots.
  const outDir = single ? join(staging, "export") : target;
  try {
    if (single) await assertOutputFile(target, force);
    else await assertOutputDir(outDir, force);
    const indexSnapshot = await snapshotDatabase(stores.tasksIndex, join(staging, "tasks-index.sqlite"));
    const cliSnapshot = await snapshotDatabase(stores.cliDb, join(staging, "db.sqlite"));
    const index = openReadOnly(indexSnapshot);
    const cli = openReadOnly(cliSnapshot);
    try {
      const result = await buildArchive({ index, cli, stores, outDir, metadataOnly, includeAutomations });
      if (single) await writeTransferFile(outDir, target);
      return {
        ...result,
        outDir: target,
        transferFile: single,
        readJson: async (name) =>
          single
            ? JSON.parse((await (await openTransferFile(target)).readFile(name)).toString("utf8"))
            : JSON.parse(await readFile(join(outDir, name), "utf8")),
      };
    } finally {
      index.close();
      cli.close();
    }
  } finally {
    await rm(staging, { recursive: true, force: true });
  }
}

async function assertOutputFile(target, force) {
  if (!force && (await isFile(target))) {
    throw new UserError(`Output file exists: ${target}`, { detail: "Pass --force to overwrite it." });
  }
}

async function assertOutputDir(outDir, force) {
  const existing = await stat(outDir)
    .then((info) => (info.isDirectory() ? readdir(outDir) : null))
    .catch(() => []);
  if (existing === null) throw new UserError(`Output path exists and is not a directory: ${outDir}`);
  if (existing.length > 0 && !force) {
    throw new UserError(`Output directory is not empty: ${outDir}`, { detail: "Pass --force to write into it anyway." });
  }
}

async function buildArchive({ index, cli, stores, outDir, metadataOnly, includeAutomations }) {
  const warnings = [];
  const counts = { projects: 0, roots: 0, tasks: 0, sessions: 0, message: 0, part: 0, snapshots: 0, automations: 0 };
  const writer = new ArchiveWriter(outDir);
  const safe = (row, where) =>
    Object.fromEntries(Object.entries(row).map(([column, value]) => [column, assertJsonSafe(value, `${where}.${column}`)]));

  // ---- Projects and their roots -----------------------------------------------------------
  const projects = index
    .prepare("SELECT * FROM projects WHERE host_id = 'local' AND deleted = 0 ORDER BY position, created_at, project_id")
    .all()
    .map((row) => safe(row, "projects"));
  const projectIds = new Set(projects.map((project) => project.project_id));
  const roots = index
    .prepare("SELECT * FROM project_roots ORDER BY project_id, position")
    .all()
    .map((row) => safe(row, "project_roots"))
    .filter((root) => projectIds.has(root.project_id));
  const rootInfo = {};
  for (const rootPath of new Set(roots.map((root) => root.root_path))) {
    rootInfo[rootPath] = await describeRoot(rootPath);
  }
  counts.projects = projects.length;
  counts.roots = roots.length;

  // ---- Tasks ------------------------------------------------------------------------------
  const purgedTaskIds = new Set(
    tableExists(index, "main", "task_purge") ? index.prepare("SELECT task_id FROM task_purge").all().map((row) => row.task_id) : [],
  );
  const tasks = index
    .prepare(
      `SELECT * FROM tasks
       WHERE deleted = 0
         AND COALESCE(host_id, '') IN ('', 'local')
         AND COALESCE(cli_deleted, 0) = 0
         AND COALESCE(workspace_identity, '') NOT LIKE 'remote:%'
       ORDER BY created_at, task_id`,
    )
    .all()
    .map((row) => safe(row, "tasks"))
    .filter((task) => {
      if (purgedTaskIds.has(task.task_id)) return false;
      assertTaskId(task.task_id, "tasks table");
      return true;
    });

  let detached = 0;
  let wasRunning = 0;
  for (const task of tasks) {
    if (task.project_id && !projectIds.has(task.project_id)) {
      // Its project was removed from the sidebar or belongs to a remote host; the task stays reachable as uncategorized.
      task.project_id = null;
      detached += 1;
    }
    if (task.task_status === RUNNING) {
      task.task_status = null;
      task.meta_json = withoutRunningStatus(task.meta_json);
      wasRunning += 1;
    }
  }
  if (detached > 0) warnings.push(`${detached} task(s) belonged to removed or remote projects and are exported as uncategorized.`);
  if (wasRunning > 0) warnings.push(`${wasRunning} task(s) were running at export time and are exported as idle.`);
  counts.tasks = tasks.length;

  // ---- Groups -----------------------------------------------------------------------------
  const nodeKeys = new Set(tasks.map((task) => task.task_id));
  const groups = {
    task_groups: index.prepare("SELECT * FROM task_groups ORDER BY created_at, group_id").all().map((row) => safe(row, "task_groups")),
  };
  for (const group of groups.task_groups) nodeKeys.add(group.group_id);
  const scope = {
    taskIds: tasks.map((task) => task.task_id),
    workspaceKeys: [...new Set(tasks.map((task) => task.workspace_key))],
    nodeKeys: [...nodeKeys],
  };
  for (const [table, column, source] of GROUP_TABLES) {
    groups[table] = tableExists(index, "main", table) ? rowsWhereIn(index, "main", table, column, scope[source]) : [];
  }

  // ---- Session trees ----------------------------------------------------------------------
  const transcriptTables = TRANSCRIPT_TABLES.filter(({ table }) => tableExists(cli, "main", table));
  const leftBehindTotals = {};
  if (!metadataOnly) {
    for (const task of tasks) {
      const file = readSessionTree(cli, task.task_id, transcriptTables);
      if (!file) continue;
      counts.sessions += file.session.length;
      counts.message += file.message.length;
      counts.part += file.part.length;
      for (const [table, n] of Object.entries(file.leftBehind)) {
        leftBehindTotals[table] = (leftBehindTotals[table] ?? 0) + n;
      }
      await writer.writeJson(`sessions/${task.task_id}.json`, file, { compact: true });
    }
  }
  if (Object.keys(leftBehindTotals).length > 0) {
    warnings.push(
      `Not carried by this prototype: ${Object.entries(leftBehindTotals).map(([table, n]) => `${table}=${n}`).join(", ")} rows of workflow journals and usage records.`,
    );
  }
  if (!metadataOnly && tableExists(cli, "main", "session")) {
    const adopted = cli
      .prepare(
        `SELECT count(*) AS n FROM session
         WHERE (parent_id IS NULL OR parent_id = '')
           AND COALESCE(workspace_id, '') = ''
           AND id NOT IN (SELECT value FROM json_each(?))`,
      )
      .get(JSON.stringify(scope.taskIds)).n;
    if (adopted > 0) warnings.push(`${adopted} CLI session(s) have no task row and were not exported.`);
  }

  // ---- Imported-from-Claude snapshot files (conversation backups: not part of a metadata-only export) ----
  if (!metadataOnly) {
    for (const task of tasks) {
      for (const found of await findSnapshots(stores.sessionsDir, task)) {
        await writer.copy(`snapshots/${found.hash}/${found.name}`, found.path);
        counts.snapshots += 1;
      }
    }
  }

  // ---- Automations (opt-in) ---------------------------------------------------------------
  let automations = [];
  if (includeAutomations && tableExists(index, "main", "automations")) {
    const available = new Set(tableColumns(index, "main", "automations"));
    // A local workspace_key is its path: automations bind to a project root or to a task's workspace.
    const workspaceKeys = JSON.stringify([...new Set([...scope.workspaceKeys, ...Object.keys(rootInfo)])]);
    automations = index
      .prepare(
        `SELECT * FROM automations
         WHERE COALESCE(host_id, '') IN ('', 'local') AND workspace_key IN (SELECT value FROM json_each(?))`,
      )
      .all(workspaceKeys)
      .map((row) =>
        Object.fromEntries(
          AUTOMATION_DEFINITION_COLUMNS.filter((column) => available.has(column)).map((column) => [
            column,
            assertJsonSafe(row[column], `automations.${column}`),
          ]),
        ),
      );
    if (automations.length > 0) await writer.writeJson("automations.json", { automations });
  }
  counts.automations = automations.length;

  // ---- Index files and manifest -----------------------------------------------------------
  await writer.writeJson("projects.json", { projects, project_roots: roots, roots: rootInfo, groups });
  await writer.writeJson("tasks.json", { tasks });
  const manifest = await writer.finish({
    createdAt: new Date().toISOString(),
    appVersion: detectAppVersion(cli, "main"),
    platform: process.platform,
    dataRoot: stores.dataRoot,
    schema: {
      tasksIndexMigrations: migrationIds(index, "schema_migration"),
      tasksSchemaMigrations: migrationIds(index, "tasks_schema_migration"),
      cliMigrations: migrationIds(cli, "schema_migration"),
    },
    options: { transcripts: !metadataOnly, automations: includeAutomations },
    counts,
    warnings,
  });
  return { outDir, manifest };
}

function migrationIds(db, table) {
  return tableExists(db, "main", table) ? db.prepare(`SELECT id FROM ${quoteIdent(table)} ORDER BY id`).all().map((row) => row.id) : [];
}

/** Records whether a project root still exists and which git remote it has, for matching on the new machine. */
async function describeRoot(rootPath) {
  if (!(await isDirectory(rootPath))) return { exists: false, gitRemote: null };
  try {
    const { stdout } = await execFileAsync("git", ["-C", rootPath, "remote", "get-url", "origin"], { timeout: 5000 });
    return { exists: true, gitRemote: stdout.trim() || null };
  } catch {
    return { exists: true, gitRemote: null };
  }
}

function withoutRunningStatus(metaJson) {
  try {
    const meta = JSON.parse(metaJson);
    if (meta && typeof meta === "object" && meta.status === RUNNING) delete meta.status;
    return JSON.stringify(meta);
  } catch {
    return metaJson;
  }
}

function readSessionTree(cli, taskId, transcriptTables) {
  // The task's session plus every descendant: subagent and workflow children have no task row of their own.
  const queried = cli
    .prepare(
      `WITH RECURSIVE tree(id) AS (
         SELECT id FROM session WHERE id = ?
         UNION
         SELECT session.id FROM session JOIN tree ON session.parent_id = tree.id
       )
       SELECT session.* FROM session JOIN tree ON tree.id = session.id`,
    )
    .all(taskId);
  if (queried.length === 0) return null;
  const session = parentsFirst(queried);

  // Rows are written grouped by session, parents first, so the file reads as a conversation.
  const file = { taskId, session, leftBehind: {} };
  const sessionIds = session.map((row) => row.id);
  const rank = new Map(sessionIds.map((id, index) => [id, index]));
  for (const { table, order } of transcriptTables) {
    const available = new Set(tableColumns(cli, "main", table));
    const withinSession = orderBy(order.filter((column) => available.has(column)));
    const rows = rowsWhereIn(cli, "main", table, "session_id", sessionIds);
    rows.sort((a, b) => rank.get(a.session_id) - rank.get(b.session_id) || withinSession(a, b));
    file[table] = rows.map((row) =>
      Object.fromEntries(Object.entries(row).map(([column, value]) => [column, assertJsonSafe(value, `${table}.${column}`)])),
    );
  }
  for (const [table, columns] of LEFT_BEHIND) {
    if (!tableExists(cli, "main", table)) continue;
    const n = columns.reduce((sum, column) => sum + rowsWhereIn(cli, "main", table, column, sessionIds).length, 0);
    if (n > 0) file.leftBehind[table] = n;
  }
  return file;
}

async function findSnapshots(sessionsDir, task) {
  const names = [`${task.task_id}.json`, `${task.task_id}.deleted.json`];
  const expected = workspaceHash(task.workspace_path, task.workspace_identity);
  const hashes = [expected];
  // Older layouts may have hashed the workspace differently; fall back to a one-level scan.
  for (const entry of await readdir(sessionsDir).catch(() => [])) if (entry !== expected) hashes.push(entry);
  const found = [];
  for (const hash of hashes) {
    for (const name of names) {
      const path = join(sessionsDir, hash, name);
      if (await isFile(path)) found.push({ hash, name, path });
    }
    if (found.length > 0) break;
  }
  return found;
}

async function isFile(path) {
  return stat(path).then((info) => info.isFile(), () => false);
}

async function isDirectory(path) {
  return stat(path).then((info) => info.isDirectory(), () => false);
}
