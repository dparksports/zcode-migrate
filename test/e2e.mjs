// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

// End-to-end tests for the export/import prototype. Scenario ids match the
// acceptance list in the ZCode spec (2026-12-24-project-task-export-import.md).
//
// Everything runs in a throwaway directory: two synthetic "Macs" are built from
// the schema fixtures, seeded, exported and imported. The real data directory is
// never read. Pass KEEP=1 to leave the directory in place for inspection, ONLY=IMP03 to run a subset.
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { createHash } from "node:crypto";
import { appendFile, mkdir, mkdtemp, readFile, readdir, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { DatabaseSync } from "node:sqlite";
import { promisify } from "node:util";
import { AUTOMATION_DEFINITION_COLUMNS } from "../lib/tables.mjs";
import { openArchive, sha256 } from "../lib/archive.mjs";
import { runExport } from "../lib/export.mjs";
import { runImport, tasksWithoutFolder } from "../lib/import.mjs";
import { createPathMapper, projectIdFromDirectory, workspaceHash } from "../lib/paths.mjs";
import { locateStores } from "../lib/stores.mjs";
import { openReadOnly } from "../lib/sqlite.mjs";
import { plainWarnings } from "../lib/warnings.mjs";
import { registerAppScenarios } from "./app-scenarios.mjs";

const execFileAsync = promisify(execFile);
const here = dirname(fileURLToPath(import.meta.url));
const ddl = {
  index: await readFile(join(here, "fixtures", "schema", "tasks-index.sql"), "utf8"),
  cli: await readFile(join(here, "fixtures", "schema", "cli-db.sql"), "utf8"),
};
const APP = "0.18.4";
const T0 = 1798000000000;
const ALPHA_REMOTE = "git@example.com:anna/alpha.git";

const tests = [];
const test = (id, title, fn) => tests.push({ id, title, fn });

// ---- Fixture builders ----------------------------------------------------------------------

async function createDatabase(path, statements) {
  await mkdir(dirname(path), { recursive: true });
  const db = new DatabaseSync(path);
  db.exec("PRAGMA journal_mode = WAL");
  db.exec(statements.ddl);
  for (const [sql, params] of statements.seed) db.prepare(sql).run(...params);
  // Leave the main file holding every row, as after a clean quit.
  db.exec("PRAGMA wal_checkpoint(TRUNCATE)");
  db.close();
}

function insert(db, table, row) {
  const columns = Object.keys(row);
  db.prepare(`INSERT INTO ${table} (${columns.join(", ")}) VALUES (${columns.map(() => "?").join(", ")})`).run(
    ...columns.map((column) => row[column]),
  );
}

/** A `session_input` row as ZCode writes the notice of a finished background task, under the id of a runtime command. */
function backgroundNotice(id, sessionId) {
  return {
    id,
    session_id: sessionId,
    kind: "backgroundNotification",
    delivery: "queue",
    payload: JSON.stringify({ text: `notice ${id}` }),
    admitted_sequence: 1,
    promoted_sequence: null,
    promoted_message_id: null,
    status: "promoted",
    status_reason: null,
    time_created: T0,
    time_updated: T0,
  };
}

/** A conversation that is this computer's own, `sess_mine`, with background notices of the given ids. */
function ownConversation(db, directory, noticeIds) {
  insert(db, "session", { id: "sess_mine", project_id: "p-mine", slug: "mine", directory, title: "mine", version: APP, time_created: T0, time_updated: T0 });
  for (const id of noticeIds) insert(db, "session_input", backgroundNotice(id, "sess_mine"));
}

async function initGitRepo(path, remote) {
  await mkdir(path, { recursive: true });
  await execFileAsync("git", ["init", "-q", path]);
  if (remote) await execFileAsync("git", ["-C", path, "remote", "add", "origin", remote]);
}

/** The "old Mac": its home, its ZCode data root, and every kind of task the spec distinguishes. */
async function seedOldMac(home) {
  const user = dirname(home);
  const paths = {
    alpha: join(user, "alpha"),
    alphaExtra: join(user, "alpha-extra"),
    beta: join(user, "beta"),
    removedRepo: join(user, "removed-repo"),
    defaultWorkspace: join(home, "workspace", "default"),
  };
  paths.worktree = join(paths.alpha, ".worktrees", "t4");
  for (const dir of Object.values(paths)) await mkdir(dir, { recursive: true });
  await initGitRepo(paths.alpha, ALPHA_REMOTE);

  const stores = locateStores(home);
  await createDatabase(stores.tasksIndex, {
    ddl: ddl.index,
    seed: [
      ["INSERT INTO schema_migration (id, checksum, app_version, applied_at) VALUES ('0005_projects', 'c', ?, 1)", [APP]],
      ["INSERT INTO tasks_schema_migration (id, checksum, time_applied) VALUES ('0001_adopt_task_schema', 'c', 1)", []],
      ["INSERT INTO hosts (host_id, kind, position) VALUES ('local', 'local', 0)", []],
      ["INSERT INTO hosts (host_id, kind, target_json, position) VALUES ('remote:ssh:h:22:u', 'server', '{\"host\":\"h\"}', 1)", []],
    ],
  });
  await createDatabase(stores.cliDb, {
    ddl: ddl.cli,
    seed: [["INSERT INTO schema_migration (id, checksum, app_version, time_applied) VALUES ('0001_base_session_store', 'c', ?, 1)", [APP]]],
  });

  const index = new DatabaseSync(stores.tasksIndex);
  const cli = new DatabaseSync(stores.cliDb);
  const now = T0 + 1000;
  try {
    const project = (id, name, position, host = "local", extra = {}) =>
      insert(index, "projects", { project_id: id, host_id: host, name, position, created_at: T0, updated_at: T0, ...extra });
    project("p-alpha", "alpha", 0, "local", { name_overridden: 1 });
    project("p-beta", "beta", 1);
    project("p-removed", "removed", 2, "local", { deleted: 1, deleted_at: T0 });
    project("p-remote", "remoteproj", 0, "remote:ssh:h:22:u");
    const root = (projectId, rootPath, position, isPrimary) => insert(index, "project_roots", { project_id: projectId, root_path: rootPath, position, is_primary: isPrimary });
    root("p-alpha", paths.alpha, 0, 1);
    root("p-alpha", paths.alphaExtra, 1, 0);
    root("p-beta", paths.beta, 0, 1);
    root("p-removed", paths.removedRepo, 0, 1);
    root("p-remote", "/srv/x", 0, 1);

    const task = (id, path, extra = {}) =>
      insert(index, "tasks", {
        workspace_key: path,
        workspace_path: path,
        task_id: id,
        title: `title of ${id}`,
        mode: "build",
        created_at: T0,
        updated_at: now,
        host_id: "local",
        root_path: path,
        handoff_pending: 8,
        ...extra,
      });
    const meta = (path, extra = {}) => JSON.stringify({ taskId: "x", workspacePath: path, mode: "build", ...extra });
    task("sess_t1-main", paths.alpha, {
      title: "Main task",
      project_id: "p-alpha",
      task_status: "completed",
      pinned_revision: "rev-pinned-1",
      archived_revision: "rev-archived-1",
      meta_json: meta(paths.alpha, {
        status: "completed",
        changeSummary: { files: [{ path: join(paths.alpha, "src/a.ts") }, { path: "/elsewhere/b.ts" }] },
      }),
    });
    task("sess_t2-arch", paths.alpha, {
      project_id: "p-alpha",
      archived: 1,
      // Every pending intent at once; none may survive the import.
      handoff_pending: 1 | 2 | 4 | 8,
    });
    task("sess_t3-run", paths.beta, {
      project_id: "p-beta",
      task_status: "running",
      meta_json: meta(paths.beta, { status: "running", pendingInteraction: { kind: "confirm" } }),
    });
    task("sess_t4-wt", paths.worktree, {
      project_id: "p-alpha",
      worktree_root: paths.worktree,
      execution_directories: JSON.stringify([paths.alphaExtra, "/unmapped/dir"]),
    });
    task("sess_t5-def", paths.defaultWorkspace, { project_id: null });
    task("sess_t6-rm", paths.removedRepo, { project_id: "p-removed" });
    task("sess_t7-del", paths.alpha, { deleted: 1 });
    task("sess_t8-purge", paths.alpha);
    task("sess_t9-rem", "/srv/x/proj", {
      host_id: "remote:ssh:h:22:u",
      workspace_identity: "remote:ssh:h:22:u:/srv/x",
      project_id: "p-remote",
    });
    task("sess_t10-cdel", paths.alpha, { cli_deleted: 1 });
    task("sess_t11-h0", paths.defaultWorkspace, { project_id: null, handoff_pending: 0 });
    insert(index, "task_purge", { workspace_key: paths.alpha, task_id: "sess_t8-purge", state: "deleted" });

    insert(index, "task_groups", { group_id: "g-1", title: "Focus", color: "blue", created_at: T0, updated_at: T0 });
    for (const taskId of ["sess_t1-main", "sess_t7-del"]) {
      insert(index, "task_group_members", { group_id: "g-1", workspace_key: paths.alpha, workspace_path: paths.alpha, task_id: taskId, added_at: T0, created_at: T0, updated_at: T0 });
    }
    insert(index, "task_group_admissions", { workspace_key: paths.alpha, task_id: "sess_t1-main", system_kind: "k", user_organized: 1, creation_id: "c1" });
    insert(index, "task_group_workspace_bootstraps", { workspace_key: paths.alpha, group_id: "g-1", created_at: T0, updated_at: T0 });
    const nodeOrder = (nodeType, nodeKey, sortOrder) =>
      insert(index, "task_group_view_node_orders", { node_type: nodeType, node_key: nodeKey, sort_order: sortOrder, created_at: T0, updated_at: T0 });
    nodeOrder("group", "g-1", 0);
    nodeOrder("task", "sess_t1-main", 0);
    nodeOrder("task", "sess_t7-del", 1);

    insert(index, "automations", {
      automation_id: "a-1",
      title: "Daily report",
      cron_expr: "0 9 * * *",
      prompt: "Summarize yesterday",
      workspace_key: paths.alpha,
      workspace_path: paths.alpha,
      project_id: "p-alpha",
      host_id: "local",
      additional_directories: JSON.stringify([paths.alphaExtra]),
      enabled: 1,
      next_run_at: T0 + 86_400_000,
      run_count: 5,
      scheduled_run_count: 5,
      last_error: "old failure",
      created_at: T0,
      updated_at: now,
    });

    const session = (id, directory, extra = {}) =>
      insert(cli, "session", {
        id,
        project_id: projectIdFromDirectory(directory),
        slug: id,
        directory,
        path: directory,
        title: `title of ${id}`,
        version: APP,
        time_created: T0,
        time_updated: now,
        ...extra,
      });
    const message = (id, sessionId, sequence) =>
      insert(cli, "message", { id, session_id: sessionId, time_created: T0, time_updated: T0, data: JSON.stringify({ role: "user", id }), sequence });
    const part = (id, messageId, sessionId, sequence) =>
      insert(cli, "part", {
        id,
        message_id: messageId,
        session_id: sessionId,
        time_created: T0,
        time_updated: T0,
        data: JSON.stringify({ type: "text", text: id }),
        sequence,
      });

    session("sess_t1-main", paths.alpha);
    session("sess_subagent_x", paths.alpha, { parent_id: "sess_t1-main", task_type: "subagent_child" });
    session("sess_t2-arch", paths.alpha);
    session("sess_t3-run", paths.beta);
    session("sess_t4-wt", paths.worktree, { owner_project_path: paths.alpha, project_id: projectIdFromDirectory(paths.alpha) });
    session("sess_orphan", paths.alpha); // a CLI session the task index never adopted
    // Written out of order on purpose: order must come from `sequence`, not from physical row order.
    message("m1", "sess_t1-main", 2);
    message("m2", "sess_t1-main", 0);
    message("m3", "sess_t1-main", 1);
    part("p1", "m2", "sess_t1-main", 0);
    part("p2", "m2", "sess_t1-main", 1);
    message("m4", "sess_subagent_x", 0);
    part("p3", "m4", "sess_subagent_x", 0);
    message("m5", "sess_t2-arch", 0);
    message("m6", "sess_t3-run", 0);
    message("m7", "sess_t4-wt", 0);
    message("m8", "sess_orphan", 0);
    insert(cli, "todo", { session_id: "sess_t1-main", content: "first", status: "completed", priority: "high", position: 0, time_created: T0, time_updated: T0 });
    insert(cli, "todo", { session_id: "sess_t1-main", content: "second", status: "in_progress", priority: "medium", position: 1, time_created: T0, time_updated: T0 });
    insert(cli, "session_entry", { id: "e1", session_id: "sess_t1-main", type: "v4/command_fact", time_created: T0, time_updated: T0, data: '{"ok":true}' });
    insert(cli, "session_input", {
      id: "i1",
      session_id: "sess_t1-main",
      kind: "prompt",
      delivery: "startNow",
      payload: '{"text":"hi"}',
      admitted_sequence: 0,
      promoted_message_id: "m2",
      status: "promoted",
      time_created: T0,
      time_updated: T0,
    });
    insert(cli, "tool_usage", {
      id: "u1",
      session_id: "sess_t1-main",
      tool_call_id: "c1",
      tool_name: "bash",
      status: "completed",
      started_at: T0,
      completed_at: T0,
      output_bytes: 0,
      stdout_bytes: 0,
      stderr_bytes: 0,
      truncated: 0,
      retry_count: 0,
      retryable: 0,
      cancelled_by_user: 0,
    });

    const snapshotDir = join(stores.sessionsDir, workspaceHash(paths.alpha));
    await mkdir(snapshotDir, { recursive: true });
    await writeFile(join(snapshotDir, "sess_t1-main.json"), '{"meta":{"taskId":"sess_t1-main"}}\n');
    await writeFile(join(snapshotDir, "sess_t1-main.deleted.json"), '{"deleted":true}\n');
  } finally {
    index.exec("PRAGMA wal_checkpoint(TRUNCATE)");
    cli.exec("PRAGMA wal_checkpoint(TRUNCATE)");
    index.close();
    cli.close();
  }
  return paths;
}

/**
 * The "new Mac": ZCode has run once. `alpha` is already a project here with the
 * same git remote, and the name `beta` is already taken by another folder.
 */
async function seedNewMac(home, { beta2 = true } = {}) {
  const user = dirname(home);
  const paths = {
    alpha: join(user, "alpha"),
    alphaExtra: join(user, "alpha-extra"),
    betaExisting: join(user, "beta-existing"),
    beta2: join(user, "beta2"),
    removedRepo: join(user, "removed-repo"),
  };
  await mkdir(join(home, "workspace", "default"), { recursive: true });
  await initGitRepo(paths.alpha, ALPHA_REMOTE);
  for (const dir of [paths.alphaExtra, paths.betaExisting, paths.removedRepo]) await mkdir(dir, { recursive: true });
  if (beta2) await mkdir(paths.beta2);

  const stores = locateStores(home);
  await createDatabase(stores.tasksIndex, {
    ddl: ddl.index,
    seed: [["INSERT INTO schema_migration (id, checksum, app_version, applied_at) VALUES ('0005_projects', 'c', ?, 1)", [APP]]],
  });
  await createDatabase(stores.cliDb, {
    ddl: ddl.cli,
    seed: [["INSERT INTO schema_migration (id, checksum, app_version, time_applied) VALUES ('0001_base_session_store', 'c', ?, 1)", [APP]]],
  });
  const db = new DatabaseSync(stores.tasksIndex);
  try {
    insert(db, "hosts", { host_id: "local", kind: "local", position: 0 });
    insert(db, "projects", { project_id: "p-alpha-local", host_id: "local", name: "alpha", position: 0, created_at: T0, updated_at: T0 });
    insert(db, "project_roots", { project_id: "p-alpha-local", root_path: paths.alpha, position: 0, is_primary: 1 });
    insert(db, "projects", { project_id: "p-beta-local", host_id: "local", name: "beta", position: 1, created_at: T0, updated_at: T0 });
    insert(db, "project_roots", { project_id: "p-beta-local", root_path: paths.betaExisting, position: 0, is_primary: 1 });
    // The user permanently deleted this task here before importing.
    insert(db, "task_purge", { workspace_key: paths.alpha, task_id: "sess_t2-arch", state: "deleted" });
  } finally {
    db.exec("PRAGMA wal_checkpoint(TRUNCATE)");
    db.close();
  }
  return paths;
}

// ---- Helpers ---------------------------------------------------------------------------------

const hashOf = (text) => createHash("sha256").update(text).digest("hex");
const fileHash = async (path) => hashOf(await readFile(path));

/** Every row of every table, as sorted JSON, so two databases can be compared for exact equality. */
function dump(path) {
  const db = openReadOnly(path);
  try {
    const out = {};
    for (const { name } of db.prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name").all()) {
      out[name] = db.prepare(`SELECT * FROM "${name}"`).all().map((row) => JSON.stringify(row)).sort();
    }
    return out;
  } finally {
    db.close();
  }
}

function rows(path, table, where = "", ...params) {
  const db = openReadOnly(path);
  try {
    return db
      .prepare(`SELECT * FROM ${table} ${where}`)
      .all(...params)
      .map((row) => JSON.parse(JSON.stringify(row)));
  } finally {
    db.close();
  }
}

async function copyTree(from, to) {
  await execFileAsync("cp", ["-R", from, to]);
}

/** Rewrites one file of an exported folder and re-hashes it, as a deliberately doctored export would be. */
async function doctor(archiveDir, relPath, transform) {
  const path = join(archiveDir, relPath);
  const bytes = Buffer.from(transform(await readFile(path, "utf8")), "utf8");
  await writeFile(path, bytes);
  const manifestPath = join(archiveDir, "manifest.json");
  const manifest = JSON.parse(await readFile(manifestPath, "utf8"));
  if (manifest.files[relPath]) manifest.files[relPath] = { sha256: sha256(bytes), bytes: bytes.length };
  await writeFile(manifestPath, JSON.stringify(manifest, null, 2));
}

async function rejects(promise, pattern) {
  let caught;
  try {
    await promise;
  } catch (error) {
    caught = error;
  }
  assert.ok(caught, `expected a rejection matching ${pattern}`);
  assert.match(`${caught.message}\n${caught.detail ?? ""}`, pattern);
}

// ---- World ----------------------------------------------------------------------------------

const root = await mkdtemp(join(tmpdir(), "zcode-migrate-test-"));
const oldHome = join(root, "old-mac", ".zcode");
const newHome = join(root, "new-mac", ".zcode");
const oldPaths = await seedOldMac(oldHome);
const oldStores = locateStores(oldHome);
const sourceMain = rows(oldStores.tasksIndex, "tasks", "WHERE task_id = 'sess_t1-main'")[0];
let newPaths;
let newStores;

// Both exports are taken while the old Mac is still intact, exactly as a user would.
const archive = await runExport({ zcodeHome: oldHome, out: join(root, "export"), includeAutomations: true });
const metadataOnlyArchive = await runExport({ zcodeHome: oldHome, out: join(root, "export-metadata"), metadataOnly: true });

/** Options for importing `archive` into the current new Mac. */
function importOptions(extra = {}) {
  const map = [
    [oldPaths.beta, newPaths.beta2],
    [oldPaths.alphaExtra, newPaths.alphaExtra],
    [oldPaths.removedRepo, newPaths.removedRepo],
  ].map(([from, to]) => `${from}=${to}`);
  return { archive: archive.outDir, zcodeHome: newHome, allowRunning: true, map, ...extra };
}

/** Rebuilds the new Mac from scratch. The old Mac's folders are gone by then, as they would be on another computer. */
async function freshTarget(options) {
  for (const dir of [oldPaths.alpha, oldPaths.alphaExtra, oldPaths.beta, oldPaths.removedRepo, oldPaths.defaultWorkspace]) {
    await rm(dir, { recursive: true, force: true });
  }
  await rm(dirname(newHome), { recursive: true, force: true });
  newPaths = await seedNewMac(newHome, options);
  newStores = locateStores(newHome);
}

/** Puts the old computer's project folders back, for a scenario that exports from it again. */
async function restoreOldComputer() {
  for (const dir of [oldPaths.alpha, oldPaths.alphaExtra, oldPaths.beta, oldPaths.removedRepo, oldPaths.defaultWorkspace]) {
    await rm(dir, { recursive: true, force: true });
    await mkdir(dir, { recursive: true });
  }
  await initGitRepo(oldPaths.alpha, ALPHA_REMOTE);
}

/** A fresh new Mac with the export fully imported into it. */
async function importedTarget() {
  await freshTarget();
  return runImport(importOptions({ apply: true }));
}

const taskIn = (table, id) => rows(newStores.tasksIndex, table, `WHERE ${table === "tasks" ? "task_id" : "project_id"} = ?`, id)[0];

// ---- Export ---------------------------------------------------------------------------------

test("EXP01", "export leaves the source databases byte-for-byte unchanged, and is repeatable", async () => {
  const files = [oldStores.tasksIndex, oldStores.cliDb];
  const before = await Promise.all(files.map(fileHash));
  const again = await runExport({ zcodeHome: oldHome, out: join(root, "export-again"), includeAutomations: true });
  assert.deepEqual(await Promise.all(files.map(fileHash)), before);
  assert.deepEqual(again.manifest.files, archive.manifest.files);
  assert.equal(archive.manifest.appVersion, APP);
});

test("EXP02", "deleted, purged, remote-host and remote-identity tasks are not exported", async () => {
  const { tasks } = await (await openArchive(archive.outDir)).readJson("tasks.json");
  const ids = tasks.map((task) => task.task_id).sort();
  assert.deepEqual(ids, ["sess_t1-main", "sess_t11-h0", "sess_t2-arch", "sess_t3-run", "sess_t4-wt", "sess_t5-def", "sess_t6-rm"]);
  const { projects } = await (await openArchive(archive.outDir)).readJson("projects.json");
  assert.deepEqual(projects.map((project) => project.project_id).sort(), ["p-alpha", "p-beta"]);
});

test("EXP03", "subagent sessions travel with their parent; message and part rows keep their sequence", async () => {
  const file = await (await openArchive(archive.outDir)).readJson("sessions/sess_t1-main.json");
  assert.deepEqual(file.session.map((session) => session.id).sort(), ["sess_subagent_x", "sess_t1-main"]);
  assert.deepEqual(file.message.map((message) => message.id), ["m2", "m3", "m1", "m4"]);
  assert.deepEqual(file.message.map((message) => message.sequence), [0, 1, 2, 0]);
  assert.deepEqual(file.part.map((part) => part.id), ["p1", "p2", "p3"]);
  assert.equal(file.todo.length, 2);
  assert.equal(file.session_entry.length, 1);
  assert.equal(file.session_input.length, 1);
  assert.deepEqual(file.leftBehind, { tool_usage: 1 });
});

test("EXP04", "a task that was running is exported idle, in the column and in meta_json", async () => {
  const { tasks } = await (await openArchive(archive.outDir)).readJson("tasks.json");
  const running = tasks.find((task) => task.task_id === "sess_t3-run");
  assert.equal(running.task_status, null);
  assert.equal("status" in JSON.parse(running.meta_json), false);
  assert.ok(archive.manifest.warnings.some((warning) => /1 task\(s\) were running at export time/.test(warning)));
});

test("EXP05", "the manifest hashes every file; a modified or missing file is refused", async () => {
  const tampered = join(root, "tampered");
  await copyTree(archive.outDir, tampered);
  await writeFile(join(tampered, "tasks.json"), `${await readFile(join(tampered, "tasks.json"), "utf8")} `);
  await rejects(openArchive(tampered), /does not match its manifest hash/);
  const truncated = join(root, "truncated");
  await copyTree(archive.outDir, truncated);
  await rm(join(truncated, "automations.json"));
  await rejects(openArchive(truncated), /incomplete/);
});

test("EXP06", "the export contains only the kinds of files the spec names", async () => {
  const files = Object.keys(archive.manifest.files);
  const kinds = [...new Set(files.map((file) => (file.includes("/") ? file.split("/")[0] : file)))].sort();
  assert.deepEqual(kinds, ["automations.json", "projects.json", "sessions", "snapshots", "tasks.json"]);
  assert.deepEqual((await readdir(archive.outDir)).sort(), [...kinds, "manifest.json"].sort());
});

test("EXP07", "a worktree task is exported as it was; demotion happens on import", async () => {
  const { tasks } = await (await openArchive(archive.outDir)).readJson("tasks.json");
  const worktreeTask = tasks.find((task) => task.task_id === "sess_t4-wt");
  assert.equal(worktreeTask.worktree_root, oldPaths.worktree);
  assert.equal(worktreeTask.workspace_path, oldPaths.worktree);
});

test("EXP08", "automations are opt-in and export definition columns only", async () => {
  const { automations } = await (await openArchive(archive.outDir)).readJson("automations.json");
  assert.deepEqual(automations.map((automation) => automation.automation_id), ["a-1"]);
  for (const column of Object.keys(automations[0])) assert.ok(AUTOMATION_DEFINITION_COLUMNS.includes(column), column);
  for (const runtime of ["enabled", "next_run_at", "run_count", "last_error", "dispatch_status"]) {
    assert.ok(!(runtime in automations[0]), `${runtime} is runtime state`);
  }
  assert.deepEqual(Object.keys(metadataOnlyArchive.manifest.files).sort(), ["projects.json", "tasks.json"]);
  assert.deepEqual([metadataOnlyArchive.manifest.counts.sessions, metadataOnlyArchive.manifest.counts.snapshots], [0, 0]);
});

test("EXP09", "a task of a removed project is exported uncategorized and counted", async () => {
  const { tasks } = await (await openArchive(archive.outDir)).readJson("tasks.json");
  assert.equal(tasks.find((task) => task.task_id === "sess_t6-rm").project_id, null);
  assert.ok(archive.manifest.warnings.some((warning) => /1 task\(s\) belonged to removed or remote projects/.test(warning)));
});

// ---- Import: planning -----------------------------------------------------------------------

test("IMP01", "import without --apply prints a plan and changes nothing", async () => {
  await freshTarget();
  const before = [dump(newStores.tasksIndex), dump(newStores.cliDb)];
  const result = await runImport(importOptions());
  assert.equal(result.applied, false);
  assert.equal(result.plan.blocked, false);
  assert.deepEqual([dump(newStores.tasksIndex), dump(newStores.cliDb)], before);
  await assert.rejects(readdir(join(newHome, "import-backups")), /ENOENT/);
});

test("IMP02", "path maps match on the longest prefix at a segment boundary", () => {
  const map = createPathMapper([
    { from: "/a", to: "/one" },
    { from: "/a/b/", to: "/two" },
  ]);
  assert.equal(map("/a/b"), "/two");
  assert.equal(map("/a/b/c/d"), "/two/c/d");
  assert.equal(map("/a/bc"), "/one/bc");
  assert.equal(map("/a/"), "/one/");
  assert.equal(map(null), null);
});

test("IMP02b", "explicit, data-root and git-remote mappings are all applied", async () => {
  await freshTarget();
  const { plan } = await runImport(importOptions());
  const reason = Object.fromEntries(plan.maps.map((entry) => [entry.from, entry.reason]));
  assert.equal(reason[oldPaths.beta], "--map");
  assert.equal(reason[oldHome], "data root");
  assert.equal(reason[oldPaths.alpha], "same git remote");
  assert.equal(plan.tasks.find((task) => task.taskId === "sess_t1-main").row.workspace_path, newPaths.alpha);
  assert.equal(plan.placements.get("sess_t5-def").workspacePath, join(newHome, "workspace", "default"));
});

test("IMP04", "a folder that exists nowhere on this Mac blocks the import until allowed", async () => {
  await freshTarget({ beta2: false });
  const before = dump(newStores.tasksIndex);
  const blocked = await runImport(importOptions({ apply: true }));
  assert.equal(blocked.applied, false);
  assert.equal(blocked.plan.blocked, true);
  assert.deepEqual(blocked.plan.unresolved.map((entry) => entry.original), [oldPaths.beta]);
  assert.deepEqual(dump(newStores.tasksIndex), before);
  await assert.rejects(readdir(join(newHome, "import-backups")), /ENOENT/);

  const allowed = await runImport(importOptions({ apply: true, allowUnresolved: true }));
  assert.equal(allowed.applied, true);
  // An explicit mapping is honoured even where its target is missing; only unmapped paths keep their old value.
  assert.equal(taskIn("tasks", "sess_t3-run").workspace_path, newPaths.beta2);
});

test("IMP15", "an export from a newer ZCode is refused unless explicitly allowed", async () => {
  await freshTarget();
  const newer = join(root, "newer");
  await copyTree(archive.outDir, newer);
  const manifestPath = join(newer, "manifest.json");
  await writeFile(manifestPath, (await readFile(manifestPath, "utf8")).replace(`"appVersion": "${APP}"`, '"appVersion": "99.0.0"'));
  await rejects(runImport(importOptions({ archive: newer })), /newer than ZCode/);
  assert.equal((await runImport(importOptions({ archive: newer, allowNewerSource: true }))).applied, false);
});

// ---- Import: applied ------------------------------------------------------------------------

test("IMP05", "a project already on this Mac is reused and gains the folders it lacks", async () => {
  await importedTarget();
  assert.deepEqual(
    rows(newStores.tasksIndex, "project_roots", "WHERE project_id = 'p-alpha-local' ORDER BY position").map((row) => [row.root_path, row.is_primary]),
    [[newPaths.alpha, 1], [newPaths.alphaExtra, 0]],
  );
});

test("IMP06", "a project whose name is taken is imported under a new name; the existing one is untouched", async () => {
  await importedTarget();
  assert.deepEqual(
    rows(newStores.tasksIndex, "projects", "WHERE project_id = 'p-beta-local'").map((row) => [row.name, row.position]),
    [["beta", 1]],
  );
  const imported = rows(newStores.tasksIndex, "projects", "WHERE name = 'beta (imported)'")[0];
  assert.equal(imported.project_id, "p-beta");
  assert.equal(imported.position, 2);
  assert.deepEqual(rows(newStores.tasksIndex, "project_roots", "WHERE project_id = 'p-beta'").map((row) => row.root_path), [newPaths.beta2]);
});

test("IMP03", "workspace_key, session.project_id and the snapshot folder follow the new paths", async () => {
  await importedTarget();
  const main = taskIn("tasks", "sess_t1-main");
  assert.equal(main.workspace_key, newPaths.alpha);
  assert.equal(main.root_path, newPaths.alpha);
  assert.equal(main.project_id, "p-alpha-local");
  const session = rows(newStores.cliDb, "session", "WHERE id = 'sess_t1-main'")[0];
  assert.equal(session.directory, newPaths.alpha);
  assert.equal(session.path, newPaths.alpha);
  assert.equal(session.project_id, projectIdFromDirectory(newPaths.alpha));
  assert.notEqual(session.project_id, projectIdFromDirectory(oldPaths.alpha));
  assert.deepEqual(
    (await readdir(join(newStores.sessionsDir, workspaceHash(newPaths.alpha)))).sort(),
    ["sess_t1-main.deleted.json", "sess_t1-main.json"],
  );
});

test("IMP07", "the import brings exactly the expected rows; a second import changes nothing", async () => {
  const first = await importedTarget();
  assert.deepEqual(
    rows(newStores.tasksIndex, "tasks").map((task) => task.task_id).sort(),
    ["sess_t1-main", "sess_t11-h0", "sess_t3-run", "sess_t4-wt", "sess_t5-def", "sess_t6-rm"],
  );
  assert.deepEqual(
    rows(newStores.cliDb, "session").map((session) => session.id).sort(),
    ["sess_subagent_x", "sess_t1-main", "sess_t3-run", "sess_t4-wt"],
  );
  const counts = Object.fromEntries(["message", "part", "todo", "session_entry", "session_input", "tool_usage"].map((table) => [table, rows(newStores.cliDb, table).length]));
  assert.deepEqual(counts, { message: 6, part: 3, todo: 2, session_entry: 1, session_input: 1, tool_usage: 0 });
  assert.equal(first.plan.counts.tasksPurged, 1);

  const before = [dump(newStores.tasksIndex), dump(newStores.cliDb)];
  const backupsBefore = await readdir(join(newHome, "import-backups"));
  const again = await runImport(importOptions({ apply: true }));
  assert.deepEqual([again.plan.counts.tasksImported, again.plan.counts.tasksExisting, again.plan.counts.sessionsImported], [0, 6, 0]);
  assert.equal(again.noop, true, "an import with nothing to write takes no backup and opens no transaction");
  assert.deepEqual(await readdir(join(newHome, "import-backups")), backupsBefore);
  assert.deepEqual([dump(newStores.tasksIndex), dump(newStores.cliDb)], before);
});

test("IMP08", "a task permanently deleted on this Mac is skipped without touching the purge guard", async () => {
  await importedTarget();
  assert.deepEqual(rows(newStores.tasksIndex, "tasks", "WHERE task_id = 'sess_t2-arch'"), []);
  assert.deepEqual(rows(newStores.cliDb, "session", "WHERE id = 'sess_t2-arch'"), []);
  assert.deepEqual(rows(newStores.cliDb, "message", "WHERE id = 'm5'"), []);
});

test("IMP09", "handoff_pending keeps only OWNERSHIP_DECIDED", async () => {
  await importedTarget();
  const handoff = Object.fromEntries(rows(newStores.tasksIndex, "tasks").map((task) => [task.task_id, task.handoff_pending]));
  assert.deepEqual(handoff, {
    "sess_t1-main": 8,
    "sess_t3-run": 8,
    "sess_t4-wt": 8,
    "sess_t5-def": 8,
    "sess_t6-rm": 8,
    // No project: the source's ownership bit is kept, not forced on.
    "sess_t11-h0": 0,
  });
});

test("IMP10", "sessions are written parents first; message order and content match the export", async () => {
  await importedTarget();
  const order = rows(newStores.cliDb, "session", "ORDER BY rowid").map((row) => row.id);
  assert.ok(order.indexOf("sess_t1-main") < order.indexOf("sess_subagent_x"), order.join(","));
  const main = "WHERE session_id = 'sess_t1-main'";
  assert.deepEqual(rows(newStores.cliDb, "message", `${main} ORDER BY rowid`).map((row) => row.id), ["m2", "m3", "m1"]);
  assert.deepEqual(rows(newStores.cliDb, "message", `${main} ORDER BY sequence`).map((row) => row.sequence), [0, 1, 2]);
  assert.deepEqual(rows(newStores.cliDb, "part", "WHERE session_id = 'sess_t1-main' ORDER BY rowid").map((row) => row.id), ["p1", "p2"]);

  const tree = (await openArchive(archive.outDir)).listFiles("sessions/");
  const byId = (list) => [...list].sort((a, b) => a.id.localeCompare(b.id));
  const content = (list) => hashOf(byId(list).map((row) => row.data).join("\n"));
  for (const table of ["message", "part"]) {
    const exported = [];
    for (const relPath of tree) {
      if (relPath.endsWith("sess_t2-arch.json")) continue; // its task is purged here
      exported.push(...(await (await openArchive(archive.outDir)).readJson(relPath))[table]);
    }
    assert.equal(content(rows(newStores.cliDb, table)), content(exported), table);
  }
});

test("IMP11", "a worktree task becomes an ordinary task of its repository", async () => {
  await importedTarget();
  const task = taskIn("tasks", "sess_t4-wt");
  assert.equal(task.worktree_root, null);
  assert.equal(task.workspace_path, newPaths.alpha);
  assert.equal(task.root_path, newPaths.alpha);
  assert.equal(task.workspace_key, newPaths.alpha);
  assert.equal(task.execution_directories, null);
  assert.equal(task.project_id, "p-alpha-local");
  const session = rows(newStores.cliDb, "session", "WHERE id = 'sess_t4-wt'")[0];
  assert.deepEqual([session.directory, session.path, session.owner_project_path], [newPaths.alpha, newPaths.alpha, newPaths.alpha]);
  assert.equal(session.project_id, projectIdFromDirectory(newPaths.alpha));
});

test("IMP12", "meta_json follows the mappings; pendingInteraction and a running status are dropped", async () => {
  await importedTarget();
  const main = JSON.parse(taskIn("tasks", "sess_t1-main").meta_json);
  assert.equal(main.workspacePath, newPaths.alpha);
  assert.deepEqual(main.changeSummary.files.map((file) => file.path), [join(newPaths.alpha, "src/a.ts"), "/elsewhere/b.ts"]);
  const running = JSON.parse(taskIn("tasks", "sess_t3-run").meta_json);
  assert.equal("status" in running, false);
  assert.equal("pendingInteraction" in running, false);
});

test("IMP12b", "invalid meta_json is kept as it was and reported", async () => {
  await freshTarget();
  const doctored = join(root, "doctored-meta");
  await copyTree(archive.outDir, doctored);
  await doctor(doctored, "tasks.json", (text) => {
    const { tasks } = JSON.parse(text);
    tasks.find((task) => task.task_id === "sess_t5-def").meta_json = "{not json";
    return JSON.stringify({ tasks });
  });
  const { plan } = await runImport(importOptions({ archive: doctored, apply: true }));
  assert.equal(taskIn("tasks", "sess_t5-def").meta_json, "{not json");
  assert.ok(plan.warnings.some((warning) => /meta_json of task sess_t5-def is not valid JSON/.test(warning)));
});

test("IMP13", "automations are imported paused and re-pointed at the new folders", async () => {
  await importedTarget();
  const automation = rows(newStores.tasksIndex, "automations")[0];
  assert.equal(automation.automation_id, "a-1");
  assert.deepEqual(
    Object.fromEntries(
      ["enabled", "next_run_at", "claimed_at", "retry_at", "last_error", "run_count", "scheduled_run_count", "dispatch_status", "lifecycle_status"].map(
        (column) => [column, automation[column]],
      ),
    ),
    { enabled: 0, next_run_at: null, claimed_at: null, retry_at: null, last_error: null, run_count: 0, scheduled_run_count: 0, dispatch_status: "idle", lifecycle_status: "active" },
  );
  assert.deepEqual(
    [automation.workspace_key, automation.workspace_path, automation.project_id, automation.host_id],
    [newPaths.alpha, newPaths.alpha, "p-alpha-local", "local"],
  );
  assert.deepEqual(JSON.parse(automation.additional_directories), [newPaths.alphaExtra]);
  const again = await runImport(importOptions());
  assert.equal(again.plan.automations[0].action, "skip", "an automation already here is left alone");
});

test("IMP20", "groups follow their tasks; rows of tasks that are not imported are dropped", async () => {
  await importedTarget();
  assert.deepEqual(rows(newStores.tasksIndex, "task_groups").map((group) => group.group_id), ["g-1"]);
  assert.deepEqual(rows(newStores.tasksIndex, "task_group_members").map((row) => [row.task_id, row.workspace_key, row.workspace_path]), [["sess_t1-main", newPaths.alpha, newPaths.alpha]]);
  assert.deepEqual(rows(newStores.tasksIndex, "task_group_admissions").map((row) => [row.task_id, row.workspace_key]), [["sess_t1-main", newPaths.alpha]]);
  assert.deepEqual(rows(newStores.tasksIndex, "task_group_workspace_bootstraps").map((row) => row.workspace_key), [newPaths.alpha]);
  assert.deepEqual(rows(newStores.tasksIndex, "task_group_view_node_orders").map((row) => row.node_key).sort(), ["g-1", "sess_t1-main"]);
});

test("IMP16", "an applied import leaves verified backups of both databases with restore steps", async () => {
  const { backupDir } = await importedTarget();
  assert.deepEqual((await readdir(backupDir)).sort(), ["backup.json", "db.sqlite", "import-report.json", "tasks-index.sqlite"]);
  const manifest = JSON.parse(await readFile(join(backupDir, "backup.json"), "utf8"));
  for (const [name, entry] of Object.entries(manifest.files)) assert.equal(await fileHash(join(backupDir, name)), entry.sha256, name);
  // The backup holds the pre-import state: two projects, no imported tasks.
  assert.equal(rows(join(backupDir, "tasks-index.sqlite"), "projects").length, 2);
  assert.equal(rows(join(backupDir, "tasks-index.sqlite"), "tasks").length, 0);
  assert.ok(manifest.restore.some((step) => /Quit ZCode/.test(step)));
  const report = JSON.parse(await readFile(join(backupDir, "import-report.json"), "utf8"));
  assert.equal(report.counts.tasksImported, 6);
  assert.ok(report.maps.some((entry) => entry.reason === "data root"));
});

test("IMP18", "columns unknown to the tool are carried as-is and listed; target-assigned ones are left to the target", async () => {
  const { plan } = await importedTarget();
  const main = taskIn("tasks", "sess_t1-main");
  // The target's own trigger mints a fresh organization revision on every insert.
  assert.match(main.pinned_revision, /^[0-9a-f]{32}$/);
  assert.match(main.archived_revision, /^[0-9a-f]{32}$/);
  assert.notEqual(main.pinned_revision, "rev-pinned-1");
  assert.ok(plan.passthroughColumns.length > 0, "unknown columns are reported");
  for (const column of plan.passthroughColumns) assert.ok(!["workspace_key", "meta_json", "title", "pinned_revision"].includes(column), column);
  // The export carried the source value; whatever it was, the target mints its own.
  const exported = (await (await openArchive(archive.outDir)).readJson("tasks.json")).tasks.find((task) => task.task_id === "sess_t1-main");
  assert.equal(exported.pinned_revision, sourceMain.pinned_revision);
  assert.notEqual(main.pinned_revision, sourceMain.pinned_revision);
});

test("IMP13b", "an automation row that cannot be inserted fails the whole import instead of being dropped", async () => {
  await freshTarget();
  const before = [dump(newStores.tasksIndex), dump(newStores.cliDb)];
  const doctored = join(root, "doctored-automation");
  await copyTree(archive.outDir, doctored);
  // cron_expr is NOT NULL without a default: a row without it is exactly what INSERT OR IGNORE would have swallowed.
  await doctor(doctored, "automations.json", (text) => {
    const { automations } = JSON.parse(text);
    delete automations[0].cron_expr;
    return JSON.stringify({ automations });
  });
  await rejects(runImport(importOptions({ archive: doctored, apply: true })), /rolled back.*automations a-1|automations a-1.*rolled back/);
  assert.deepEqual([dump(newStores.tasksIndex), dump(newStores.cliDb)], before);
});

test("IMP17", "import refuses while ZCode is running; a stale lock does not count", async () => {
  await freshTarget();
  const locks = join(root, "locks");
  await mkdir(locks, { recursive: true });
  const marker = (name) => join(locks, name);
  await writeFile(marker("plain"), "x");
  await symlink(`somehost-${process.pid}`, marker("live"));
  await symlink("somehost-2147483646", marker("stale"));
  const apply = (runningMarkers) => runImport(importOptions({ apply: true, allowRunning: false, runningMarkers }));

  await rejects(apply([marker("plain")]), /ZCode appears to be running/);
  await rejects(apply([marker("live")]), /ZCode appears to be running/);
  assert.equal((await apply([marker("stale"), marker("absent")])).applied, true);
});

test("IMP14", "a failure mid-import rolls back both databases, and the next import succeeds", async () => {
  await freshTarget();
  const before = [dump(newStores.tasksIndex), dump(newStores.cliDb)];
  await rejects(
    runImport(importOptions({ apply: true, hooks: { afterTasks: () => { throw new Error("simulated crash after tasks"); } } })),
    /rolled back: simulated crash after tasks/,
  );
  assert.deepEqual([dump(newStores.tasksIndex), dump(newStores.cliDb)], before);
  assert.equal((await runImport(importOptions({ apply: true }))).plan.counts.tasksImported, 6);
});

test("IMP14b", "a constraint violation inside the transaction rolls everything back", async () => {
  await freshTarget();
  const before = [dump(newStores.tasksIndex), dump(newStores.cliDb)];
  const doctored = join(root, "doctored");
  await copyTree(archive.outDir, doctored);
  // Drop a message but keep the parts that reference it: the foreign key on part.message_id fails deep inside the transaction.
  await doctor(doctored, "sessions/sess_t1-main.json", (text) => {
    const file = JSON.parse(text);
    file.message = file.message.filter((message) => message.id !== "m2");
    return JSON.stringify(file);
  });
  await rejects(runImport(importOptions({ archive: doctored, apply: true })), /rolled back.*part p1|part p1.*rolled back/);
  assert.deepEqual([dump(newStores.tasksIndex), dump(newStores.cliDb)], before);
});

test("IMP22", "an input whose id this computer already has for a conversation of its own comes in under a new id", async () => {
  const file = join(root, "imp22");
  await copyTree(archive.outDir, file);
  for (const [taskId, id] of [["sess_t1-main", "runtime_command_7"], ["sess_t3-run", "runtime_command_6"]]) {
    await doctor(file, `sessions/${taskId}.json`, (text) => {
      const content = JSON.parse(text);
      (content.session_input ??= []).push(backgroundNotice(id, taskId));
      return JSON.stringify(content);
    });
  }

  await freshTarget();
  // This computer has a conversation of its own with notices of the same ids, and already a row named as the import
  // would want to name the second one.
  const mine = new DatabaseSync(newStores.cliDb);
  try {
    ownConversation(mine, newPaths.alpha, ["runtime_command_6", "runtime_command_7", "runtime_command_7:sess_t1-main"]);
  } finally {
    mine.close();
  }
  const own = rows(newStores.cliDb, "session_input", "WHERE session_id = 'sess_mine' ORDER BY id");

  // Said before anything is written.
  const plan = (await runImport(importOptions({ archive: file }))).plan;
  assert.equal(plan.counts.inputsWithNewIds, 2);
  assert.deepEqual(plan.warnings, ["2 session_input row(s) have an id this computer already has for another conversation, and are imported under new ids."]);

  const imported = await runImport(importOptions({ archive: file, apply: true }));
  assert.equal(imported.applied, true);
  assert.deepEqual(
    rows(newStores.cliDb, "session_input", "ORDER BY session_id, admitted_sequence, id").map((row) => [row.id, row.session_id, row.payload]),
    [
      ["runtime_command_6", "sess_mine", '{"text":"notice runtime_command_6"}'],
      ["runtime_command_7", "sess_mine", '{"text":"notice runtime_command_7"}'],
      ["runtime_command_7:sess_t1-main", "sess_mine", '{"text":"notice runtime_command_7:sess_t1-main"}'],
      ["i1", "sess_t1-main", '{"text":"hi"}'],
      ["runtime_command_7:sess_t1-main:2", "sess_t1-main", '{"text":"notice runtime_command_7"}'],
      ["runtime_command_6:sess_t3-run", "sess_t3-run", '{"text":"notice runtime_command_6"}'],
    ],
  );
  // What this computer had is as it was.
  assert.deepEqual(rows(newStores.cliDb, "session_input", "WHERE session_id = 'sess_mine' ORDER BY id"), own);
  // The same thing in words for the screens.
  assert.deepEqual(plainWarnings(imported.plan.warnings), [
    "2 queued messages in the file have the same id as ones already on this computer. They come over under new ids; nothing here is replaced.",
  ]);
  // Importing the same file again brings nothing, and names nothing again.
  const again = await runImport(importOptions({ archive: file, apply: true }));
  assert.equal(again.plan.writes, 0);
  assert.equal(again.plan.counts.inputsWithNewIds, 0);
});

test("IMP23", "importing the same file again points what an earlier import left without a folder at the folder, once it is here", async () => {
  const file = join(root, "imp23");
  await copyTree(archive.outDir, file);
  await doctor(file, "projects.json", (text) => {
    const content = JSON.parse(text);
    content.groups.task_group_members.push({ group_id: "g-1", workspace_key: oldPaths.beta, workspace_path: oldPaths.beta, workspace_identity: null, task_id: "sess_t3-run", sort_order: 0, added_at: T0, created_at: T0, updated_at: T0 });
    content.groups.task_group_admissions.push({ workspace_key: oldPaths.beta, task_id: "sess_t3-run", system_kind: "k", user_organized: 1, creation_id: "c2" });
    return JSON.stringify(content);
  });

  // As on a real move: the first import happens before the folders have arrived, and beta's is left as it was.
  await freshTarget();
  const maps = importOptions().map.filter((entry) => !entry.startsWith(`${oldPaths.beta}=`));
  const first = await runImport(importOptions({ archive: file, apply: true, map: maps, allowedUnresolved: [oldPaths.beta] }));
  assert.equal(first.plan.counts.tasksImported, 6);
  const project = rows(newStores.tasksIndex, "projects", "WHERE name = 'beta (imported)'")[0];
  assert.ok(project, "the project came over the first time");
  const projectID = project.project_id;
  assert.deepEqual(rows(newStores.tasksIndex, "project_roots", "WHERE project_id = ?", projectID).map((row) => row.root_path), [oldPaths.beta]);

  // While the folder is still nowhere, importing again changes nothing.
  const before = [dump(newStores.tasksIndex), dump(newStores.cliDb)];
  const still = await runImport(importOptions({ archive: file, map: maps, allowedUnresolved: [oldPaths.beta] }));
  assert.equal(still.plan.writes, 0);
  assert.deepEqual([dump(newStores.tasksIndex), dump(newStores.cliDb)], before);

  // The folder arrives somewhere else, and the person says where, as the screens' choosing a folder does.
  await mkdir(newPaths.beta2, { recursive: true });
  const plan = (await runImport(importOptions({ archive: file }))).plan;
  assert.equal(plan.blocked, false);
  assert.equal(plan.counts.projectsRepointed, 1);
  assert.equal(plan.counts.tasksRepointed, 1);
  assert.equal(plan.counts.sessionsRepointed, 1);
  assert.equal(plan.counts.tasksImported + plan.counts.projectsCreated, 0, "nothing is imported twice");
  assert.deepEqual(plan.projects.filter((entry) => entry.action === "repoint").map((entry) => [entry.name, entry.roots.map((root) => root.root_path)]), [["beta (imported)", [newPaths.beta2]]]);
  assert.deepEqual(plan.unresolved, []);

  const repointed = await runImport(importOptions({ archive: file, apply: true }));
  assert.equal(repointed.applied, true);
  // The project has its folder and keeps its name and id; no second project appears.
  assert.equal(rows(newStores.tasksIndex, "projects").length, 3);
  assert.deepEqual(rows(newStores.tasksIndex, "projects", "WHERE project_id = ?", projectID).map((row) => row.name), ["beta (imported)"]);
  assert.deepEqual(rows(newStores.tasksIndex, "project_roots", "WHERE project_id = ?", projectID).map((row) => [row.root_path, row.is_primary]), [[newPaths.beta2, 1]]);
  // The task and its conversation point at the folder; nothing else about them changed.
  assert.equal(rows(newStores.tasksIndex, "tasks").length, 6);
  const task = rows(newStores.tasksIndex, "tasks", "WHERE task_id = 'sess_t3-run'")[0];
  assert.deepEqual([task.workspace_path, task.workspace_key, task.project_id], [newPaths.beta2, newPaths.beta2, projectID]);
  assert.equal(JSON.parse(task.meta_json).workspacePath, newPaths.beta2);
  const session = rows(newStores.cliDb, "session", "WHERE id = 'sess_t3-run'")[0];
  assert.deepEqual([session.directory, session.project_id], [newPaths.beta2, projectIdFromDirectory(newPaths.beta2)]);
  // Rows that name the task by its folder follow it.
  assert.deepEqual(
    rows(newStores.tasksIndex, "task_group_members").map((row) => [row.task_id, row.workspace_key, row.workspace_path]),
    [
      ["sess_t1-main", newPaths.alpha, newPaths.alpha],
      ["sess_t3-run", newPaths.beta2, newPaths.beta2],
    ],
  );
  assert.deepEqual(
    rows(newStores.tasksIndex, "task_group_admissions").map((row) => [row.task_id, row.workspace_key]),
    [
      ["sess_t1-main", newPaths.alpha],
      ["sess_t3-run", newPaths.beta2],
    ],
  );
  // A task whose folder is here is never moved, whatever the mappings say about its folder.
  const untouched = rows(newStores.tasksIndex, "tasks", "WHERE task_id = 'sess_t1-main'")[0];
  assert.equal(untouched.workspace_path, newPaths.alpha);
  // A third time: everything is where it should be, and nothing is written.
  const third = await runImport(importOptions({ archive: file, apply: true }));
  assert.equal(third.plan.writes, 0);
  // Without saying where the folder is again: the project is known by its id, so it is not imported a second time.
  const fourth = await runImport(importOptions({ archive: file, apply: true, map: maps, allowedUnresolved: [oldPaths.beta] }));
  assert.equal(fourth.plan.writes, 0);
  assert.equal(rows(newStores.tasksIndex, "projects").length, 3);
  assert.deepEqual(rows(newStores.tasksIndex, "project_roots", "WHERE project_id = ?", projectID).map((row) => row.root_path), [newPaths.beta2]);
});

test("IMP24", "what an import left without a folder is found on this computer for as long as its folder is not here", async () => {
  await freshTarget();
  const none = { taskCount: 0, projectCount: 0, folders: [] };
  assert.deepEqual(await tasksWithoutFolder(newHome), none);
  // The first import happens before the folder has arrived.
  const maps = importOptions().map.filter((entry) => !entry.startsWith(`${oldPaths.beta}=`));
  await runImport(importOptions({ apply: true, map: maps, allowedUnresolved: [oldPaths.beta] }));
  assert.deepEqual(await tasksWithoutFolder(newHome), {
    taskCount: 1,
    projectCount: 1,
    folders: [{ path: oldPaths.beta, project: "beta (imported)", taskCount: 1 }],
  });
  // Read only, so it is said while ZCode is open too: nothing changed.
  await mkdir(newPaths.beta2, { recursive: true });
  await runImport(importOptions({ apply: true }));
  assert.deepEqual(await tasksWithoutFolder(newHome), none);
  // A computer where ZCode never ran has nothing to look at.
  assert.deepEqual(await tasksWithoutFolder(join(root, "nowhere", ".zcode")), none);
});

test("IMP19", "a metadata-only export imports tasks without sessions", async () => {
  await freshTarget();
  const { plan } = await runImport(importOptions({ archive: metadataOnlyArchive.outDir, apply: true }));
  assert.equal(plan.counts.tasksImported, 6);
  assert.equal(rows(newStores.tasksIndex, "tasks").length, 6);
  assert.equal(rows(newStores.cliDb, "session").length, 0);
});

// ---- Command line ---------------------------------------------------------------------------

const bin = join(here, "..", "bin", "zcode-migrate.mjs");

/** Runs the command-line entry point the way a user does. Never throws: the exit code is in the result. */
function cli(args) {
  const env = { ...process.env };
  // Under ZCode's bundled runtime, process.execPath is the Electron binary, which needs this to behave as Node.
  if (process.versions.electron) env.ELECTRON_RUN_AS_NODE = "1";
  return execFileAsync(process.execPath, [bin, ...args], { cwd: root, env }).then(
    ({ stdout, stderr }) => ({ code: 0, stdout, stderr }),
    (error) => ({ code: error.code ?? 1, stdout: error.stdout ?? "", stderr: error.stderr ?? "" }),
  );
}

function cliImport(args = [], options = importOptions()) {
  const mapped = options.map.flatMap((entry) => ["--map", entry]);
  return cli(["import", "--archive", options.archive, "--zcode-home", newHome, ...mapped, ...args]);
}

test("CLI01", "--help and a bare invocation print usage and exit 0", async () => {
  for (const args of [["--help"], []]) {
    const result = await cli(args);
    assert.equal(result.code, 0, result.stderr);
    assert.match(result.stdout, /zcode-migrate export/);
    assert.match(result.stdout, /zcode-migrate import/);
  }
});

test("CLI02", "export lists every project with its folders and task counts, and writes what the library writes", async () => {
  const options = { zcodeHome: oldHome, includeAutomations: true };
  const library = await runExport({ ...options, out: join(root, "export-for-cli-comparison") });
  const result = await cli(["export", "--zcode-home", oldHome, "--out", join(root, "export-cli"), "--include-automations"]);
  assert.equal(result.code, 0, result.stderr);
  assert.match(result.stdout, /alpha\s+\(2 folders, 3 tasks\)/);
  assert.match(result.stdout, /beta\s+\(1 folder, 1 task\)/);
  assert.match(result.stdout, /\(not in any project\)\s+\(3 tasks\)/);
  assert.ok(result.stdout.includes(oldPaths.alphaExtra), "every folder is listed");
  const files = Object.keys(JSON.parse(await readFile(join(root, "export-cli", "manifest.json"), "utf8")).files).sort();
  assert.deepEqual(files, Object.keys(library.manifest.files).sort());
});

test("CLI03", "import without --apply prints the plan, exits 0 and writes nothing", async () => {
  await freshTarget();
  const before = [dump(newStores.tasksIndex), dump(newStores.cliDb)];
  const result = await cliImport(["--json"], importOptions());
  const plan = JSON.parse(result.stdout);
  assert.equal(plan.applied, false);
  assert.equal(plan.counts.tasksImported, 6);
  assert.deepEqual([dump(newStores.tasksIndex), dump(newStores.cliDb)], before);
});

test("CLI04", "the plan shows every project and where its folder goes", async () => {
  await freshTarget();
  const result = await cliImport();
  assert.equal(result.code, 0, result.stderr);
  assert.match(result.stdout, /plan only, nothing was written/);
  assert.match(result.stdout, /same git remote/);
  assert.match(result.stdout, /merge\s+alpha/);
  assert.match(result.stdout, /create\s+beta/);
  assert.ok(result.stdout.includes(newPaths.alpha), "a project's folder is printed as a path");
  assert.doesNotMatch(result.stdout, /\[object Object\]/);
});

test("CLI05", "import --apply reports what it imported; a repeat reports nothing to write", async () => {
  await freshTarget();
  const first = await cliImport(["--apply", "--allow-running"]);
  assert.equal(first.code, 0, first.stderr);
  assert.match(first.stdout, /Done\. 6 task\(s\) imported/);
  const again = await cliImport(["--apply", "--allow-running"]);
  assert.equal(again.code, 0, again.stderr);
  assert.match(again.stdout, /Nothing to write/);
});

test("CLI06", "a blocked plan, a damaged export and an unknown option exit 1", async () => {
  await freshTarget({ beta2: false });
  const blocked = await cliImport(["--apply", "--allow-running"]);
  assert.equal(blocked.code, 1);
  assert.match(blocked.stdout, /blocked, nothing was written/);

  const tampered = join(root, "export-tampered");
  await copyTree(archive.outDir, tampered);
  await appendFile(join(tampered, "tasks.json"), " ");
  const damaged = await cliImport([], importOptions({ archive: tampered }));
  assert.equal(damaged.code, 1);
  assert.match(damaged.stderr, /does not match its manifest hash/);

  const unknown = await cli(["frobnicate"]);
  assert.equal(unknown.code, 1);
  assert.match(unknown.stderr, /Unknown command "frobnicate"/);
});

// ---- ZCode Transfer: what the apps need, and the page ---------------------------------------

registerAppScenarios(test, {
  root,
  oldHome,
  oldPaths,
  newHome,
  // Read when a scenario runs: the new computer is rebuilt by the scenarios themselves.
  get newPaths() {
    return newPaths;
  },
  get newStores() {
    return newStores;
  },
  archive,
  freshTarget,
  restoreOldComputer,
  importOptions,
  importedTarget,
  cli,
  cliImport,
  copyTree,
  doctor,
  insert,
  DatabaseSync,
  backgroundNotice,
  ownConversation,
  initGitRepo,
  rows,
  dump,
  rejects,
  ALPHA_REMOTE,
});

// ---- Runner ---------------------------------------------------------------------------------

// ONLY=IMP03,GROUPS runs a subset; every scenario builds what it needs, so any subset is valid.
const only = process.env.ONLY ? new Set(process.env.ONLY.split(",")) : null;
let failed = 0;
let selected = 0;
for (const { id, title, fn } of tests) {
  if (only && !only.has(id)) continue;
  selected += 1;
  try {
    await fn();
    process.stdout.write(`ok    ${id.padEnd(7)} ${title}\n`);
  } catch (error) {
    failed += 1;
    process.stdout.write(`FAIL  ${id.padEnd(7)} ${title}\n${error.stack ?? error}\n`);
  }
}
process.stdout.write(`\n${selected - failed}/${selected} passed\n`);
if (process.env.KEEP) process.stdout.write(`Kept ${root}\n`);
else await rm(root, { recursive: true, force: true });
process.exit(failed === 0 ? 0 : 1);
