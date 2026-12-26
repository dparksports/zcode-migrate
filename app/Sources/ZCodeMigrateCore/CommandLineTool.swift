// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Foundation

/// The command-line tool. Its flags, wording and exit codes match the JavaScript tool in
/// `bin/zcode-migrate.mjs`, so both can be run on the same export and their output compared.
public enum CommandLineTool {
    // The same text as the JavaScript tool's, apart from the `app` command only it has.
    public static let help = """
    zcode-migrate — move ZCode projects, tasks and their conversations to another computer.

    Usage
      zcode-migrate export [--zcode-home DIR] [--out DIR_OR_FILE] [--metadata-only] [--include-automations] [--force]
      zcode-migrate import --archive DIR_OR_FILE [--zcode-home DIR] [--map OLD=NEW]... [--apply]
                          [--allow-running] [--allow-unresolved] [--allow-newer-source]

      --zcode-home DIR       ZCode data root (default ~/.zcode, or ZCODE_DATA_BASE_DIR/.zcode). Set it if you moved the data directory in Settings.
      --out DIR              Export destination (default ./zcode-export-<date>): a folder, which must be empty unless
                             --force; or a file ending in .zcodetransfer, the one file the ZCode Transfer apps open.
      --metadata-only        Export projects and tasks without conversations.
      --include-automations  Also export automation definitions (they import paused).
      --archive DIR          The export to import: its folder, or one .zcodetransfer file.
      --map OLD=NEW          Rewrite a folder path. Repeatable; longest match wins.
      --apply                Write. Without it, import only prints the plan and touches nothing.
      --allow-running        Import even if ZCode appears to be running.
      --allow-unresolved     Import even if some folders do not exist on this computer.
      --allow-newer-source   Import an export made by a newer ZCode (unsupported).
      --json                 Print the result as JSON.

    Examples
      On the old computer
        zcode-migrate export
      On the new computer (after starting and quitting ZCode once)
        zcode-migrate import --archive ~/Desktop/zcode-export-2026-12-24 --map /Users/anna=/Users/anna2
        zcode-migrate import --archive ~/Desktop/zcode-export-2026-12-24 --map /Users/anna=/Users/anna2 --apply
    """

    struct Options {
        var command: String?
        var zcodeHome: String?
        var out: String?
        var archive: String?
        var map: [String] = []
        var metadataOnly = false
        var includeAutomations = false
        var force = false
        var apply = false
        var allowRunning = false
        var allowUnresolved = false
        var allowNewerSource = false
        var json = false
    }

    /// Runs one invocation and returns its exit code: 0 on success, 1 for a problem the user can fix
    /// (reported as a message), 2 for anything unexpected.
    public static func main(_ arguments: [String], out: (String) -> Void, err: (String) -> Void) -> Int32 {
        do {
            return try dispatch(arguments, out: out)
        } catch let error as UserError {
            err("zcode-migrate: \(error.message)\n")
            if let detail = error.detail, !detail.isEmpty { err("\(detail)\n") }
            return 1
        } catch {
            err("zcode-migrate: unexpected failure\n\(error)\n")
            return 2
        }
    }

    static func dispatch(_ arguments: [String], out: (String) -> Void) throws -> Int32 {
        if arguments.contains("--help") || arguments.contains("-h") || arguments.isEmpty {
            out("\(help)\n")
            return 0
        }
        let options = try parse(arguments)

        if options.command == "export" {
            let directory = options.out ?? resolvePath("zcode-export-\(utcToday())")
            let result = try runExport(ExportOptions(
                zcodeHome: options.zcodeHome ?? defaultDataRoot(),
                out: URL(fileURLWithPath: directory),
                metadataOnly: options.metadataOnly,
                includeAutomations: options.includeAutomations,
                force: options.force
            ))
            if options.json {
                var report: JSONObject = ["out": .string(result.outDir.path)]
                for key in result.manifest.keys { report[key] = result.manifest[key] }
                out("\(JSON.stringify(.object(report), pretty: true))\n")
            } else {
                out(try printExport(result))
            }
            return 0
        }

        if options.command == "import" {
            guard let archive = options.archive else { throw UserError("import needs --archive DIR") }
            let result = try runImport(ImportOptions(
                archive: URL(fileURLWithPath: archive),
                zcodeHome: options.zcodeHome ?? defaultDataRoot(),
                map: options.map,
                apply: options.apply,
                allowRunning: options.allowRunning,
                allowUnresolved: options.allowUnresolved,
                allowNewerSource: options.allowNewerSource
            ))
            if options.json {
                out("\(JSON.stringify(.object(summarize(result)), pretty: true))\n")
            } else {
                out(printImport(result))
            }
            return result.applied ? 0 : result.plan.blocked ? 1 : 0
        }

        throw UserError("Unknown command \"\(options.command ?? "")\". Run with --help for usage.", detail: "")
    }

    static func parse(_ arguments: [String]) throws -> Options {
        var options = Options()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            func value() throws -> String {
                guard index + 1 < arguments.count else { throw UserError("\(argument) needs a value") }
                index += 1
                return arguments[index]
            }
            switch argument {
            case "--zcode-home": options.zcodeHome = try value()
            case "--out": options.out = try value()
            case "--archive": options.archive = try value()
            case "--map": options.map.append(try value())
            case "--metadata-only": options.metadataOnly = true
            case "--include-automations": options.includeAutomations = true
            case "--force": options.force = true
            case "--apply": options.apply = true
            case "--allow-running": options.allowRunning = true
            case "--allow-unresolved": options.allowUnresolved = true
            case "--allow-newer-source": options.allowNewerSource = true
            case "--json": options.json = true
            default:
                if argument.hasPrefix("-") { throw UserError("Unknown option \(argument)") }
                if options.command != nil { throw UserError("Unexpected argument \(argument)") }
                options.command = argument
            }
            index += 1
        }
        return options
    }

    /// UTC, like the JavaScript tool, so both pick the same default folder name.
    static func utcToday(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    static func count(_ number: Int, _ noun: String) -> String {
        "\(number) \(noun)\(number == 1 ? "" : "s")"
    }

    static func printExport(_ result: ExportResult) throws -> String {
        let outDir = result.outDir.path
        let manifest = result.manifest
        let asOneFile = isTransferFile(result.outDir)
        // Re-read the finished export rather than trusting in-memory state: it is what the user will move.
        let archive = try openArchive(at: result.outDir)
        let projectsDocument = try archive.readJson("projects.json")
        let projects = projectsDocument["projects"].objects
        let roots = projectsDocument["project_roots"].objects
        let rootInfo = projectsDocument["roots"].object
        let tasks = try archive.readJson("tasks.json")["tasks"].objects
        func taskCount(_ projectID: String?) -> Int { tasks.filter { $0["project_id"]?.string == projectID }.count }

        var lines = [
            "Export written to \(outDir)",
            "  ZCode \(manifest["appVersion"]?.string ?? "unknown") on \(manifest["platform"]?.string ?? "unknown"), data root \(manifest["dataRoot"]?.string ?? "unknown")",
            "",
            "Projects",
        ]
        // Every local project, so a user with several of them can see at a glance that all are in.
        for project in projects {
            let projectID = project["project_id"]?.string
            let folders = roots.filter { $0["project_id"]?.string == projectID }
            lines.append("  \(project["name"]?.string ?? "")  (\(count(folders.count, "folder")), \(count(taskCount(projectID), "task")))")
            for root in folders {
                let path = root["root_path"]?.string ?? ""
                let missing = rootInfo.value(path, "exists").bool == false
                lines.append("      \(path)\(missing ? "   [missing on this computer]" : "")")
            }
        }
        let uncategorized = tasks.filter { nonEmpty($0["project_id"] ?? .null) == nil }.count
        if uncategorized > 0 { lines.append("  (not in any project)  (\(count(uncategorized, "task")))") }
        lines.append("")
        let counts = manifest["counts"]
        func number(_ key: String) -> Int64 { counts.value(key).int ?? 0 }
        let flags = manifest.value("options")
        if flags["transcripts"].bool == true {
            lines.append("  \(tasks.count) tasks in total: \(count(Int(number("sessions")), "session")), \(count(Int(number("message")), "message")), \(count(Int(number("part")), "part"))")
        } else {
            lines.append("  \(tasks.count) tasks in total; conversations not included (--metadata-only)")
        }
        if number("snapshots") > 0 { lines.append("  \(number("snapshots")) imported-from-Claude snapshot file(s)") }
        if flags["automations"].bool == true { lines.append("  \(number("automations")) automation(s)") }
        let warnings = (manifest["warnings"]?.array ?? []).compactMap { $0.string }
        if !warnings.isEmpty {
            lines.append("  Warnings:")
            lines += warnings.map { "    - \($0)" }
        }
        lines.append("The export contains every exported conversation and your folder paths, but no credentials.")
        lines.append("Next: move the \(asOneFile ? "file" : "folder") to the new computer, start and quit ZCode there once, then run")
        lines.append("  zcode-migrate import --archive \(outDir) --map \(manifest["dataRoot"]?.string ?? "unknown")=<ZCode data root on the new computer>")
        return lines.joined(separator: "\n") + "\n"
    }

    static func printImport(_ result: ImportResult) -> String {
        let plan = result.plan
        var out: [String] = []
        out.append(result.applied ? "ZCode import — applied" : plan.blocked ? "ZCode import — blocked, nothing was written" : "ZCode import — plan only, nothing was written")
        out.append("  Export:  \(result.archive.name)  (ZCode \(plan.sourceVersion ?? "unknown"), \(result.archive.createdAt ?? "unknown"))")
        out.append("  Target:  \(result.stores.dataRoot)  (ZCode \(plan.targetVersion ?? "unknown"))")
        out.append("  Backup:  \(result.backupDir ?? "none")")
        out.append("")
        out.append("Folder mappings")
        if plan.maps.isEmpty { out.append("  (none; paths are kept as they were)") }
        for entry in plan.maps { out.append("  \(entry.from)  →  \(entry.to)   [\(entry.reason ?? "rule")]") }
        out.append("")
        if !plan.unresolved.isEmpty {
            out.append("Folders that do not exist on this computer")
            for entry in plan.unresolved {
                out.append("  ✗ \(entry.label)")
                out.append("      \(entry.original)\(entry.mapped != entry.original ? "  →  \(entry.mapped)" : "")")
            }
            out.append("")
        }

        out.append("Projects (\(plan.projects.count))")
        if plan.projects.isEmpty { out.append("  (none)") }
        for project in plan.projects {
            if project.action == .merge {
                out.append("  merge   \(project.name)  (already here\(project.addRoots.isEmpty ? "" : ", +\(project.addRoots.count) folder(s)"))")
            } else if project.action == .repoint {
                out.append("  re-point \(project.name)  (already here; pointed at its folder, found now)")
            } else {
                out.append("  create  \(project.name)\(project.renamed ? "  (renamed: name already in use)" : "")")
            }
            for root in project.roots { out.append("            \(root)") }
        }
        out.append("")

        let inserted = plan.tasks.filter { $0.action == .insert }
        out.append("Tasks (\(plan.tasks.count))")
        out.append("  import  \(inserted.count)")
        out.append("  skip    \(plan.counts.tasksExisting) already on this computer, \(plan.counts.tasksPurged) permanently deleted on this computer")
        if plan.counts.tasksRepointed > 0 {
            out.append("  re-point \(plan.counts.tasksRepointed) already on this computer, pointed at their folders, found now")
        }
        for task in inserted {
            let sessions = task.sessions.filter { $0.action == .insert }
            out.append("    + \(task.title.isEmpty ? task.taskID : task.title)")
            if !sessions.isEmpty {
                let messages = sessions.reduce(0) { $0 + $1.tables.filter { $0.table == "message" }.reduce(0) { $0 + $1.rows.count } }
                let note = plan.placements[task.taskID]?.demote == true ? "  [worktree task → ordinary task]" : ""
                out.append("        \(sessions.count) session(s), \(messages) message(s)\(note)")
            }
        }
        out.append("")

        if !plan.automations.isEmpty { out.append("Automations: \(plan.automations.count), imported paused"); out.append("") }
        let groupRows = plan.groups.reduce(0) { $0 + $1.rows.count }
        if groupRows > 0 { out.append("Groups: \(groupRows) row(s)"); out.append("") }
        if !plan.passthroughColumns.isEmpty {
            out.append("Columns carried as-is (not interpreted by this tool)")
            out.append("  \(plan.passthroughColumns.joined(separator: ", "))")
            out.append("")
        }
        for (table, columns) in plan.droppedColumns.sorted(by: { $0.key < $1.key }) {
            out.append("Columns dropped because this ZCode lacks them (\(table))")
            out.append("  \(columns.joined(separator: ", "))")
            out.append("")
        }
        if !plan.warnings.isEmpty {
            out.append("Warnings:")
            out += plan.warnings.map { "  - \($0)" }
            out.append("")
        }

        if result.noop {
            out.append("Nothing to write: everything in this export is already on this computer. No backup was taken.")
        } else if result.applied {
            let repointed = plan.counts.tasksRepointed > 0 ? ", \(plan.counts.tasksRepointed) task(s) already here pointed at their folders" : ""
            out.append("Done. \(plan.counts.tasksImported) task(s) imported\(repointed). To undo: quit ZCode and follow \(join(result.backupDir ?? "", "backup.json")).")
        } else if plan.blocked {
            out.append("Blocked: resolve the folders above with --map OLD=NEW, or pass --allow-unresolved to import with the old paths.")
        } else {
            out.append("Re-run with --apply to import. ZCode makes a backup of both databases first.")
        }
        return out.joined(separator: "\n") + "\n"
    }
}
