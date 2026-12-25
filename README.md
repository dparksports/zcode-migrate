# zcode-migrate

Export ZCode **projects, their tasks and the conversations behind them** to a portable folder, and import them on another Mac.

A prototype implementing [SPEC.md](SPEC.md). Scenario ids in `test/e2e.mjs` (EXP…, IMP…, CLI…) match the spec's acceptance list.

> **Status: prototype.** It has not been used on a live ZCode data root for import, only on throwaway copies. Read [Limitations](#limitations) before using it on data you care about.

## Requirements

- macOS with ZCode installed. Linux and Windows are untested.
- Nothing else to install: when no Node 24 is on the PATH, `run.sh` uses the Node runtime bundled inside the ZCode app.
- No dependencies; only Node built-ins (`node:sqlite`).

## Quick start

```sh
./run.sh export                                               # old Mac → ./zcode-export-<date>/
./run.sh import --archive ~/Desktop/zcode-export-<date>       # new Mac, plan only
./run.sh import --archive ~/Desktop/zcode-export-<date> --apply
```

`./run.sh --help` lists every option.

## Walkthrough: an old Mac with several ZCode projects

Suppose the old Mac belongs to `anna`. ZCode's sidebar lists five projects:

| Project | Folder |
| --- | --- |
| `shop-api` | `/Users/anna/Projects/shop-api` |
| `shop-web` | `/Users/anna/Projects/shop-web` |
| `playground` | `/Users/anna/oss/playground` |
| `docs` (one project, two folders) | `/Users/anna/Projects/docs`, `/Users/anna/Projects/docs-assets` |
| `build-server` (on a remote host over SSH) | — |

There are 80 tasks under them, 12 archived, and ZCode lives in its default place.

### 1. On the old Mac: export

Put this repository on the old Mac (clone it, or download and unpack a release). Then, in the repository folder:

```sh
./run.sh export
```

ZCode can stay open: the export only reads. It prints something like:

```text
Export written to /Users/anna/zcode-export-2026-12-24
  ZCode 0.18.4 on darwin, data root /Users/anna/.zcode

Projects
  shop-api  (1 folder, 31 tasks)
      /Users/anna/Projects/shop-api
  shop-web  (1 folder, 22 tasks)
      /Users/anna/Projects/shop-web
  playground  (1 folder, 9 tasks)
      /Users/anna/oss/playground
  docs  (2 folders, 18 tasks)
      /Users/anna/Projects/docs
      /Users/anna/Projects/docs-assets
  (not in any project)  (4 tasks)

  84 tasks in total: 96 sessions, 12,480 messages, 61,023 parts
```

Check this list against your sidebar. **Every local project is in the export**, with all of its tasks, archived ones included.

To look before exporting the conversations, take a quick preview and delete it afterwards:

```sh
./run.sh export --metadata-only --out /tmp/zcode-preview
rm -rf /tmp/zcode-preview
```

Do not edit anything inside the export folder. Import refuses an export whose files no longer match its manifest.

**`build-server` is not in the list.** A project on a remote host (SSH, WSL, Docker, a server) keeps its tasks on that machine. To carry those over, run the export on the remote machine.

### 2. Move the folder

Copy `zcode-export-2026-12-24` to the new Mac by AirDrop, `scp`, a USB stick, or zipped by any tool. Its size is the size of your conversations.

It holds every exported conversation and your folder paths, and no credentials. Treat it like the data it is.

### 3. On the new Mac: prepare

1. Install ZCode. **Start it once and quit it**, so that it creates its databases.
2. Put this repository on the new Mac too.
3. Clone your repositories where you want them. Note the folders; the next step needs them.

In this example the new Mac belongs to `anna2`, and the repositories now live under `/Users/anna2/Dev`.

### 4. Tell it where the folders went

An import never guesses where your code now lives, so give it one `--map OLD=NEW` per **top-level folder that moved**. One mapping covers every project beneath it, which is what keeps several projects manageable:

```sh
--map /Users/anna/Projects=/Users/anna2/Dev --map /Users/anna/oss=/Users/anna2/Dev/oss
```

Which situation are you in?

| Situation | What to pass |
| --- | --- |
| Same user name, repositories at the same paths (Migration Assistant, same layout) | Nothing. Every path already resolves. |
| Only the user name differs | `--map /Users/anna=/Users/anna2` |
| Repositories live somewhere else now | One `--map` per top-level folder, as above |
| A project is already open in ZCode on the new Mac, cloned with the same git remote | Nothing for that one: it is matched by git remote |

ZCode's own data directory (`~/.zcode`) is mapped automatically, which covers tasks that belong to no project.

### 5. Plan, then apply

**Quit ZCode.** Then look at the plan, which writes nothing:

```sh
./run.sh import --archive ~/Desktop/zcode-export-2026-12-24 \
  --map /Users/anna/Projects=/Users/anna2/Dev \
  --map /Users/anna/oss=/Users/anna2/Dev/oss
```

```text
ZCode import — plan only, nothing was written
Folder mappings
  /Users/anna/Projects  →  /Users/anna2/Dev        [--map]
  /Users/anna/oss       →  /Users/anna2/Dev/oss    [--map]
  /Users/anna/.zcode    →  /Users/anna2/.zcode     [data root]

Projects (4)
  create  shop-api
            /Users/anna2/Dev/shop-api
  create  shop-web
            /Users/anna2/Dev/shop-web
  create  playground
            /Users/anna2/Dev/oss/playground
  create  docs
            /Users/anna2/Dev/docs
            /Users/anna2/Dev/docs-assets

Tasks (84)
  import  84
  skip    0 already on this Mac, 0 permanently deleted on this Mac
```

Read the two lists. **Projects** shows every project and the folder it will point at. Under **Folders that do not exist on this Mac**, anything you forgot to map or clone is named one by one, and the import is blocked until you either add a `--map` for it or pass `--allow-unresolved` to keep the old path.

When the plan is right, run the same command with `--apply`:

```sh
./run.sh import --archive ~/Desktop/zcode-export-2026-12-24 \
  --map /Users/anna/Projects=/Users/anna2/Dev \
  --map /Users/anna/oss=/Users/anna2/Dev/oss --apply
```

Both databases are backed up to `~/.zcode/import-backups/<id>/` first. Start ZCode afterwards.

### 6. Check

- The sidebar lists the projects with their tasks, archived tasks where ZCode keeps archives, groups intact.
- Open an imported task: its conversation is there and you can continue it.
- Re-running the import is safe. It reports what is already present and writes nothing.

If something is wrong: quit ZCode and follow `~/.zcode/import-backups/<id>/backup.json`. It puts both databases back exactly as they were.

### Several projects: what happens to each

| On the old Mac | On the new Mac |
| --- | --- |
| Local project, folder found through a mapping | Created, with all its tasks |
| Local project already open in ZCode on the new Mac, same folder | Merged into the existing project; folders it lacked are added |
| Local project whose name is taken by a different project | Imported as `Name (imported)`; the existing one is untouched |
| Project on a remote host | Not exported. Export on that machine |
| Project you removed from the sidebar | Not exported as a project. Its tasks arrive under "not in any project" |
| Task in no project | Imported, still in no project |
| Task that was running at export time | Imported as idle |
| Task that ran in a git worktree | Imported as an ordinary task of its repository |

## How folders on the new Mac are found

1. `--map` entries, longest match first, on path-segment boundaries (`/a/b` never rewrites `/a/bc`).
2. The old data root maps to the new one.
3. A project folder still missing is matched by git remote, when exactly one folder already open in ZCode on this Mac has the same remote.

## What travels, and what does not

| Travels | Does not travel |
| --- | --- |
| Projects and their folders | Credentials, provider config, the TLS CA key, bot tokens |
| Tasks: title, status, model, pinned, archived, group membership | Remote hosts and their connection targets |
| Full conversations, including subagent sessions | Logs, crash dumps, model-I/O debug logs |
| Imported-from-Claude snapshot files | Off-peak tasks (they carry server-side tickets) |
| Automation definitions, opt-in (`--include-automations`); they import paused | Your code repositories. Clone those yourself |

## Safety

- **Export never writes.** Both databases are copied through SQLite's online backup API and opened read-only, enforced twice (by the connection flag and by `PRAGMA query_only`).
- **Import plans by default.** Without `--apply` it is strictly read-only.
- **One transaction over both databases.** Any failure rolls back everything; there is no half-imported state. Every row is either written or reported: nothing is dropped silently.
- **Verified backup first.** Each `--apply` with something to write snapshots both databases to `~/.zcode/import-backups/<id>/`, self-contained and integrity-checked, with a `backup.json` of restore steps.
- **Refuses while ZCode runs**, unless you pass `--allow-running`.
- **Refuses a damaged export.** Every file's size and SHA-256 are checked against the manifest before anything is read.
- **Refuses an export from a newer ZCode** than the one installed here.

## Layout

```
bin/zcode-migrate.mjs   command line: argument parsing, plan and result output
lib/export.mjs          selection and normalization
lib/import.mjs          path mapping, planning, single-transaction apply, backups
lib/archive.mjs         export format: writing, and verification on reading
lib/paths.mjs           re-implementations of ZCode's path-derived ids; the path mapper
lib/tables.mjs          table and column vocabulary shared by both directions
lib/sqlite.mjs          read-only open, snapshot, schema introspection, insert
test/e2e.mjs            end-to-end suite
test/fixtures/schema/   table definitions of ZCode 0.18.4 (no data)
ci.sh                   the CI pipeline
```

## CI and tests

CI is a local script. It uses no cloud service and no network, and a release is cut only after it passes:

```sh
./ci.sh                    # launcher → syntax → end-to-end suite
./test.sh                  # the end-to-end suite alone
KEEP=1 ./test.sh           # leave the throwaway directory for inspection
ONLY=IMP03,CLI04 ./test.sh # run a subset
```

The suite builds two synthetic Macs from the schema fixtures and never reads a real data directory. It needs `git` on the PATH for the remote-matching scenarios.

## Limitations

- **Not yet proven end to end in ZCode.** The databases it writes are verified row by row, and export/import were exercised on real data through the command line into a sandbox. What has not been done is importing into a live ZCode and opening the result in the app.
- **Workflow journals and usage records are left behind** (`session_task_link`, `workflow_*`, `dwf_*`, `model_usage`, `turn_usage`, `tool_usage`). A task that ran a script or dynamic workflow keeps its conversation but not its run track. The export reports the counts.
- **Session files are left behind** (`cli/{artifacts,exec,agents,sessions}/<sid>`). References to them inside conversations, such as images and subagent output files, will not resolve on the new Mac.
- **Paths inside messages are not rewritten.** Tool inputs and file states still name the old locations; resuming such a task skips unreadable file state rather than failing.
- **Worktree tasks become ordinary tasks** of their repository. The worktree directory does not exist on the new Mac.
- **Automations import paused, and nothing beyond that is verified.** No machine used for testing had automation data. Confirm that ZCode's scheduler handles a paused row before relying on it.
- **Import requires ZCode to be quit.** An in-app version should use a phased ledger instead; see the spec.
- **Columns this tool does not know about are carried as-is.** That is deliberate, because the installed schema runs ahead of the public source, but it means an unknown column holding a machine-specific value would travel unchanged.

## Where this would live in ZCode

See the spec's architecture section: `export` and `import` commands next to `storage-migrate` in `apps/zcode-cli`, a session-tree commit method on `SessionStore` shaped like `ForkCommitBundle`, and entry points in Settings and the onboarding wizard.

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).

The schema fixtures under `test/fixtures/schema/` are ZCode's table definitions, Copyright 2026 Z.AI Co., Ltd, also under Apache 2.0. This project is not affiliated with Z.AI.
