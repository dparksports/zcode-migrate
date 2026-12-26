# Settings: export and import of projects and tasks

Requested by the user (approved in design review on 2026-12-24): when moving to another Mac, take this Mac's ZCode projects and the tasks under them, including their conversation history, and keep using them on the new machine. The ZCode repository currently offers no cross-machine path. Its migration backups (`packages/shared/src/sqlite-migrations`) exist only to serve schema migrations, and `restore` has no user-facing entry point. `copyDataDirectory` only relocates the data directory on the same machine, and its exclusion list (`isExcludedMigrationFile` in `paths.ts`) does not exclude credentials. The Source Server workspace-key merge (`sourceServerWorkspaceAliasRepo.ts`) is a row-level merge within one machine. This specification defines a portable export and a merging import.

The first version ships as the standalone CLI prototype in this repository (`zcode-migrate export|import`). The specification states product rules; items marked *not covered by the prototype* are outside the first version's acceptance.

A second implementation (approved in design review on 2026-12-25) brings the same rules to people who do not use a command line. The engine is ported to Swift (`app/Sources/ZCodeMigrateCore`), with the scenarios below as its tests and a cross-check against the JavaScript tool, and a native Mac app, **ZCode Transfer**, is built on it. The rules above and below are the app's rules too; what the app adds is described under [The Mac app](#the-mac-app-zcode-transfer).

A third front end (approved on 2026-12-25) brings the same screens to Windows 11 and Ubuntu, where there is no Mac app: the JavaScript engine serves the flow to one page in the person's own browser. It is described under [The page](#the-page-zcode-transfer-on-windows-11-and-ubuntu).

## Behavior

### Entry points and data facts

- The data root is `{dataBaseDir}/.zcode` (`~/.zcode` by default; `dataBaseDir` is `ZCODE_DATA_BASE_DIR` when that is set, which the command lines and the page read as ZCode does, and it must be passed explicitly when the data directory was relocated in Settings in any other way). Two databases are involved:
  - `v2/tasks-index.sqlite`: the desktop index. `projects`, `project_roots`, `hosts`, `tasks`, the task-group tables, `automations`, `task_purge`.
  - `cli/db/db.sqlite`: the agent session store. `session`, `message`, `part`, `todo`, `session_entry`, `session_input`.
- The two are joined by a single id: `tasks.task_id = session.id` (`sess_…`). Subagent sessions (`sess_subagent_…`, whose `parent_id` points at their parent) have no task row; they belong to the parent task's conversation.
- The installed schema can be ahead of the public source (0.18.4, for example, already has `pinned_revision`, `cli_title` and other columns). Both sides are therefore column-driven; nothing enumerates a whole row.
- Export may run while ZCode is running: both databases are copied through SQLite's online backup API and opened read-only throughout. Import requires ZCode to be quit (it checks Electron's single-instance lock; a stale lock does not count as running; on Windows, which keeps no lock file, it asks the system whether `ZCode.exe` is running).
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
3. **Map paths**. Three sources, merged and applied by longest prefix on path-segment boundaries, once each. Windows paths are matched as Windows treats them: either slash is a separator and letter case does not matter, and what follows a mapping is written with the slash of the folder it is mapped to, so that the result is the string ZCode writes on the target, whatever system the export came from:
   - explicit `--map OLD=NEW`;
   - implicit: the old data root maps to the new one (this covers tasks in the default workspace, `workspace/default`);
   - automatic: a project root that is still missing afterwards is mapped to the folder of a project that is already open in ZCode on this machine, exists, and has the same git remote — when exactly one does. With several candidates nothing is mapped and a warning is raised.
   - A project root, task working directory or session directory that still does not exist afterwards is *unresolved*. Unresolved paths block the import by default and are listed one by one in the plan. `--allow-unresolved` lets the import proceed: mapped paths are written as mapped, unmapped ones keep their old value. The screens can let one missing folder through and still hold the import for another, by naming the paths that were agreed to.
4. **Back up**: when there is something to write, `--apply` first snapshots both databases to `{dataRoot}/import-backups/<timestamp-id>/`. Each file is self-contained (settled into rollback-journal mode before it is closed, so that no `-wal`/`-shm` is left behind and it opens read-only anywhere), passes `integrity_check`, and is described in a `backup.json` with file hashes and restore steps. With nothing to write, no backup is taken and no transaction is opened.
5. **Write in one transaction**: connect to the index database, `ATTACH` the session store, `BEGIN IMMEDIATE`, and proceed in the order below; any failure rolls everything back. Every statement is a plain `INSERT`: whether a row is skipped is decided by the plan from its idempotency key, and a constraint violation always fails the import. Rows are never dropped silently.
   - **hosts**: add the `local` row when it is missing.
   - **projects**: match the remapped roots against the new machine's undeleted local projects. A match is reused and gains the roots it lacks. Otherwise a project is created, positioned at the end, keeping its exported `project_id` unless that id is taken. A project whose name is already used by a project with different folders is imported as `<name> (imported)`; the existing project is not touched (`idx_projects_host_name`). Before any of that: a local, undeleted project with the file's own `project_id` is that project, brought over by an earlier import of this file (ids are minted once, when a project is made). It is never imported a second time. A folder of it that is not on this computer is pointed at the folder found now, when the mapping leads to one that is here (`repoint`); otherwise it gains the folders it lacks, only ones that are here (`merge`).
   - **sessions**: the session tree is written parents first. A session is skipped when the target already has its id, when it is in `session_purge`, or when its parent is. `directory`, `path` and `owner_project_path` follow the mappings; `project_id` is recomputed when a path changed; `workspace_id` stays null for local sessions. `message` and `part` rows are written in source `sequence` order and carry `sequence` explicitly, so that the auto-increment trigger cannot renumber them by insertion order. A `session_input` row whose id this computer already has for another session is written under a new id (`session_input.id` below); the plan counts them and says so beforehand. A task already on this computer whose folder is not here is pointed at the folder this import has for it, once that one is here: only its path columns change (`workspace_path`, `workspace_key`, `root_path`, `execution_directories`, the paths inside `meta_json`), and the path columns of its conversations (`directory`, `path`, `owner_project_path`, then `project_id`). Everything else about them stays as this computer has it. A task whose folder is here is never moved.
   - **automations**: skipped when the target already has the `automation_id`; otherwise written paused.
   - **tasks**: rewritten as described below, then written. A task the target already has (`host_id='local'` and the same `task_id`) is skipped, and so is a task whose `task_id` is in `task_purge`, which would otherwise trip `task_purge_insert_guard`.
   - **groups**: decided by primary key. Rows the target already has are left alone; the rest are written. `workspace_key` is rewritten in member, admission and bootstrap rows, and member rows of tasks that were not imported are dropped. A task that is already here is keyed by where it is on this computer, not by where the file would put it; when such a task is pointed at a new folder, its member and admission rows follow it instead of a second row being written beside them.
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
| `session_input.id` | Kept, unless this computer already has it for another session; then `<old id>:<session id>`, and `<old id>:<session id>:<n>` from 2 on while that is taken too. ZCode names the notice of a finished background task from a counter that starts again at 1 with every launch (`runtime_command_6`), so every computer has such ids, each for one of its own sessions; left as it is, the import would fail on the first one they share. Nothing an import writes refers to an input's id (`session_target.active_input_id` belongs to a table that is not carried), so a new id breaks nothing. Every other transcript id is random or built from the session's own id, and is kept. |
| Snapshot directory name | The first 12 hex digits of `sha256(workspaceKey)`, recomputed from the new paths. |
| Every other column | Carried as-is, including columns that do not exist in the public source (such as 0.18.4's `cli_title`, `cli_created_at`, `cli_last_outcome`). The report lists the columns carried as-is and those dropped because the target lacks them. |

Absolute paths inside `message` and `part` (tool inputs, read-file state, subagent output files) are not rewritten. They are the historical record; on resume, file state that cannot be read is skipped rather than failing the resume.

### Idempotency and failure

- Idempotency keys: a project by `(host_id, root_path)`, a task by `(host_id, task_id)`, a session by `session.id`, groups and automations by their tables' primary keys. Re-running an interrupted import only fills in what is missing; when everything is already present it writes nothing.
- A single transaction covers both databases, so a failure never leaves a task without its session or a session without its task. The second case matters most: a CLI session with no row in the index is adopted by whichever workspace the desktop is subscribed to at its next snapshot, rather than by the project it belongs to.
- The import creates no tables, writes no settings file and reads no credentials.
- **Folders that arrive later.** The first import often happens before the code has. A project brought over without its folder is history until the folder is on this computer: ZCode starts a new task only in a project whose main folder exists (its own rule, `project.primaryRootMissing`), and a task whose folder is missing cannot run a command, because ZCode starts the task's shell in that folder and does not check that it exists (the failure surfaces as `spawn /bin/zsh ENOENT`). Importing the same file again once the folder is here, with the folder found or chosen, points the project, its tasks and their conversations at it; nothing is imported a second time and nothing else is touched. The report counts them (`projectsRepointed`, `tasksRepointed`, `sessionsRepointed`), and the screens say before and after what a project without a folder means.
- **When the old computer's file is not at hand.** What an earlier import left without a folder is found on this computer alone: `tasksWithoutFolder` reads the task index, read-only so that it may be asked while ZCode is open, and counts by folder the tasks that are here and whose folder is not, with their projects' names. The screens say so where a file is opened, and offer to point them at their folders. That saves this computer's own state as a transfer file, the same export without the automations, and opens it as a file from the old computer would be: what is already here is only pointed at the folders, never imported a second time. The file saved for this goes when the person leaves it.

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

## The Mac app: ZCode Transfer

One window, for someone moving Macs who would rather not open a terminal. It follows the platform's human interface guidelines: system fonts, colours and controls only, so that it follows the person's appearance, accent colour and text size; one question per screen; the way forward on the right and the way back on the left along the bottom of the window; a progress message while work is going on; nothing destructive without a confirmation that says what is lost.

### Transfer file

`ZCode Transfer <yyyy-MM-dd>.zcodetransfer` is the export folder as one zip archive, with a single top-level folder, so that unpacking it by hand gives one folder rather than a scatter of files.

- It is read without extracting anything to disk: each entry is unpacked into memory, and only entries the manifest lists are looked at. Anything else in the archive is ignored and reported.
- The manifest's size and sha256 checks apply unchanged. An archive that names a path outside itself, or that is not a zip archive, is refused.
- Both command lines open the file as it is, and write one when `--out` ends in `.zcodetransfer`: the export is made beside the file, packed into it, and the copy beside it removed. A file that exists is not overwritten without `--force`. Folder entries that another zip tool listed on their own are skipped.

### Saving, on the old Mac

- Reads only. The export runs twice: once to show what there is, and again at the last moment when the file is saved, so that the file holds what ZCode knows right then. Automations are always counted in the preview, so that the person sees that there are some before deciding whether they travel.
- The screen lists each project with its folders and task count, marks folders that are missing on this Mac, and counts the tasks outside every project. Scheduled automations are included by choice; they travel switched off.
- The file goes where a save panel points; a folder that does not exist yet is created. A file that fails to be written is removed again.
- On a Mac where ZCode has never run, the screen says so instead of failing.
- What the engine reports is shown in words that need no command line. Advice about command-line options is not shown: the screens deal with those cases by showing the folders and asking what to do. A report the app has no words for is shown as it is, so that nothing is kept from the person.

### Bringing over, on the new Mac

- A file is opened chosen, dropped on the window, or double-clicked in Finder. The engine's planning step runs, which writes nothing.
- The screen shows, for each project, where each folder is on this Mac and how it was found (same git remote, same folder name, pointed at by hand, inside ZCode's own folder, or the same place as before), and whether the project is added to one already on this Mac or arrives under another name. Tasks outside every project are listed apart, with their folders. A task's own folder is listed when it is not its project's and it is missing, or somewhere else on this Mac than it was on the old one.
- Also shown: tasks already on this Mac (left alone), tasks deleted for good on this Mac (they do not come back), and automations that arrive switched off. Tasks already here that this import points at their folders, found now, are said too, and the project's row says "already here; pointed at its folder".
- A project whose main folder is not on this Mac is said to get no new task, and to have tasks that cannot run commands, until its folder is here, in the review and again on the done screen, with the way to mend it: once the folder is here, point it at the folder from the app, from the file or without one. Where a file is opened, the tasks already on this Mac without their folder are counted the same way, with an offer to point them at their folders. A folder left without says so on its line when it is the project's main folder.
- A file with nothing new in it is recognised as such: ZCode stays open and nothing is run.

### Finding folders

- A folder that is not on this Mac is listed with two ways out: point at the folder it became, or point once at the folder that holds the projects on this Mac, and the app searches it for every missing folder at once.
- The search matches by git remote first, then by folder name. A name is accepted when the missing folders do not share it, and exactly one folder of that name is in range, or exactly one of them is a repository. It never uses one local folder for two exported folders, it skips hidden folders and folders that hold dependencies or build output, and it is bounded: depth 5, 50,000 folders, 8 seconds.
- A folder nobody can find can be left out, which is `--allow-unresolved` for that path alone. The row says so, and offers to look again.
- "Bring over" stays disabled while a folder is missing and has been neither found nor left out.

### Writing, and undoing

- ZCode is asked to quit first, with a confirmation when it is running. If it will not quit, nothing happens. The import is then the engine's `--apply`, and ZCode is opened again if it was open.
- Each import's backup is listed on the first screen as "Brought over earlier" and can be put back. The confirmation says that anything done in ZCode since that import is lost as well. A backup that has been put back records `restoredAt` in its `backup.json` and is not offered again.
- If a folder that was there a moment ago is gone when the import runs, the engine holds back rather than writes half a plan; the screen returns to the list and says that nothing was brought over.

### Reading a database ZCode has quit

The app reads ZCode's databases while ZCode is open, to save, and after ZCode has quit, to plan and to write.

- Both databases are in WAL mode. A WAL database whose owner has quit, and which ZCode's bundled SQLite has left without its `-wal` and `-shm` files, cannot be opened read-only by Apple's system SQLite: it answers "unable to open database file" (`SQLITE_CANTOPEN`).
- The engine makes one probing read when it opens a database read-only. When that read fails in exactly this way, it opens the file as immutable (`file:…?immutable=1`). That is safe here because nothing has the file open: the failure itself shows that there is no live owner. Reading still creates nothing beside the file, and the file is left as it was.
- A second database attached to the connection (the session store, during an import) is opened under the same kind of name.

### Desktop and data root

- Everything the app needs from the desktop goes through one protocol: save and open panels, Finder, whether ZCode is running, asking it to quit, opening it, and the lock files that show it is open. The tests and the screen renders supply their own stand-in, so that neither touches a real ZCode data root, quits anything or opens a window.
- The data root is `~/.zcode`, or the folder named in the app's defaults (`zcodeDataRoot`), for a Mac whose data folder was moved in ZCode's settings.
- A copy of what is being saved passes through a private folder in the temp directory, and nowhere else. It is removed the moment the transfer file has been written (or has failed to be), the folder goes away with the app, and folders left behind by a run that could not end cleanly are removed when the app next starts.
- Heavy work runs away from the main thread; the window stays responsive and says what is going on.
- The app is signed ad hoc when built from source. A Developer ID signature and notarization need Xcode's `notarytool` and an Apple Developer account.

## The page: ZCode Transfer on Windows 11 and Ubuntu

The Mac app's screens, in its design, as one page in the person's own browser, for the systems that have no app of their own. It follows the same human interface guidelines, as far as a page can: the system's own type, its own accent colour where the browser knows it, light or dark as the system is; one question per screen; the way forward on the right and the way back on the left; a message while work is going on; nothing destructive without a confirmation that says what is lost. Its icons are drawn for it, since the system's symbol set is licensed to apps only.

- **Nothing is installed and nothing leaves the computer.** A small program on the computer serves the page and runs the engine; the page asks it for every step and decides nothing itself.
- **The page is the computer's alone.** It is served on `127.0.0.1` only. The app opens one tab with a token in the part of the address a browser never sends to a server; the page takes it out of the address at once, keeps it for its tab only, and presents it with every request. A request without it, from another origin, or under another host name, is refused. The page may run no script and load nothing from anywhere but the app.
- **Saving hands the browser a download.** The file is made in a private folder in the temp directory, offered once to the browser, which saves it as a download, and removed the moment the person leaves the screen. It is offered again on request while the screen is shown.
- **A file is opened by dropping it on the page or choosing it with the browser's own file chooser.** The page hands the browser's copy to the app, which keeps it in its private folder under the file's own name, and removes it when the person goes back for another file or leaves. A file that is not a transfer file is refused in words that name it as the person knows it.
- **The page cannot close ZCode.** Where the Mac app closes ZCode for the import and opens it again, the page says that ZCode is open, waits, and checks before writing; after an import it offers to open ZCode.
- **Where the system has no folder chooser, a path can be typed in**, with `~` for the home folder; one that is not a folder is refused in words. Where there is one, it is the system's own: the dialog of Windows 11, of GNOME's or KDE's.
- **Undo is offered as in the Mac app**, with a confirmation that says that anything done in ZCode since the import is lost as well, and that ZCode has to be closed first.
- **The run ends with the tab.** When the page is unloaded it says goodbye; the app ends once the page has not come back within a minute (a reload comes straight back), or after an hour without a request, and removes its private folder. Folders left by a run that could not end cleanly are removed by the next run, a day later.
- **The launchers** are a batch file for Windows and a shell script for Ubuntu, with an installer that adds the Ubuntu one to the Activities. Each finds something with Node.js inside to run the engine: a Node.js of the person's own that can read ZCode's databases, or ZCode itself, run as Node.

## Architecture

The prototype: this repository, no dependencies, Node 22.13's or later built-in `node:sqlite`. When no `node` is on the PATH it uses the Node runtime bundled with the ZCode desktop app.

| Module | Responsibility |
| --- | --- |
| `bin/zcode-migrate.mjs` | Argument parsing; plan and result output; the `app` command that starts the page |
| `lib/sqlite.mjs` | Read-only open (`readOnly` plus `query_only`), online-backup snapshots, table and column introspection, plain `INSERT` |
| `lib/paths.mjs` | Re-implementations of ZCode's path-derived ids, and the longest-prefix path mapper, Windows paths included |
| `lib/tables.mjs` | The table and column vocabulary both directions share, row order, parents-first sessions, version comparison |
| `lib/archive.mjs` | Reading and writing the export, with its sha256 manifest |
| `lib/transfer-file.mjs` | The export as one zip file: written in place, read without unpacking |
| `lib/backups.mjs` | Listing an import's backups, and putting one back |
| `lib/project-locator.mjs` | The search for an old computer's project folders on the new one |
| `lib/warnings.mjs` | The engine's reports in plain words, for the screens |
| `lib/export.mjs`, `lib/import.mjs` | Selection and normalization; planning and transactional writing |
| `lib/app/flow.mjs` | The flow behind the screens: the counterpart of the Mac app's `TransferModel` |
| `lib/app/desktop.mjs` | What the flow needs from the computer, for Windows, macOS and the Linux desktops: whether ZCode is running, opening it, the folder chooser, opening the browser, showing a folder |
| `lib/app/server.mjs` | The local server that gives the page to one tab, and answers its requests one at a time |
| `web/` | The page, with no build step |
| `packages/` | The launchers for Windows and Ubuntu, and the script that builds the two downloads |
| `test/e2e.mjs`, `test/app-scenarios.mjs` | End-to-end scenarios (see Tests) |
| `ci.sh` | The CI pipeline, run locally before a release |

The second implementation is the Swift package under `app/`, built with the Command Line Tools (Swift 5.10 tools, macOS 13, Apple's system SQLite; no third-party package). The JavaScript tool remains the reference: the Swift engine must do what it does, which `app/Scripts/cross-check.sh` checks.

| Module | Responsibility |
| --- | --- |
| `app/Sources/ZCodeMigrateCore/` | The engine: the same export, import, archive and path rules; `TransferFile` (the zip container); `ProjectLocator` (the search for folders on the new Mac); backup listing and restore; the read-only open with its immutable fallback; `CommandLineTool` (the command line, callable in a process so that it can be tested) |
| `app/Sources/zcode-migrate/` | The Swift command line executable: the same commands, options and printed reports as `./run.sh` |
| `app/Sources/ZCodeTransferUI/` | The app apart from its bundle: `TransferModel` (the flow behind the screens, independent of any window), the `Platform` protocol and `MacPlatform`, the screens |
| `app/Sources/ZCodeTransfer/` | The app bundle's entry point |
| `app/Sources/TestWorld/` | The seeded pair of "Macs", the counterpart of the world `test/e2e.mjs` builds |
| `app/Sources/Snapshots/` | Drives the model through every screen and draws each one to an image, light and dark |
| `app/Tests/` | The engine's scenarios and the app's flows |

Where it would integrate into ZCode (follow-up, not implemented):

- Commands: add `export` and `import` to `apps/zcode-cli/packages/cli/src/run.ts`, modeled on `storage-migrate`.
- Session writing: add a method to `SessionStore` that commits a session tree in one go, with a payload shaped like `ForkCommitBundle` (`session-store.port.ts`), replacing the prototype's generic row inserts.
- Replace the equivalent functions in `lib/paths.mjs` with the native ones from `@zcode/shared` and `packages/services`.
- UI: an "Export…" item under Settings → Data and statistics; a "Import from another Mac" step in the onboarding migration wizard (`docs/onboarding-external-agent-import-steps.md`).
- An in-app import has to coexist with a running Host. It should use the phased ledger of `sourceServerWorkspaceAliasRepo.ts` (back up → session store → index → done) in place of the prototype's "quit the app and use one transaction".

## Tests

The prototype is verified by `test/e2e.mjs` in a temporary directory. It builds two synthetic machines from the schema of ZCode 0.18.4 (`test/fixtures/schema/`: table, index and trigger definitions only, no data). After the old machine has been exported, its folders are removed, to stand in for "another computer". No real data directory is read. The ids below are the scenario ids; a `b` or `c` suffix marks a further scenario under the same item.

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
- IMP02c: Windows paths match as Windows treats them, with either slash and in any letter case; what follows takes the slash of the target; a Windows path and a POSIX one are never taken for each other.
- IMP03: `workspace_key`, `session.project_id` and the snapshot directory hash follow the new paths.
- IMP04: a path that does not exist after mapping blocks the import by default; `--allow-unresolved` lets it proceed, and the target of an explicit mapping is written as mapped even when it does not exist.
- IMP04b: the screens can let one missing folder through, and still hold the import for another; the task keeps the path chosen for it.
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
- IMP16b: an import is put back from its backup, which then records that it was, so that it is not offered twice; a backup whose file does not match its record is refused, and nothing changes.
- IMP17: the import is refused while ZCode is running; a stale lock pointing at a process that has exited does not count as running.
- IMP17b: a probe says ZCode is running as well as a lock file does; Windows has a probe, the others a lock.
- IMP18: columns the prototype does not know are carried as-is and listed in the report; `pinned_revision` is minted again by the target's trigger.
- IMP19: a `--metadata-only` export imports task rows only, with no sessions.
- IMP20: groups follow their tasks; member rows and node-order rows of tasks that were not imported are dropped.
- IMP21: one transfer file carries the export and imports exactly as the folder does; a file that exists is not overwritten without `--force`; a file that is not a transfer file, or whose contents were changed, is refused in words.
- IMP21b: a transfer file packed by another zip tool is read too, folder entries and all.
- IMP22: an input whose id this computer already has for a conversation of its own comes in under a new id; the other conversation's row is as it was, the plan counts and says it beforehand, and importing the same file again names nothing again.
- IMP23: importing the same file again points what an earlier import left without a folder at the folder, once it is here: the project keeps its id and name, its task and conversation are pointed at it, the rows that name the task by its folder follow, and nothing is imported twice; while the folder is still nowhere nothing is written, a task whose folder is here is never moved, and a later import without the mapping creates no second project.
- IMP24: what an import left without a folder is found on this computer for as long as the folder is not here, counted by folder with its project, and not once the folder is here; it is a read-only lookup, and a computer where ZCode never ran has nothing to find.

Command line:

- CLI01: `--help` and an invocation without arguments print usage and exit 0.
- CLI02: `export` exits 0, lists every project with its folders and task counts, and writes the same files as the library.
- CLI03: `import` without `--apply` exits 0 and writes nothing.
- CLI04: the plan shows every project and where its folder goes.
- CLI05: `import --apply` reports what it imported; a repeat reports that there is nothing to write.
- CLI06: a blocked plan, a damaged export and an unknown command exit 1.
- CLI07: the command line writes one transfer file, and reads it back.

The page, and what it needs:

- APP01: every report of the engine is said in plain words, or left to the screens.
- APP02: missing project folders are found by git remote, then by a name only one folder has; anything unclear is left alone.
- APP03: the data root is where ZCode itself keeps it: `~/.zcode`, or under `ZCODE_DATA_BASE_DIR`; the transfer file is named by the day it was saved.
- APP10: the page is served on this computer only, to the tab that holds the token; a reload that comes back keeps the app running; everything the page asks for is something the app answers.
- APP11: saving shows what there is, then hands the browser one file that holds all of it; nothing is left behind, not even that file once the person leaves.
- APP12: bringing over shows what will happen, finds the folders, lets a folder be left without and taken back, insists ZCode is quit, takes no backup when there is nothing new, and can be undone; a typed folder that is not there is refused.
- APP13: a file that is not a transfer file is refused in plain words, by its own name, and nothing changes.
- APP14: a file whose queued message has the id of one already here is brought over anyway, and the review says so in plain words first.
- APP15: a project brought over without its main folder is counted as getting no new task, before and after; once the folder is here, the same file points it at the folder, nothing is imported twice, and a third time there is nothing to do.
- APP16: where a file is opened, the tasks that are here without their folder are counted as the engine counts them; one button points them at their folders without the old computer's file, from this computer's own, and nothing is imported twice; what is mended is no longer counted, and the file saved to mend it is not left behind.

### The Swift engine and the app

`swift test` in `app/` runs the scenarios above against the Swift engine, on the same seeded pair of Macs rebuilt in Swift, plus:

- CLI00: the built executable runs, and exits with the code the tool reports.
- Git remote: a repository's `config` file is read the way git reads it, and a repository with an origin reports its URL.
- Finding folders: folders are matched by git remote, then by a unique name; ambiguity is left alone; one local folder is never used for two; the search has bounds.
- A database ZCode has quit: a WAL database with no side files beside it is read, and nothing is created beside it; a read-only connection still refuses to write; a file that is not a database is reported as that, not as missing.

The app's flows run end to end against a sandbox, with a stand-in for the desktop: saving writes one file that opens again as a whole export; without automations, the file has none; a Mac where ZCode never ran is told so; opening a file shows what will happen and where each folder is; looking in the right folder finds the projects by git remote, by name, and the rest by hand; bringing everything over closes ZCode, writes, opens ZCode again and can be undone, after which nothing is left to undo; folders nobody can find can be left out, and the tasks keep their old paths; a file with nothing new takes no backup and leaves ZCode open; a file that is not a transfer file is refused in plain words; a file whose queued message has the id of one already here is brought over anyway, and the review says so first; a project brought over without its folder is counted as getting no new task, and the same file points it at the folder once it is here; what an import left without its folder is counted where a file is opened, and is pointed at its folder from this Mac's own file, with no file from the old Mac; if ZCode will not quit, nothing is written; every report of the engine is said in plain words or left to the screens.

The page's own scenarios (APP10–APP16) run the flow as the browser asks for it over HTTP, against a stand-in for the computer; nothing in any suite opens a browser or touches a real data root. The page was looked at in a browser on one Mac, in light and dark, and has not been run on Windows 11 or on Ubuntu.

`app/Scripts/cross-check.sh` seeds one pair of Macs with the JavaScript suite, exports the old Mac with both tools, as a folder and as one transfer file, and imports each tool's export with each tool, the other's transfer file included. Every exported file must be byte-identical, and so must the printed report; every resulting database must be the same row for row, and so must the printed report and the files written into the backup folder. Time stamps taken while the tools run, the folders they write into, and the revision ids ZCode's own trigger mints are masked first.
