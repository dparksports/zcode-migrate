# Settings: export and import of projects and tasks

Requested by the user (approved in design review on 2026-12-24): when moving to another Mac, take this Mac's ZCode projects and the tasks under them, including their conversation history, and keep using them on the new machine. The ZCode repository currently offers no cross-machine path. Its migration backups (`packages/shared/src/sqlite-migrations`) exist only to serve schema migrations, and `restore` has no user-facing entry point. `copyDataDirectory` only relocates the data directory on the same machine, and its exclusion list (`isExcludedMigrationFile` in `paths.ts`) does not exclude credentials. The Source Server workspace-key merge (`sourceServerWorkspaceAliasRepo.ts`) is a row-level merge within one machine. This specification defines a portable export and a merging import.

The first version ships as the standalone CLI prototype in this repository (`zcode-migrate export|import`). The specification states product rules; items marked *not covered by the prototype* are outside the first version's acceptance.

## Behavior

### Entry points and data facts

- The data root is `{dataBaseDir}/.zcode` (`~/.zcode` by default; it must be passed explicitly when the data directory was relocated in Settings). Two databases are involved:
  - `v2/tasks-index.sqlite`: the desktop index. `projects`, `project_roots`, `hosts`, `tasks`, the task-group tables, `automations`, `task_purge`.
  - `cli/db/db.sqlite`: the agent session store. `session`, `message`, `part`, `todo`, `session_entry`, `session_input`.
- The two are joined by a single id: `tasks.task_id = session.id` (`sess_…`). Subagent sessions (`sess_subagent_…`, whose `parent_id` points at their parent) have no task row; they belong to the parent task's conversation.
- The installed schema can be ahead of the public source (0.18.4, for example, already has `pinned_revision`, `cli_title` and other columns). Both sides are therefore column-driven; nothing enumerates a whole row.
- Export may run while ZCode is running: both databases are copied through SQLite's online backup API and opened read-only throughout. Import requires ZCode to be quit (it checks Electron's single-instance lock; a stale lock does not count as running).
- When the export finishes it lists every project with its folders and task count, and the number of tasks that belong to no project.

### Export scope

| Exported | Rule |
| --- | --- |
| Projects | Rows in `projects` with `host_id='local'` that are not deleted, with their `project_roots`. Each root records whether it still exists and its `git remote get-url origin` (empty when that fails); both exist only to help matching on import. |
| Tasks | Rows in `tasks` with `deleted=0`, a local host, `cli_deleted` not 1, a non-remote identity (`workspace_identity` does not start with `remote:`), and no entry in `task_purge`; archived tasks included. A task whose project was removed is exported as uncategorized (`project_id` set to null) and counted in a warning. |
| Sessions | For each task, its session tree (the task's own session plus every descendant) and its `message`, `part`, `todo`, `session_entry`, `session_input` rows. |
| Groups | All of `task_groups`; the rows of `task_group_members`, `task_group_admissions`, `task_group_workspace_bootstraps` and `task_group_view_node_orders` that belong to an exported task or group. |
| Snapshot files | `v2/sessions/{hash}/{taskId}[.deleted].json` (backups of tasks imported from Claude Code). Not included with `--metadata-only`. |
| Automations | Only with an explicit `--include-automations`, and only the definition columns, never runtime state. |
| Not exported | `credentials.json`, `provider_config.json`, `certs/`, `bot-*.json`, Electron session data, logs, the `rollout/*.jsonl` debug logs, `off_peak_tasks` (they carry server-side tickets), remote hosts and the remote-project cache, the migration ledger tables. |
| Not covered by the prototype | `session_task_link` and the `workflow_*` and `dwf_*` run journals (the run tracks of script and dynamic workflows), the usage tables (`model_usage`, `turn_usage`, `tool_usage`), `input_history`, `permission`, per-session file directories (`cli/{artifacts,exec,agents,sessions}/<sid>`). The export lists the counts it leaves behind. CLI sessions that have no task row in the index are not exported either, and are counted in a warning. |

Export normalization: `task_status='running'` is transient and is exported as null, with `meta_json.status` removed to match; `completed` and `error` are kept as they are.

### Export format

```text
zcode-export-<date>/
  manifest.json          format, formatVersion=1, createdAt, appVersion, platform, dataRoot,
                         both migration ledgers, per-file sha256 and size, row counts, warnings
  projects.json          projects and project_roots rows, each root's existence and git remote, group-table rows
  tasks.json             tasks rows (original column names and values)
  sessions/<task_id>.json the rows of the session tree: grouped by session, parents first; by sequence within a session
  snapshots/<hash}/…     v2/sessions snapshot files
  automations.json       optional
```

- A row is an object from column name to value; the columns present in a row are the columns the source database had at the time. `message.data`, `part.data` and the like keep their original strings and are not re-serialized.
- The export is deterministic: two exports of the same data produce identical per-file sha256 values, `createdAt` aside.
- An export contains no credentials, but it does contain every exported conversation and the old machine's absolute paths. Treat it accordingly.
- Code repositories do not travel with the export; the git remote in the manifest only makes cloning on the new machine more convenient.

### Import flow

`zcode-migrate import --archive <dir>` only prints a plan by default; nothing is written without `--apply`.

1. **Verify**: `format` and `formatVersion`; the size and sha256 of every file; file paths must be relative to the export; a `task_id` may only contain `[A-Za-z0-9_-]`.
2. **Check the target**: both databases must already exist (ZCode must have been started at least once on the new machine). A missing required table or column aborts the import; a missing optional table drops the corresponding rows with a warning. Rows are written by column intersection: columns the target lacks are dropped, columns the export lacks take the target's defaults. An export whose `appVersion` is newer than the target's is refused with a prompt to upgrade first.
3. **Map paths**. Three sources, merged and applied by longest prefix on path-segment boundaries, once each:
   - explicit `--map OLD=NEW`;
   - implicit: the old data root maps to the new one (this covers tasks in the default workspace, `workspace/default`);
   - automatic: a project root that is still missing afterwards is mapped to the folder of a project that is already open in ZCode on this machine, exists, and has the same git remote — when exactly one does. With several candidates nothing is mapped and a warning is raised.
   - A project root, task working directory or session directory that still does not exist afterwards is *unresolved*. Unresolved paths block the import by default and are listed one by one in the plan. `--allow-unresolved` lets the import proceed: mapped paths are written as mapped, unmapped ones keep their old value.
4. **Back up**: when there is something to write, `--apply` first snapshots both databases to `{dataRoot}/import-backups/<timestamp-id>/`. Each file is self-contained (checkpointed on close, no `-wal`/`-shm` left behind), passes `integrity_check`, and is described in a `backup.json` with file hashes and restore steps. With nothing to write, no backup is taken and no transaction is opened.
5. **Write in one transaction**: connect to the index database, `ATTACH` the session store, `BEGIN IMMEDIATE`, and proceed in the order below; any failure rolls everything back. Every statement is a plain `INSERT`: whether a row is skipped is decided by the plan from its idempotency key, and a constraint violation always fails the import. Rows are never dropped silently.
   - **hosts**: add the `local` row when it is missing.
   - **projects**: match the remapped roots against the new machine's undeleted local projects. A match is reused and gains the roots it lacks. Otherwise a project is created, positioned at the end, keeping its exported `project_id` unless that id is taken. A project whose name is already used by a project with different folders is imported as `<name> (imported)`; the existing project is not touched (`idx_projects_host_name`).
   - **sessions**: the session tree is written parents first. A session is skipped when the target already has its id, when it is in `session_purge`, or when its parent is. `directory`, `path` and `owner_project_path` follow the mappings; `project_id` is recomputed when a path changed; `workspace_id` stays null for local sessions. `message` and `part` rows are written in source `sequence` order and carry `sequence` explicitly, so that the auto-increment trigger cannot renumber them by insertion order.
   - **automations**: skipped when the target already has the `automation_id`; otherwise written paused.
   - **tasks**: rewritten as described below, then written. A task the target already has (`host_id='local'` and the same `task_id`) is skipped, and so is a task whose `task_id` is in `task_purge`, which would otherwise trip `task_purge_insert_guard`.
   - **groups**: decided by primary key. Rows the target already has are left alone; the rest are written. `workspace_key` is rewritten in member, admission and bootstrap rows, and member rows of tasks that were not imported are dropped.
6. **Publish**: after the transaction commits, snapshot files are written to `v2/sessions/{new hash}/` (an existing file is not overwritten) and `import-report.json` is written to the backup directory.

### Columns rewritten on import

| Column | Rule |
| --- | --- |
| `workspace_path`, `root_path` | Follow the mappings. |
| `workspace_key` | Recomputed from the rewritten `workspace_path` and `workspace_identity` (`resolveWorkspaceKey`). |
| `execution_directories` | Each element of the JSON array is mapped. |
| `worktree_root` | Set to null. The worktree task becomes an ordinary task: `workspace_path`, `root_path` and the session's `directory`/`path` point at the owning repository (`session.owner_project_path`, or else the project's primary folder), and `execution_directories` is cleared. The worktree does not exist on the new machine, so `root_path` must not be left pointing at a folder that is not there. |
| `project_id`, `host_id` | Mapped to the new machine's project id (null when the project was not imported); `host_id='local'`. |
| `handoff_pending` | Only OWNERSHIP_DECIDED survives: 8 when the task has a project, otherwise the source's own bit. The DELETE, TITLE and ORPHAN bits are dropped, because the reconciler would otherwise replay a delete or rename against the freshly imported session (`task-facts/index.ts`). |
| `cron_automation_id` | Kept when the automation is imported or already present, otherwise null. `off_peak_task_id` is set to null. |
| `meta_json` | `workspacePath` and `changeSummary.files[].path` follow the mappings; `status='running'` is removed; `pendingInteraction` is removed. A value that does not parse is kept as it was and reported. |
| `pinned_revision`, `archived_revision` | Not written. The target's own trigger `task_organization_revisions_insert` mints a new value on every insert; an imported value would not be used. |
| `session.project_id` | Recomputed as `projectIdFromDirectory(owner_project_path ?? directory)` when a path changed. |
| Snapshot directory name | The first 12 hex digits of `sha256(workspaceKey)`, recomputed from the new paths. |
| Every other column | Carried as-is, including columns that do not exist in the public source (such as 0.18.4's `cli_title`, `cli_created_at`, `cli_last_outcome`). The report lists the columns carried as-is and those dropped because the target lacks them. |

Absolute paths inside `message` and `part` (tool inputs, read-file state, subagent output files) are not rewritten. They are the historical record; on resume, file state that cannot be read is skipped rather than failing the resume.

### Idempotency and failure

- Idempotency keys: a project by `(host_id, root_path)`, a task by `(host_id, task_id)`, a session by `session.id`, groups and automations by their tables' primary keys. Re-running an interrupted import only fills in what is missing; when everything is already present it writes nothing.
- A single transaction covers both databases, so a failure never leaves a task without its session or a session without its task. The second case matters most: a CLI session with no row in the index is adopted by whichever workspace the desktop is subscribed to at its next snapshot, rather than by the project it belongs to.
- The import creates no tables, writes no settings file and reads no credentials.

## Timing and ownership

```text
Export
ZCode (may be running) ── online backup API ──▶ temporary snapshots (tasks-index.sqlite, db.sqlite)
temporary snapshots ── read-only queries ──▶ export: manifest / projects / tasks / sessions/<task_id> / snapshots
```

```text
Import --apply
verify manifest and hashes → check target schema and version → build path maps → build the plan
→ nothing to write ─────────────────────────────▶ done (no backup, no transaction)
→ back up both databases to import-backups/<id>/ and run integrity_check
→ one transaction (index database with the session store ATTACHed): hosts → projects → sessions → automations → tasks → groups → COMMIT
→ write v2/sessions snapshots → write import-report.json
any step failing: ROLLBACK, both databases exactly as before the import; the backup directory is kept
```

- Ownership: the export is the only thing that crosses between machines. Both databases are written in a single transaction on the target machine, and the prototype is the only writer (which is why ZCode must be quit).
- After an import, the task rows are the source of truth for the task list and the CLI session store is the source of truth for conversation content; one transaction keeps the two consistent.

## Architecture

The prototype: this repository, no dependencies, Node 24's built-in `node:sqlite`. When no `node` is on the PATH it uses the Node runtime bundled with the ZCode desktop app.

| Module | Responsibility |
| --- | --- |
| `bin/zcode-migrate.mjs` | Argument parsing; plan and result output |
| `lib/sqlite.mjs` | Read-only open (`readOnly` plus `query_only`), online-backup snapshots, table and column introspection, plain `INSERT` |
| `lib/paths.mjs` | Re-implementations of ZCode's path-derived ids, and the longest-prefix path mapper |
| `lib/tables.mjs` | The table and column vocabulary both directions share, row order, parents-first sessions, version comparison |
| `lib/archive.mjs` | Reading and writing the export, with its sha256 manifest |
| `lib/export.mjs`, `lib/import.mjs` | Selection and normalization; planning and transactional writing |
| `test/e2e.mjs` | End-to-end scenarios (see Tests) |
| `ci.sh` | The CI pipeline, run locally before a release |

Where it would integrate into ZCode (follow-up, not implemented):

- Commands: add `export` and `import` to `apps/zcode-cli/packages/cli/src/run.ts`, modeled on `storage-migrate`.
- Session writing: add a method to `SessionStore` that commits a session tree in one go, with a payload shaped like `ForkCommitBundle` (`session-store.port.ts`), replacing the prototype's generic row inserts.
- Replace the equivalent functions in `lib/paths.mjs` with the native ones from `@zcode/shared` and `packages/services`.
- UI: an "Export…" item under Settings → Data and statistics; a "Import from another Mac" step in the onboarding migration wizard (`docs/onboarding-external-agent-import-steps.md`).
- An in-app import has to coexist with a running Host. It should use the phased ledger of `sourceServerWorkspaceAliasRepo.ts` (back up → session store → index → done) in place of the prototype's "quit the app and use one transaction".

## Tests

The prototype is verified by `test/e2e.mjs` in a temporary directory. It builds two synthetic machines from the schema of ZCode 0.18.4 (`test/fixtures/schema/`: table, index and trigger definitions only, no data). After the old machine has been exported, its folders are removed, to stand in for "another computer". No real data directory is read. The ids below are the scenario ids; a `b` suffix marks a further scenario under the same item.

Export:

- EXP01: after an export the two source database files have the same sha256; two exports of the same data produce identical per-file hashes, `createdAt` aside.
- EXP02: deleted tasks, tasks in `task_purge`, tasks of a remote host or with a remote identity, tasks with `cli_deleted`, and removed or remote projects do not enter the export.
- EXP03: subagent sessions are exported with their parent task; `message` and `part` rows keep the source's row count and `sequence`, and rows written out of physical order come out sorted by `sequence`.
- EXP04: `task_status='running'` is exported as null, `meta_json` has no `status`, and the task is counted in a warning.
- EXP05: the manifest records each file's sha256; an export with a modified or missing file is refused.
- EXP06: the export contains only the five kinds of file the specification names.
- EXP07: a worktree task is exported as it was, with `worktree_root` intact in the export.
- EXP08: automations are not exported by default; with `--include-automations` only definition columns are. With `--metadata-only` there are no session files and no snapshot files.
- EXP09: a task whose project was removed is exported as uncategorized and counted in a warning.

Import:

- IMP01: without `--apply` only a plan is printed; the target databases are unchanged and no backup directory is created.
- IMP02: `--map`, the implicit data-root mapping and git-remote matching all reach the plan; mappings apply by longest prefix on segment boundaries, and `/a/b` does not rewrite `/a/bc`.
- IMP03: `workspace_key`, `session.project_id` and the snapshot directory hash follow the new paths.
- IMP04: a path that does not exist after mapping blocks the import by default; `--allow-unresolved` lets it proceed, and the target of an explicit mapping is written as mapped even when it does not exist.
- IMP05: a project with the same folders is reused and gains the roots it lacks; a new project is positioned at the end.
- IMP06: a project whose name is taken by a project with different folders is imported as `<name> (imported)`; the existing project is unchanged.
- IMP07: the first import brings exactly the expected rows; importing the same export a second time writes nothing, takes no backup, and leaves the databases unchanged.
- IMP08: a task in the target's `task_purge` is skipped, and so are its session and messages.
- IMP09: `handoff_pending` keeps only the OWNERSHIP_DECIDED bit; the source's delete, rename and orphan bits are dropped.
- IMP10: sessions are written parents first; `message` and `part` rows land in physical `sequence` order, and their content hashes match the export.
- IMP11: a worktree task becomes an ordinary task, and both the task and its sessions point at the owning repository.
- IMP12: `meta_json.workspacePath` and the `changeSummary` paths follow the mappings, `pendingInteraction` and a running `status` are removed, and a value that does not parse is kept and reported.
- IMP13: automations are imported paused and pointed at the new folders; an automation the target already has is left alone. An automation missing a required column fails the whole import and rolls it back instead of being dropped silently.
- IMP14: a failure after the tasks are written rolls back both databases, and the next import succeeds; a foreign-key violation inside the transaction rolls everything back as well.
- IMP15: an export whose `appVersion` is newer than the target's is refused.
- IMP16: `--apply` leaves self-contained snapshots of both databases in `import-backups/<id>/` with a `backup.json`; the snapshots hold the pre-import state.
- IMP17: the import is refused while ZCode is running; a stale lock pointing at a process that has exited does not count as running.
- IMP18: columns the prototype does not know are carried as-is and listed in the report; `pinned_revision` is minted again by the target's trigger.
- IMP19: a `--metadata-only` export imports task rows only, with no sessions.
- IMP20: groups follow their tasks; member rows and node-order rows of tasks that were not imported are dropped.

Command line:

- CLI01: `--help` and an invocation without arguments print usage and exit 0.
- CLI02: `export` exits 0, lists every project with its folders and task counts, and writes the same files as the library.
- CLI03: `import` without `--apply` exits 0 and writes nothing.
- CLI04: the plan shows every project and where its folder goes.
- CLI05: `import --apply` reports what it imported; a repeat reports that there is nothing to write.
- CLI06: a blocked plan, a damaged export and an unknown command exit 1.
