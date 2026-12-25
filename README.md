# zcode-migrate

Export ZCode **projects, their tasks and the conversations behind them** to a portable folder, and import them on another Mac.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/dparksports/zcode-migrate/main/docs/zcode-transfer-dark.png">
  <img src="https://raw.githubusercontent.com/dparksports/zcode-migrate/main/docs/zcode-transfer-light.png" alt="ZCode Transfer: the welcome screen, the save screen and the bring-over review">
</picture>

Two front ends, one specification ([SPEC.md](SPEC.md)):

- **The command line**, `./run.sh export|import`: the reference implementation, in JavaScript with no dependencies.
- **ZCode Transfer**, a native Mac app for people who would rather not open a terminal. It saves everything as one file on the old Mac and puts it in place on the new one. It runs on a second implementation of the same engine, in Swift (`app/`), which also builds a Swift `zcode-migrate` command line.

Scenario ids in `test/e2e.mjs` (EXP…, IMP…, CLI…) match the spec's acceptance list. The Swift package runs the same scenarios against its own engine, and `app/Scripts/cross-check.sh` confirms that both tools produce the same export and the same import from the same data.

> **Status: prototype.** Neither front end has been used on a live ZCode data root for import, only on throwaway copies. Read [Limitations](#limitations) before using it on data you care about.

## Requirements

- macOS with ZCode installed. Linux and Windows are untested.
- The command line needs nothing else to install: when no Node 24 is on the PATH, `run.sh` uses the Node runtime bundled inside the ZCode app.
- The Mac app and the Swift command line are built from source with the Command Line Tools (`xcode-select --install`). Xcode is not required.

## Quick start

```sh
./run.sh export                                               # old Mac → ./zcode-export-<date>/
./run.sh import --archive ~/Desktop/zcode-export-<date>       # new Mac, plan only
./run.sh import --archive ~/Desktop/zcode-export-<date> --apply
```

`./run.sh --help` lists every option.

## ZCode Transfer: the Mac app

For whoever is moving Macs and would rather not see a command line. One window, one question at a time.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/dparksports/zcode-migrate/main/docs/how-it-works-dark.png">
  <img src="https://raw.githubusercontent.com/dparksports/zcode-migrate/main/docs/how-it-works-light.png" alt="The old Mac saves one transfer file; it moves by AirDrop, USB stick or shared disk; the new Mac opens it and everything lands in ZCode">
</picture>

**On the old Mac**, choose *Save a transfer file*. The window lists every project with its folders and tasks, marks folders that are missing, and saves everything as one file, `ZCode Transfer <date>.zcodetransfer`, wherever you choose. ZCode can stay open. Move the file with AirDrop, a USB stick or a shared disk.

**On the new Mac**, open the file: double-click it, drag it onto the window, or choose it. The window shows what will come over and where each folder will be on this Mac. A folder it cannot find can be pointed at by hand, or found for you: point at the folder that holds your projects, and the rest are matched by git remote, then by folder name. Choose *Bring over*. ZCode is closed while its data changes and opened again afterwards. Every import can be undone from the same window; the window warns first that an undo also discards whatever was done in ZCode since.

The transfer file is the export of the command line, zipped into one file. The Swift command line reads it as it is; for `./run.sh`, unpack it first (double-click it in Finder).

The easiest way to get the app is the DMG on the [releases page](https://github.com/dparksports/zcode-migrate/releases): open it and drag ZCode Transfer to Applications. It is built for Apple Silicon and signed ad hoc, so macOS asks for permission on first launch: right-click the app and choose Open, or allow it under System Settings → Privacy & Security.

Or build it yourself from source:

```sh
app/Scripts/build-app.sh            # → app/.build/ZCode Transfer.app
app/Scripts/build-app.sh --open     # the same, then opens it
```

Built this way, the app is signed ad hoc too. It runs on the Mac that built it. On another Mac, macOS refuses to open an app from an unidentified developer until it is allowed once, under System Settings → Privacy & Security. See [Limitations](#limitations).

The app finds ZCode's data in `~/.zcode`, or where ZCode keeps it on a Mac whose data folder was moved (the setting is read from the app's own defaults, `defaults write com.dparksports.ZCodeTransfer zcodeDataRoot "<folder>/.zcode"`).

The pictures in this README are drawn, not screenshotted: `app/Scripts/snapshots.sh` renders the screens, and `swift app/Scripts/make-infographic.swift app/preview docs` composes them with the same system font and colours the app uses, in light and dark.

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
- **The Mac app keeps no copy of its own.** What it saves passes through a private folder in the temp directory only while the file is being written. The copy is removed the moment that is over, the folder goes away when the app quits, and anything a crashed run left behind is removed at the next launch.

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
app/Package.swift       the Swift package: one engine, two front ends, their tests
app/Sources/ZCodeMigrateCore/     the engine: export, import, archives, SQLite, the same path rules
app/Sources/zcode-migrate/        the Swift command line, with the same commands and reports
app/Sources/ZCodeTransferUI/      the app's flow (TransferModel), the desktop it talks to, the screens
app/Sources/ZCodeTransfer/        the app bundle's entry point
app/Sources/TestWorld/            the seeded pair of "Macs" the tests run against
app/Tests/                        the engine's scenarios and the app's flows
app/Sources/Snapshots/            draws every screen to images, for review without clicking
app/Scripts/build-app.sh          builds and signs ZCode Transfer.app
app/Scripts/cross-check.sh        both tools on the same data; they must agree
app/Scripts/snapshots.sh          renders the screens to app/preview/
app/Scripts/make-infographic.swift  draws the README's pictures from those renders into docs/
ci.sh                   the CI pipeline
```

## CI and tests

CI is a local script. It uses no cloud service and no network, and a release is cut only after it passes:

```sh
./ci.sh                    # JavaScript tool → Swift build and tests → both tools compared
./test.sh                  # the JavaScript suite alone
KEEP=1 ./test.sh           # leave the throwaway directory for inspection
ONLY=IMP03,CLI04 ./test.sh # run a subset
(cd app && swift test)     # the Swift engine's scenarios and the app's flows
```

The suites build two synthetic Macs from the schema fixtures and never read a real data directory. They need `git` on the PATH for the remote-matching scenarios; CI also needs `sqlite3` and the Command Line Tools.

The JavaScript suite is the reference: 39 scenarios. The Swift package runs the same scenarios against the Swift engine, plus the tests that are the app's own (finding folders on the new Mac, reading a database ZCode has quit, and the flow behind each screen). `app/Scripts/cross-check.sh` then seeds one pair of Macs, exports with both tools, and imports each tool's export with each tool: every exported file must be byte-identical, and every resulting database the same row for row.

## Limitations

- **Not yet proven end to end in ZCode.** The databases it writes are verified row by row, and export/import were exercised on real data through the command line into a sandbox. What has not been done is importing into a live ZCode and opening the result in the app.
- **The Mac app has been exercised without a person at the window.** Its flow is tested end to end against a sandbox, with a stand-in for the save and open panels, Finder and ZCode itself, and every screen is rendered and reviewed in light and dark. The real panels, a real quit and relaunch of ZCode, and a drag from Finder have not been tried by hand. It has run on one Mac only.
- **The Mac app is signed ad hoc.** It is not notarized. On a Mac other than the one that built it, macOS asks for permission to open it the first time. Handing it to other people needs a Developer ID signature and notarization, which need Xcode's `notarytool` and an Apple Developer account.
- **ZCode's data folder is found, not asked for.** The app uses `~/.zcode`, or the folder recorded as described under [ZCode Transfer](#zcode-transfer-the-mac-app). There is no screen to choose it.
- **Workflow journals and usage records are left behind** (`session_task_link`, `workflow_*`, `dwf_*`, `model_usage`, `turn_usage`, `tool_usage`). A task that ran a script or dynamic workflow keeps its conversation but not its run track. The export reports the counts.
- **Session files are left behind** (`cli/{artifacts,exec,agents,sessions}/<sid>`). References to them inside conversations, such as images and subagent output files, will not resolve on the new Mac.
- **Paths inside messages are not rewritten.** Tool inputs and file states still name the old locations; resuming such a task skips unreadable file state rather than failing.
- **Worktree tasks become ordinary tasks** of their repository. The worktree directory does not exist on the new Mac.
- **Automations import paused, and nothing beyond that is verified.** No machine used for testing had automation data. Confirm that ZCode's scheduler handles a paused row before relying on it.
- **Import requires ZCode to be quit.** The command line refuses while ZCode runs; the Mac app quits ZCode itself and opens it again afterwards. An in-app version should use a phased ledger instead; see the spec.
- **Columns this tool does not know about are carried as-is.** That is deliberate, because the installed schema runs ahead of the public source, but it means an unknown column holding a machine-specific value would travel unchanged.

## Where this would live in ZCode

See the spec's architecture section: `export` and `import` commands next to `storage-migrate` in `apps/zcode-cli`, a session-tree commit method on `SessionStore` shaped like `ForkCommitBundle`, and entry points in Settings and the onboarding wizard.

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).

The schema fixtures under `test/fixtures/schema/` are ZCode's table definitions, Copyright 2026 Z.AI Co., Ltd, also under Apache 2.0. This project is not affiliated with Z.AI.
