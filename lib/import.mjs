// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import { randomUUID } from "node:crypto";
import { execFile } from "node:child_process";
import { lstat, mkdir, readFile, readlink, stat, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { promisify } from "node:util";
import { assertTaskId, openArchive, sha256 } from "./archive.mjs";
import { UserError } from "./errors.mjs";
import { createPathMapper, projectIdFromDirectory, workspaceHash, workspaceKey } from "./paths.mjs";
import { locateStores } from "./stores.mjs";
import {
  AUTOMATION_PAUSED,
  OWNERSHIP_DECIDED,
  RUNNING,
  TRANSCRIPT_TABLES,
  compareVersions,
  detectAppVersion,
  orderBy,
  parentsFirst,
} from "./tables.mjs";
import { insertRow, intersectColumns, lookup, rowsWhereIn, snapshotDatabase, tableColumns, tableExists, updateRow } from "./sqlite.mjs";

const execFileAsync = promisify(execFile);

/** `tasks` columns this tool either sets itself or knows to be portable. Anything else is carried as-is and reported. */
const KNOWN_TASK_COLUMNS = new Set([
  "workspace_key", "workspace_path", "workspace_identity", "task_id", "title", "title_overridden", "task_status",
  "provider", "mode", "model", "migration_source", "forked_from_task_id", "created_at", "updated_at", "unread_at",
  "last_unread_at", "pinned", "archived", "unarchived_at", "deleted", "meta_json", "searchable_text",
  "cron_automation_id", "off_peak_task_id", "host_id", "root_path", "project_id", "execution_directories",
  "sort_order", "handoff_pending", "worktree_root",
]);

const GROUP_TABLES = ["task_groups", "task_group_members", "task_group_admissions", "task_group_workspace_bootstraps", "task_group_view_node_orders"];

/** The columns that identify a row of each group table, i.e. what makes re-importing it a no-op. */
const GROUP_KEYS = {
  task_groups: ["group_id"],
  task_group_view_node_orders: ["node_type", "node_key"],
  task_group_members: ["workspace_key", "task_id"],
  task_group_admissions: ["workspace_key", "task_id"],
  task_group_workspace_bootstraps: ["workspace_key"],
};

/**
 * `tasks` columns the target database assigns itself: the trigger
 * `task_organization_revisions_insert` overwrites them on every insert.
 */
const TARGET_ASSIGNED_TASK_COLUMNS = ["pinned_revision", "archived_revision"];

/**
 * Plans (and with `apply`, performs) the merge of an export into a ZCode data root.
 * `hooks` exists for tests to fail the run between write phases.
 */
export async function runImport({
  archive: archiveDir,
  // How to name the archive in what goes wrong, where its path is not how the person knows it.
  archiveName,
  zcodeHome,
  map = [],
  apply = false,
  allowRunning = false,
  allowUnresolved = false,
  allowedUnresolved = [],
  allowNewerSource = false,
  runningMarkers = defaultRunningMarkers(),
  runningProbes = defaultRunningProbes(),
  hooks = {},
}) {
  const archive = await openArchive(expandHome(archiveDir), archiveName);
  const stores = locateStores(expandHome(zcodeHome));
  for (const path of [stores.tasksIndex, stores.cliDb]) {
    if (!(await isFile(path))) {
      throw new UserError(`ZCode database not found: ${path}`, {
        detail: "Start ZCode once on this computer so it creates its databases, then import.",
      });
    }
  }
  if (apply && !allowRunning && (await isAppRunning(runningMarkers, runningProbes))) {
    throw new UserError("ZCode appears to be running.", {
      detail: "Quit ZCode before importing: the importer must be the only writer. Or pass --allow-running.",
    });
  }

  // One connection over both databases: the whole import commits or rolls back together.
  const db = new DatabaseSync(stores.tasksIndex, { readOnly: !apply });
  try {
    if (!apply) db.exec("PRAGMA query_only = ON");
    db.prepare("ATTACH DATABASE ? AS cli").run(stores.cliDb);
    const ctx = { db, archive, stores, hooks, now: Date.now() };
    const plan = await buildPlan({ ...ctx, map, allowNewerSource, allowUnresolved, allowedUnresolved });
    if (!apply || plan.blocked) return { applied: false, plan, archive, stores };
    if (plan.writes === 0) return { applied: true, plan, archive, stores, noop: true };

    const backupDir = await backupTargets(stores, archive);
    applyPlan({ ...ctx, plan });
    plan.counts.snapshots = await publishSnapshots({ ...ctx, plan });
    const result = { applied: true, plan, archive, stores, backupDir };
    await writeFile(join(backupDir, "import-report.json"), `${JSON.stringify(summarize(result), null, 2)}\n`);
    return result;
  } finally {
    db.close();
  }
}

// ------------------------------------------------------------------------------------------
// Plan
// ------------------------------------------------------------------------------------------

async function buildPlan({ db, archive, stores, map, allowNewerSource, allowUnresolved, allowedUnresolved, now }) {
  const warnings = [...archive.warnings];
  const unresolved = [];
  const passthroughColumns = new Set();
  const droppedColumns = {};
  const counts = {
    projectsCreated: 0,
    projectsMerged: 0,
    tasksImported: 0,
    tasksExisting: 0,
    tasksPurged: 0,
    sessionsImported: 0,
    sessionsExisting: 0,
    messages: 0,
    parts: 0,
    inputsWithNewIds: 0,
    projectsRepointed: 0,
    tasksRepointed: 0,
    sessionsRepointed: 0,
    groupRows: 0,
    automations: 0,
    snapshots: 0,
  };

  // ---- Archive contents -------------------------------------------------------------------
  const projectsDoc = await archive.readJson("projects.json");
  const tasks = (await archive.readJson("tasks.json")).tasks ?? [];
  for (const task of tasks) assertTaskId(task.task_id, "tasks.json");
  const sessionFiles = new Map();
  for (const relPath of archive.listFiles("sessions/")) {
    const taskId = basename(relPath, ".json");
    assertTaskId(taskId, "export sessions/");
    sessionFiles.set(taskId, await archive.readJson(relPath));
  }
  const automations = archive.listFiles("automations.json").length > 0
    ? (await archive.readJson("automations.json")).automations ?? []
    : [];
  const groups = projectsDoc.groups ?? {};

  // ---- Target schema and version ----------------------------------------------------------
  const columns = checkTargetSchema(db, { hasTranscripts: sessionFiles.size > 0, hasAutomations: automations.length > 0 });
  const sourceVersion = archive.manifest.appVersion;
  const targetVersion = detectAppVersion(db, "cli");
  if (!allowNewerSource && compareVersions(sourceVersion, targetVersion) > 0) {
    throw new UserError(`The export was made with ZCode ${sourceVersion}, which is newer than ZCode ${targetVersion} on this computer.`, {
      detail: "Upgrade ZCode on this computer first. --allow-newer-source imports anyway, in a direction that is not supported.",
    });
  }

  // ---- Path maps: explicit, data root, then git-remote matching ---------------------------
  const exists = createExistsCache();
  const maps = map.map(parseMapOption);
  if (archive.manifest.dataRoot && resolve(archive.manifest.dataRoot) !== stores.dataRoot) {
    maps.push({ from: resolve(archive.manifest.dataRoot), to: stores.dataRoot, reason: "data root" });
  }
  let mapper = createPathMapper(maps);

  const targetProjects = readTargetProjects(db);
  const remoteOf = createRemoteCache();
  for (const root of projectsDoc.project_roots ?? []) {
    if (await exists(mapper(root.root_path))) continue;
    const remote = projectsDoc.roots?.[root.root_path]?.gitRemote;
    if (!remote) continue;
    const candidates = [];
    for (const project of targetProjects) {
      for (const rootPath of project.roots) {
        if ((await exists(rootPath)) && (await remoteOf(rootPath)) === remote) candidates.push(rootPath);
      }
    }
    if (candidates.length === 1) {
      maps.push({ from: root.root_path, to: candidates[0], reason: "same git remote" });
    } else if (candidates.length > 1) {
      warnings.push(`${candidates.length} folders on this computer share the git remote of ${root.root_path}; add --map to choose one.`);
    }
  }
  mapper = createPathMapper(maps);

  // ---- Projects: match by folders, never overwrite ----------------------------------------
  const byPrimary = new Map(targetProjects.filter((project) => project.primary).map((project) => [project.primary, project]));
  const liveNames = new Set(targetProjects.map((project) => project.row.name));
  const usedIds = new Set(db.prepare("SELECT project_id FROM projects").all().map((row) => row.project_id));
  const projectIdMap = new Map();
  const primaryBySourceProject = new Map();
  const rootsByProject = new Map();
  for (const root of projectsDoc.project_roots ?? []) {
    if (!rootsByProject.has(root.project_id)) rootsByProject.set(root.project_id, []);
    rootsByProject.get(root.project_id).push(root);
  }

  const projects = [];
  for (const project of projectsDoc.projects ?? []) {
    const originalRoots = [...(rootsByProject.get(project.project_id) ?? [])].sort((a, b) => a.position - b.position);
    for (const root of originalRoots) {
      const mapped = mapper(root.root_path);
      if (!(await exists(mapped))) {
        unresolved.push({ label: `folder of project "${project.name}"`, original: root.root_path, mapped });
      }
    }
    const roots = originalRoots.map((root) => ({ ...root, root_path: mapper(root.root_path) }));
    const primary = (roots.find((root) => root.is_primary) ?? roots[0])?.root_path ?? null;
    // A project on this computer with the file's own project id is that project, brought over by an earlier import
    // of this file: ids are minted once, when a project is made. It is never imported a second time. A folder of it
    // that is not on this computer is pointed at the one found now.
    const earlier = targetProjects.find((entry) => entry.row.project_id === project.project_id);
    if (earlier) {
      const moves = [];
      for (const path of earlier.roots) {
        const to = mapper(path);
        if (!(await exists(path)) && to !== path && (await exists(to))) moves.push({ from: path, to });
      }
      projectIdMap.set(project.project_id, earlier.row.project_id);
      primaryBySourceProject.set(project.project_id, moves.find((move) => move.from === earlier.primary)?.to ?? earlier.primary);
      if (moves.length > 0) {
        counts.projectsRepointed += 1;
        projects.push({ action: "repoint", name: earlier.row.name, id: earlier.row.project_id, roots, moves });
        continue;
      }
      // As a project matched by its folder does, it gains the folders it lacks; only ones that are here.
      const have = new Set(earlier.roots);
      const addRoots = [];
      for (const root of roots) {
        if (!have.has(root.root_path) && (await exists(root.root_path))) addRoots.push({ ...root, is_primary: 0 });
      }
      counts.projectsMerged += 1;
      projects.push({ action: "merge", name: earlier.row.name, id: earlier.row.project_id, roots: earlier.roots, addRoots });
      continue;
    }
    const existing = primary ? byPrimary.get(primary) : undefined;
    if (existing) {
      projectIdMap.set(project.project_id, existing.row.project_id);
      primaryBySourceProject.set(project.project_id, existing.primary);
      const have = new Set(existing.roots);
      counts.projectsMerged += 1;
      projects.push({
        action: "merge",
        name: existing.row.name,
        id: existing.row.project_id,
        roots: existing.roots,
        addRoots: roots.filter((root) => !have.has(root.root_path)).map((root) => ({ ...root, is_primary: 0 })),
      });
      continue;
    }
    const id = project.project_id && !usedIds.has(project.project_id) ? project.project_id : randomUUID();
    usedIds.add(id);
    const name = uniqueName(project.name, liveNames);
    liveNames.add(name);
    projectIdMap.set(project.project_id, id);
    primaryBySourceProject.set(project.project_id, primary);
    counts.projectsCreated += 1;
    projects.push({ action: "create", name, renamed: name !== project.name, id, source: project, roots });
  }

  // ---- Tasks and their session trees ------------------------------------------------------
  const existingTasks = new Map(
    db.prepare("SELECT * FROM tasks WHERE COALESCE(host_id, '') IN ('', 'local')").all().map((row) => [row.task_id, row]),
  );
  const existingTaskIds = new Set(existingTasks.keys());
  const purgedTaskIds = new Set(
    tableExists(db, "main", "task_purge") ? db.prepare("SELECT task_id FROM task_purge").all().map((row) => row.task_id) : [],
  );
  const allSessionIds = [...sessionFiles.values()].flatMap((file) => (file.session ?? []).map((session) => session.id));
  const existingSessions = new Map(rowsWhereIn(db, "cli", "session", "id", allSessionIds).map((row) => [row.id, row]));
  const existingSessionIds = new Set(existingSessions.keys());
  const purgedSessionIds = new Set(
    tableExists(db, "cli", "session_purge") ? db.prepare("SELECT session_id FROM session_purge").all().map((row) => row.session_id) : [],
  );
  // ZCode names the notice of a finished background task from a counter that starts again at 1 with every launch
  // (`runtime_command_6`), so every computer has such ids, each for one of its own conversations. An input of the
  // file whose id is taken here comes in under a new one (`inputIdAssigner`).
  const inputIdForTarget = columns.transcripts.session_input ? inputIdAssigner(db) : null;
  const automationIds = new Set(automations.map((automation) => automation.automation_id));

  const placements = new Map();
  const taskPlan = [];
  const sessionPlan = [];
  const pathOptions = { mapper, exists, warnings };
  for (const task of tasks) {
    const file = sessionFiles.get(task.task_id);
    const identity = nonEmpty(task.workspace_identity) ? task.workspace_identity : null;
    // A worktree task cannot keep its worktree: the directory does not exist here. It becomes an ordinary task of its repository.
    const demote = nonEmpty(task.worktree_root);
    const ownerPath = (file?.session ?? []).map((session) => session.owner_project_path).find(nonEmpty);
    const repoPath = ownerPath ? mapper(ownerPath) : (primaryBySourceProject.get(task.project_id) ?? null);
    const workspacePath = demote && repoPath ? repoPath : mapper(task.workspace_path);
    const placement = { workspacePath, identity, key: workspaceKey(workspacePath, identity), demote, repoPath };
    placements.set(task.task_id, placement);

    if (existingTaskIds.has(task.task_id)) {
      // A task an earlier import left without a folder on this computer is pointed at the folder, now that it is here.
      const current = existingTasks.get(task.task_id);
      const changes = (await exists(current.workspace_path)) ? null : await taskPathChanges(current, { ...pathOptions, placement, targetColumns: columns.tasks });
      if (changes) {
        const sessions = [];
        for (const session of file?.session ?? []) {
          if (!existingSessions.has(session.id) || purgedSessionIds.has(session.id)) continue;
          const sessionChanges = await sessionPathChanges(existingSessions.get(session.id), { ...pathOptions, placement, targetColumns: columns.session });
          if (sessionChanges) sessions.push({ id: session.id, changes: sessionChanges });
        }
        counts.tasksRepointed += 1;
        counts.sessionsRepointed += sessions.length;
        taskPlan.push({ action: "repoint", taskId: task.task_id, title: current.title, changes, sessions });
        continue;
      }
      // What is already here stays where it is: its group rows are keyed by where the task is on this computer,
      // not by where the file would put it.
      const identityHere = nonEmpty(current.workspace_identity) ? current.workspace_identity : null;
      placements.set(task.task_id, {
        workspacePath: current.workspace_path,
        identity: identityHere,
        key: typeof current.workspace_key === "string" ? current.workspace_key : workspaceKey(current.workspace_path, identityHere),
        demote: false,
        repoPath: null,
      });
      counts.tasksExisting += 1;
      taskPlan.push({ action: "skip", reason: "exists", taskId: task.task_id, title: task.title });
      continue;
    }
    if (purgedTaskIds.has(task.task_id)) {
      counts.tasksPurged += 1;
      taskPlan.push({ action: "skip", reason: "purged", taskId: task.task_id, title: task.title });
      continue;
    }

    const row = buildTaskRow(task, { placement, mapper, projectIdMap, automationIds, warnings });
    if (!(await exists(row.workspace_path))) {
      unresolved.push({ label: `folder of task "${task.title}"`, original: task.workspace_path, mapped: row.workspace_path });
    }
    const taskColumns = intersectColumns(row, columns.tasks);
    for (const column of taskColumns.kept) if (!KNOWN_TASK_COLUMNS.has(column)) passthroughColumns.add(column);
    if (taskColumns.dropped.length > 0) droppedColumns.tasks = taskColumns.dropped;

    const sessions = [];
    if (file) {
      for (const session of parentsFirst(file.session ?? [])) {
        assertTaskId(session.id, `sessions of task ${task.task_id}`);
        const skip = (reason) => {
          if (reason === "exists") counts.sessionsExisting += 1;
          sessions.push({ id: session.id, action: "skip", reason });
        };
        if (existingSessionIds.has(session.id)) {
          skip("exists");
          continue;
        }
        // session_purge_* triggers abort these inserts; honour the deletion instead of failing the import.
        if (purgedSessionIds.has(session.id)) {
          skip("purged");
          continue;
        }
        if (purgedSessionIds.has(session.parent_id)) {
          skip("parent purged");
          continue;
        }
        const sessionRow = buildSessionRow(session, { placement, mapper });
        if (!(await exists(sessionRow.directory))) {
          unresolved.push({ label: `session folder of task "${task.title}"`, original: session.directory, mapped: sessionRow.directory });
        }
        const entry = { id: session.id, action: "insert", row: sessionRow, kept: intersectColumns(sessionRow, columns.session).kept, tables: [] };
        for (const { table, order } of TRANSCRIPT_TABLES) {
          const targetColumns = columns.transcripts[table];
          if (!targetColumns) continue;
          const rows = (file[table] ?? [])
            .filter((part) => part.session_id === session.id)
            .sort(orderBy(order.filter((column) => targetColumns.includes(column))));
          if (rows.length === 0) continue;
          let written = rows;
          if (inputIdForTarget && table === "session_input") {
            written = rows.map((row) => inputIdForTarget(row, session.id));
            counts.inputsWithNewIds += written.filter((row, at) => row !== rows[at]).length;
          }
          entry.tables.push({ table, kept: intersectColumns(rows[0], targetColumns).kept, rows: written });
          if (table === "message") counts.messages += rows.length;
          if (table === "part") counts.parts += rows.length;
        }
        sessions.push(entry);
        sessionPlan.push(entry);
        counts.sessionsImported += 1;
      }
    }
    counts.tasksImported += 1;
    taskPlan.push({ action: "insert", taskId: task.task_id, title: task.title, row, kept: taskColumns.kept, sessions });
  }
  if (counts.inputsWithNewIds > 0) {
    warnings.push(
      `${counts.inputsWithNewIds} session_input row(s) have an id this computer already has for another conversation, and are imported under new ids.`,
    );
  }

  // ---- Groups: only for tasks that are (or become) present --------------------------------
  const presentTaskIds = new Set(taskPlan.filter((task) => task.reason !== "purged").map((task) => task.taskId));
  const keyByWorkspace = new Map();
  for (const task of tasks) {
    if (presentTaskIds.has(task.task_id)) keyByWorkspace.set(task.workspace_key, placements.get(task.task_id).key);
  }
  const rekey = (row) => {
    const placement = placements.get(row.task_id);
    return { ...row, workspace_key: placement.key, workspace_path: placement.workspacePath };
  };
  // A group row names its task by the task's workspace key, so it follows a task that is pointed at a new folder
  // instead of a second row being written beside it.
  const repointedIds = new Set(taskPlan.filter((task) => task.action === "repoint").map((task) => task.taskId));
  const groupMoves = [];
  for (const table of ["task_group_members", "task_group_admissions"]) {
    if (repointedIds.size === 0 || !tableExists(db, "main", table)) continue;
    const statement = db.prepare(`SELECT * FROM ${table} WHERE task_id = ?`);
    for (const taskId of repointedIds) {
      const placement = placements.get(taskId);
      for (const row of statement.all(taskId)) {
        const changes = { workspace_key: placement.key };
        if (table === "task_group_members") changes.workspace_path = placement.workspacePath;
        for (const column of Object.keys(changes)) if (changes[column] === row[column]) delete changes[column];
        if (Object.keys(changes).length > 0) groupMoves.push({ table, taskId, from: row.workspace_key, changes });
      }
    }
  }
  const groupIds = new Set((groups.task_groups ?? []).map((group) => group.group_id));
  const groupRows = {
    task_groups: groups.task_groups ?? [],
    task_group_view_node_orders: (groups.task_group_view_node_orders ?? []).filter((row) => groupIds.has(row.node_key) || presentTaskIds.has(row.node_key)),
    task_group_members: (groups.task_group_members ?? []).filter((row) => presentTaskIds.has(row.task_id) && !repointedIds.has(row.task_id)).map(rekey),
    task_group_admissions: (groups.task_group_admissions ?? []).filter((row) => presentTaskIds.has(row.task_id) && !repointedIds.has(row.task_id)).map(rekey),
    task_group_workspace_bootstraps: (groups.task_group_workspace_bootstraps ?? [])
      .filter((row) => keyByWorkspace.has(row.workspace_key))
      .map((row) => ({ ...row, workspace_key: keyByWorkspace.get(row.workspace_key) })),
  };
  // Rows already on this computer are left alone; everything else is inserted with a plain INSERT,
  // so a constraint violation fails the import instead of quietly dropping a row.
  const groupPlan = [];
  for (const table of GROUP_TABLES) {
    const candidates = groupRows[table];
    if (candidates.length === 0) continue;
    if (!tableExists(db, "main", table)) {
      warnings.push(`This ZCode has no ${table} table; ${candidates.length} row(s) are dropped.`);
      continue;
    }
    const key = GROUP_KEYS[table];
    const existing = new Set(db.prepare(`SELECT ${key.join(", ")} FROM ${table}`).all().map((row) => JSON.stringify(key.map((column) => row[column]))));
    const fresh = candidates.filter((row) => !existing.has(JSON.stringify(key.map((column) => row[column]))));
    const targetColumns = tableColumns(db, "main", table);
    groupPlan.push({ table, kept: intersectColumns(fresh[0] ?? {}, targetColumns).kept, rows: fresh });
    counts.groupRows += fresh.length;
  }

  // ---- Automations: definition only, paused ------------------------------------------------
  const existingAutomationIds = new Set(db.prepare("SELECT automation_id FROM automations").all().map((row) => row.automation_id));
  const automationColumns = tableColumns(db, "main", "automations");
  const automationPlan = automations.map((automation) => {
    const row = { ...automation, ...AUTOMATION_PAUSED, updated_at: now };
    row.workspace_path = mapper(automation.workspace_path);
    row.workspace_key = workspaceKey(row.workspace_path, automation.workspace_identity ?? null);
    row.additional_directories = mapJsonArray(automation.additional_directories, mapper);
    row.project_id = nonEmpty(automation.project_id) ? (projectIdMap.get(automation.project_id) ?? null) : (automation.project_id ?? null);
    row.host_id = "local";
    const existingRow = existingAutomationIds.has(automation.automation_id);
    if (!existingRow) counts.automations += 1;
    return {
      action: existingRow ? "skip" : "insert",
      reason: existingRow ? "exists" : undefined,
      row,
      kept: intersectColumns(row, automationColumns).kept,
    };
  });

  // ---- Outcome ----------------------------------------------------------------------------
  const unresolvedByPath = new Map();
  for (const entry of unresolved) if (!unresolvedByPath.has(entry.mapped)) unresolvedByPath.set(entry.mapped, entry);
  const uniqueUnresolved = [...unresolvedByPath.values()];
  if (uniqueUnresolved.length > 0) {
    warnings.push(`${uniqueUnresolved.length} path(s) do not exist on this computer. Add --map OLD=NEW for each, or pass --allow-unresolved to keep the old paths.`);
  }
  return {
    maps,
    projects,
    tasks: taskPlan,
    sessions: sessionPlan,
    placements,
    presentTaskIds,
    groups: groupPlan,
    groupMoves,
    automations: automationPlan,
    // Rows an --apply would write. Zero means there is nothing to back up for.
    writes:
      projects.filter((project) => project.action === "create" || (project.action === "repoint" ? project.moves : project.addRoots).length > 0).length +
      sessionPlan.length +
      counts.tasksImported +
      counts.groupRows +
      counts.automations +
      // …and what it points at a folder that has arrived since.
      counts.projectsRepointed +
      counts.tasksRepointed +
      counts.sessionsRepointed +
      groupMoves.length,
    unresolved: uniqueUnresolved,
    // `allowedUnresolved` names mapped paths the user agreed to bring over as they are, though they do not exist here.
    blocked: uniqueUnresolved.some((entry) => !allowedUnresolved.includes(entry.mapped)) && !allowUnresolved,
    passthroughColumns: [...passthroughColumns].sort(),
    droppedColumns,
    warnings,
    sourceVersion,
    targetVersion,
    counts,
  };
}

function checkTargetSchema(db, { hasTranscripts, hasAutomations }) {
  const require = (schema, table, required) => {
    if (!tableExists(db, schema, table)) {
      throw new UserError(`This ZCode has no ${table} table in its ${schema === "cli" ? "session" : "task index"} database.`, {
        detail: "It is too old for this export. Upgrade ZCode on this computer, start it once, then import.",
      });
    }
    const have = new Set(tableColumns(db, schema, table));
    const missing = required.filter((column) => !have.has(column));
    if (missing.length > 0) {
      throw new UserError(`This ZCode's ${table} table lacks ${missing.join(", ")}.`, {
        detail: "It is too old for this export. Upgrade ZCode on this computer, start it once, then import.",
      });
    }
  };
  require("main", "hosts", ["host_id"]);
  require("main", "projects", ["project_id", "host_id", "name", "position", "deleted", "created_at", "updated_at"]);
  require("main", "project_roots", ["project_id", "root_path", "position"]);
  require("main", "tasks", ["workspace_key", "workspace_path", "task_id", "title", "created_at", "updated_at", "meta_json"]);
  const transcripts = {};
  if (hasTranscripts) {
    require("cli", "session", ["id", "directory"]);
    require("cli", "message", ["id", "session_id", "data"]);
    require("cli", "part", ["id", "message_id", "session_id", "data"]);
  }
  for (const { table } of TRANSCRIPT_TABLES) {
    transcripts[table] = tableExists(db, "cli", table) ? tableColumns(db, "cli", table) : null;
  }
  if (hasAutomations) require("main", "automations", ["automation_id", "workspace_key", "workspace_path", "enabled"]);
  return { tasks: tableColumns(db, "main", "tasks"), session: tableColumns(db, "cli", "session"), transcripts };
}

function parseMapOption(entry) {
  const separator = entry.indexOf("=");
  if (separator <= 0 || separator === entry.length - 1) throw new UserError(`--map expects OLD=NEW, got "${entry}".`);
  return { from: expandHome(entry.slice(0, separator)), to: expandHome(entry.slice(separator + 1)), reason: "--map" };
}

function buildTaskRow(task, { placement, mapper, projectIdMap, automationIds, warnings }) {
  // Start from the exported row so columns this tool does not know about travel untouched.
  const row = { ...task };
  const { workspacePath, demote, repoPath } = placement;
  row.workspace_path = workspacePath;
  row.workspace_key = placement.key;
  row.root_path = demote && repoPath ? repoPath : mapper(nonEmpty(task.root_path) ? task.root_path : task.workspace_path);
  row.execution_directories = demote ? null : mapJsonArray(task.execution_directories, mapper);
  row.worktree_root = null;
  row.host_id = "local";
  row.project_id = nonEmpty(task.project_id) ? (projectIdMap.get(task.project_id) ?? null) : (task.project_id ?? null);
  // Only OWNERSHIP_DECIDED survives. DELETE and TITLE bits are intents the reconciler would replay against the imported session.
  row.handoff_pending = row.project_id ? OWNERSHIP_DECIDED : (Number(task.handoff_pending) || 0) & OWNERSHIP_DECIDED;
  row.cron_automation_id = nonEmpty(task.cron_automation_id) && automationIds.has(task.cron_automation_id) ? task.cron_automation_id : null;
  row.off_peak_task_id = null;
  row.meta_json = rewriteMeta(task.meta_json, { mapper, workspacePath, taskId: task.task_id, warnings });
  for (const column of TARGET_ASSIGNED_TASK_COLUMNS) delete row[column];
  return row;
}

/**
 * Decides the id each `session_input` row is written under: its own, unless this computer already has it for
 * another conversation. A new id keeps the old one and names its conversation, so that the row can be traced back
 * and its id is not easily taken again; should it be, a number is added until the id is free. Ids given out here
 * are remembered, so that no row after them takes one. Nothing an import writes refers to an input's id:
 * `session_target`, the one table with such a column, is not carried.
 */
function inputIdAssigner(db) {
  const onTarget = lookup(db, "cli", "session_input", "id");
  const given = new Set();
  return (row, sessionId) => {
    if (typeof row.id !== "string" || !onTarget(row.id)) return row;
    let id = `${row.id}:${sessionId}`;
    for (let n = 2; onTarget(id) || given.has(id); n += 1) id = `${row.id}:${sessionId}:${n}`;
    given.add(id);
    return { ...row, id };
  };
}

/**
 * The columns of a task already on this computer that change when it is pointed at its folder: only those that
 * hold a path; everything else about the task stays as this computer has it. Null when the folder this import has
 * for the task is not here, or is the one the task already has.
 */
async function taskPathChanges(current, { placement, mapper, exists, warnings, targetColumns }) {
  const { workspacePath, demote, repoPath } = placement;
  if (workspacePath === current.workspace_path || !(await exists(workspacePath))) return null;
  const changes = {};
  const set = (column, value) => {
    if (value !== current[column]) changes[column] = value;
  };
  set("workspace_path", workspacePath);
  set("workspace_key", placement.key);
  set("root_path", demote && repoPath ? repoPath : mapper(nonEmpty(current.root_path) ? current.root_path : current.workspace_path));
  set("execution_directories", demote ? null : mapJsonArray(current.execution_directories, mapper));
  set("meta_json", rewriteMeta(current.meta_json, { mapper, workspacePath, taskId: current.task_id, warnings }));
  const { kept } = intersectColumns(changes, targetColumns);
  return kept.length > 0 ? Object.fromEntries(kept.map((column) => [column, changes[column]])) : null;
}

/** The same for a conversation of that task. */
async function sessionPathChanges(current, { placement, mapper, exists, targetColumns }) {
  if (await exists(current.directory)) return null;
  const row = buildSessionRow(current, { placement, mapper });
  if (!(await exists(row.directory))) return null;
  const changes = {};
  for (const column of ["directory", "path", "owner_project_path", "project_id"]) {
    if (row[column] !== current[column] && targetColumns.includes(column)) changes[column] = row[column];
  }
  return Object.keys(changes).length > 0 ? changes : null;
}

function buildSessionRow(session, { placement, mapper }) {
  const row = { ...session };
  const { demote, repoPath } = placement;
  if (demote && repoPath) {
    row.directory = repoPath;
    if (session.path !== undefined) row.path = repoPath;
    if (session.owner_project_path !== undefined) row.owner_project_path = repoPath;
  } else {
    if (session.directory !== undefined) row.directory = mapper(session.directory);
    if (session.path !== undefined) row.path = mapper(session.path);
    if (session.owner_project_path !== undefined) row.owner_project_path = mapper(session.owner_project_path);
  }
  const moved = ["directory", "path", "owner_project_path"].some((column) => session[column] !== undefined && row[column] !== session[column]);
  const basis = nonEmpty(row.owner_project_path) ? row.owner_project_path : row.directory;
  // project_id is a slug of the owning directory; it must follow the directory or the session stops matching its workspace.
  if (typeof row.project_id === "string" && typeof basis === "string" && (moved || !row.project_id)) {
    row.project_id = projectIdFromDirectory(basis);
  }
  return row;
}

function rewriteMeta(metaJson, { mapper, workspacePath, taskId, warnings }) {
  if (typeof metaJson !== "string" || metaJson.trim() === "") return metaJson;
  let meta;
  try {
    meta = JSON.parse(metaJson);
  } catch {
    warnings.push(`meta_json of task ${taskId} is not valid JSON; kept as is.`);
    return metaJson;
  }
  if (!meta || typeof meta !== "object" || Array.isArray(meta)) return metaJson;
  if (typeof meta.workspacePath === "string") meta.workspacePath = workspacePath;
  const files = meta.changeSummary?.files;
  if (Array.isArray(files)) {
    for (const file of files) if (file && typeof file.path === "string") file.path = mapper(file.path);
  }
  if (meta.status === RUNNING) delete meta.status;
  // Nothing is waiting for an answer on the machine the task was exported from.
  delete meta.pendingInteraction;
  return JSON.stringify(meta);
}

/** Rewrites each element of a JSON array of paths; anything that is not that stays as it was. */
function mapJsonArray(value, mapper) {
  if (typeof value !== "string" || value.trim() === "") return value;
  let items;
  try {
    items = JSON.parse(value);
  } catch {
    return value;
  }
  return Array.isArray(items) ? JSON.stringify(items.map((item) => (typeof item === "string" ? mapper(item) : item))) : value;
}

function uniqueName(name, liveNames) {
  if (!liveNames.has(name)) return name;
  for (let n = 2; ; n += 1) {
    const candidate = n === 2 ? `${name} (imported)` : `${name} (imported ${n})`;
    if (!liveNames.has(candidate)) return candidate;
  }
}

/** Live local projects with their folders: primary root first, then the rest in order. */
function readTargetProjects(db) {
  const projects = db
    .prepare("SELECT * FROM projects WHERE host_id = 'local' AND deleted = 0 ORDER BY position, created_at")
    .all();
  const roots = db.prepare("SELECT * FROM project_roots ORDER BY position").all();
  return projects.map((row) => {
    const own = roots.filter((root) => root.project_id === row.project_id);
    const primary = (own.find((root) => root.is_primary) ?? own[0])?.root_path ?? null;
    return { row, primary, roots: own.map((root) => root.root_path) };
  });
}

function createExistsCache() {
  const cache = new Map();
  return async (path) => {
    if (typeof path !== "string" || path === "") return false;
    if (!cache.has(path)) cache.set(path, stat(path).then((info) => info.isDirectory(), () => false));
    return cache.get(path);
  };
}

function createRemoteCache() {
  const cache = new Map();
  return async (rootPath) => {
    if (!cache.has(rootPath)) {
      cache.set(
        rootPath,
        execFileAsync("git", ["-C", rootPath, "remote", "get-url", "origin"], { timeout: 5000 })
          .then(({ stdout }) => stdout.trim() || null)
          .catch(() => null),
      );
    }
    return cache.get(rootPath);
  };
}

// ------------------------------------------------------------------------------------------
// Apply
// ------------------------------------------------------------------------------------------

/** The plan without row payloads: what `--json` prints and what lands in the backup directory as import-report.json. */
export function summarize({ plan, applied, noop, backupDir, archive, stores }) {
  return {
    format: "zcode-import-report",
    version: 1,
    applied: Boolean(applied),
    noop: Boolean(noop),
    backupDir: backupDir ?? null,
    export: { path: archive.root, createdAt: archive.manifest.createdAt, appVersion: archive.manifest.appVersion },
    dataRoot: stores.dataRoot,
    maps: plan.maps,
    unresolved: plan.unresolved,
    projects: plan.projects.map(({ source, ...project }) => project),
    tasks: plan.tasks.map(({ row, kept, sessions, ...task }) => ({
      ...task,
      sessions: sessions?.map((session) => ({ id: session.id, action: session.action, reason: session.reason })),
    })),
    groups: plan.groups.map(({ rows, ...group }) => ({ ...group, rows: rows.length })),
    automations: plan.automations.map(({ row, action, reason }) => ({ automation_id: row.automation_id, action, reason })),
    passthroughColumns: plan.passthroughColumns,
    droppedColumns: plan.droppedColumns,
    warnings: plan.warnings,
    counts: plan.counts,
  };
}

function applyPlan({ db, plan, hooks, now }) {
  db.exec("PRAGMA foreign_keys = ON");
  db.exec("PRAGMA busy_timeout = 5000");
  db.exec("BEGIN IMMEDIATE");
  try {
    const hostsColumns = tableColumns(db, "main", "hosts");
    if (!db.prepare("SELECT 1 FROM hosts WHERE host_id = 'local'").get()) {
      db.exec(
        hostsColumns.includes("kind")
          ? "INSERT INTO hosts (host_id, kind, position) VALUES ('local', 'local', 0)"
          : "INSERT INTO hosts (host_id) VALUES ('local')",
      );
    }

    let position = db.prepare("SELECT COALESCE(MAX(position), -1) AS p FROM projects WHERE host_id = 'local'").get().p;
    for (const project of plan.projects) {
      if (project.action === "create") {
        position += 1;
        const row = {
          ...project.source,
          project_id: project.id,
          host_id: "local",
          name: project.name,
          position,
          deleted: 0,
          deleted_at: null,
          updated_at: now,
        };
        write(db, "main", "projects", row);
        for (const root of project.roots) write(db, "main", "project_roots", { ...root, project_id: project.id });
      } else if (project.action === "repoint") {
        // A folder an earlier import could not find, now that it is here.
        for (const move of project.moves) rewrite(db, "main", "project_roots", { root_path: move.to }, { project_id: project.id, root_path: move.from }, project.name);
      } else {
        let rootPosition = db
          .prepare("SELECT COALESCE(MAX(position), -1) AS p FROM project_roots WHERE project_id = ?")
          .get(project.id).p;
        for (const root of project.addRoots) {
          rootPosition += 1;
          write(db, "main", "project_roots", { ...root, project_id: project.id, position: rootPosition });
        }
      }
    }

    // Sessions before tasks: an index row without its session would show as orphaned.
    for (const session of plan.sessions) {
      write(db, "cli", "session", session.row, session.kept);
      for (const { table, kept, rows } of session.tables) {
        for (const row of rows) write(db, "cli", table, row, kept);
      }
    }
    for (const task of plan.tasks) {
      if (task.action !== "repoint") continue;
      for (const session of task.sessions) rewrite(db, "cli", "session", session.changes, { id: session.id }, session.id);
    }
    hooks.afterSessions?.();

    for (const automation of plan.automations) {
      if (automation.action === "insert") write(db, "main", "automations", automation.row, automation.kept);
    }

    for (const task of plan.tasks) {
      if (task.action === "insert") write(db, "main", "tasks", task.row, task.kept);
      // Only the paths of a task already here change, and only when its folder was not.
      else if (task.action === "repoint") rewrite(db, "main", "tasks", task.changes, { task_id: task.taskId }, task.taskId);
    }
    hooks.afterTasks?.();

    for (const move of plan.groupMoves) {
      rewrite(db, "main", move.table, move.changes, { workspace_key: move.from, task_id: move.taskId }, move.taskId);
    }
    for (const group of plan.groups) {
      for (const row of group.rows) write(db, "main", group.table, row, group.kept);
    }

    db.exec("COMMIT");
  } catch (error) {
    try {
      if (db.isTransaction) db.exec("ROLLBACK");
    } catch {
      // The connection is closing anyway; report the original failure.
    }
    if (error instanceof UserError) throw error;
    throw new UserError(`Import failed and was rolled back: ${error.message}`, {
      detail: "Both databases are exactly as they were before the import.",
    });
  }
}

/** Changes the given columns of the rows selected by `where`, naming the row in what goes wrong as `write` does. */
function rewrite(db, schema, table, changes, where, identity) {
  try {
    updateRow(db, schema, table, changes, where);
  } catch (error) {
    error.message = `${schema}.${table} ${identity}: ${error.message}`;
    throw error;
  }
}

/** Inserts one row with a plain INSERT. Without `kept`, every column of `row` that exists on the target is written. */
function write(db, schema, table, row, kept) {
  const columns = kept ?? intersectColumns(row, tableColumns(db, schema, table)).kept;
  try {
    insertRow(db, schema, table, row, columns);
  } catch (error) {
    const identity = row.id ?? row.task_id ?? row.session_id ?? row.automation_id ?? row.project_id ?? row.group_id ?? "";
    error.message = `${schema}.${table} ${identity}: ${error.message}`;
    throw error;
  }
}

// ------------------------------------------------------------------------------------------
// Backups and files outside the databases
// ------------------------------------------------------------------------------------------

async function backupTargets(stores, archive) {
  const createdAt = new Date();
  const dir = join(stores.dataRoot, "import-backups", `${formatStamp(createdAt)}-${randomUUID().slice(0, 8)}`);
  const files = {};
  for (const [name, source] of [
    ["tasks-index.sqlite", stores.tasksIndex],
    ["db.sqlite", stores.cliDb],
  ]) {
    const target = join(dir, name);
    await snapshotDatabase(source, target);
    // This file is ours: opening it for writing lets SQLite checkpoint and remove the WAL sidecars
    // on close, leaving one self-contained file to restore from.
    const check = new DatabaseSync(target);
    try {
      const result = check.prepare("PRAGMA integrity_check").get().integrity_check;
      if (result !== "ok") throw new UserError(`The backup of ${name} failed its integrity check (${result}). Nothing was imported.`);
    } finally {
      check.close();
    }
    const bytes = await readFile(target);
    files[name] = { bytes: bytes.length, sha256: sha256(bytes) };
  }
  await writeFile(
    join(dir, "backup.json"),
    `${JSON.stringify(
      {
        format: "zcode-import-backup",
        version: 1,
        createdAt: createdAt.toISOString(),
        dataRoot: stores.dataRoot,
        export: { path: archive.root, createdAt: archive.manifest.createdAt, appVersion: archive.manifest.appVersion },
        files,
        restore: [
          "Quit ZCode.",
          `Delete ${join(stores.dataRoot, "v2", "tasks-index.sqlite-wal")} and ${join(stores.dataRoot, "v2", "tasks-index.sqlite-shm")} if present.`,
          `Delete ${join(stores.dataRoot, "cli", "db", "db.sqlite-wal")} and ${join(stores.dataRoot, "cli", "db", "db.sqlite-shm")} if present.`,
          `Copy tasks-index.sqlite to ${join(stores.dataRoot, "v2", "tasks-index.sqlite")}.`,
          `Copy db.sqlite to ${join(stores.dataRoot, "cli", "db", "db.sqlite")}.`,
          "Start ZCode.",
        ],
      },
      null,
      2,
    )}\n`,
  );
  return dir;
}

/** Imported-from-Claude snapshots go back to the directory their (possibly remapped) workspace hashes to. */
async function publishSnapshots({ archive, stores, plan }) {
  let written = 0;
  for (const relPath of archive.listFiles("snapshots/")) {
    const name = basename(relPath);
    const taskId = name.replace(/(\.deleted)?\.json$/, "");
    const placement = plan.placements.get(taskId);
    if (!placement || !plan.presentTaskIds.has(taskId)) continue;
    const target = join(stores.sessionsDir, workspaceHash(placement.workspacePath, placement.identity), name);
    if (await isFile(target)) continue;
    await mkdir(dirname(target), { recursive: true });
    // Read through the archive: the export may be one transfer file rather than a folder.
    await writeFile(target, await archive.readBytes(relPath));
    written += 1;
  }
  return written;
}

// ------------------------------------------------------------------------------------------
// What is here without its folder
// ------------------------------------------------------------------------------------------

/**
 * The tasks on this computer whose folder is not here: what an import brought over before its folders arrived. ZCode
 * starts a task's commands in that folder, so such a task can run none of them, and a project without its main
 * folder gets no new task. Read only: nothing here needs ZCode to be closed.
 */
export async function tasksWithoutFolder(zcodeHome) {
  const empty = { taskCount: 0, projectCount: 0, folders: [] };
  const stores = locateStores(expandHome(zcodeHome));
  if (!(await isFile(stores.tasksIndex))) return empty;
  const db = new DatabaseSync(stores.tasksIndex, { readOnly: true });
  let tasks;
  try {
    tasks = db
      .prepare(
        `SELECT tasks.workspace_path, projects.name AS project
         FROM tasks LEFT JOIN projects ON projects.project_id = tasks.project_id
         WHERE COALESCE(tasks.host_id, '') IN ('', 'local') AND COALESCE(tasks.deleted, 0) = 0`,
      )
      .all();
  } finally {
    db.close();
  }
  const exists = createExistsCache();
  const byFolder = new Map();
  for (const task of tasks) {
    if (await exists(task.workspace_path)) continue;
    if (!byFolder.has(task.workspace_path)) byFolder.set(task.workspace_path, { path: task.workspace_path, project: task.project ?? null, taskCount: 0 });
    byFolder.get(task.workspace_path).taskCount += 1;
  }
  const folders = [...byFolder.values()].sort((a, b) => a.path.localeCompare(b.path));
  return {
    taskCount: folders.reduce((count, folder) => count + folder.taskCount, 0),
    projectCount: new Set(folders.map((folder) => folder.project).filter(Boolean)).size,
    folders,
  };
}

// ------------------------------------------------------------------------------------------
// Environment
// ------------------------------------------------------------------------------------------

/**
 * ZCode's single-instance lock, as Chromium's ProcessSingleton leaves it: a
 * symlink named "<hostname>-<pid>" that survives a crash, hence the liveness check.
 */
export function defaultRunningMarkers(platform = process.platform, home = homedir()) {
  if (platform === "darwin") return [join(home, "Library", "Application Support", "ZCode", "SingletonLock")];
  if (platform === "linux") return [join(home, ".config", "ZCode", "SingletonLock")];
  // Windows keeps no lock file; see defaultRunningProbes.
  return [];
}

/**
 * On Windows, ZCode's single-instance lock leaves no file to look at, so the
 * process list is asked instead. Elsewhere the lock file says it all.
 */
export function defaultRunningProbes(platform = process.platform) {
  if (platform !== "win32") return [];
  return [
    async () => {
      const { stdout } = await execFileAsync("tasklist", ["/FI", "IMAGENAME eq ZCode.exe", "/FO", "CSV", "/NH"], {
        timeout: 5000,
        windowsHide: true,
      }).catch(() => ({ stdout: "" }));
      return /^"ZCode\.exe"/m.test(stdout);
    },
  ];
}

/** Whether ZCode is open, by the probes first and then the lock files. */
export async function isAppRunning(markers, probes = []) {
  for (const probe of probes) if (await probe()) return true;
  for (const marker of markers) {
    const info = await lstat(marker).catch(() => null);
    if (!info) continue;
    if (!info.isSymbolicLink()) return true;
    const pid = Number((await readlink(marker).catch(() => "")).split("-").pop());
    if (!Number.isInteger(pid) || pid <= 0 || isAlive(pid)) return true;
  }
  return false;
}

function isAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error.code === "EPERM";
  }
}

/** A path as somebody would type it, with `~` standing for their home folder. */
export function expandHome(path, home = homedir()) {
  if (path === "~") return home;
  if (path.startsWith("~/") || path.startsWith("~\\")) return join(home, path.slice(2));
  return resolve(path);
}

function nonEmpty(value) {
  return typeof value === "string" && value.trim() !== "" ? value : undefined;
}

function formatStamp(date) {
  const pad = (n) => String(n).padStart(2, "0");
  return `${date.getFullYear()}${pad(date.getMonth() + 1)}${pad(date.getDate())}-${pad(date.getHours())}${pad(date.getMinutes())}${pad(date.getSeconds())}`;
}

async function isFile(path) {
  return stat(path).then((info) => info.isFile(), () => false);
}
