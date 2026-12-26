// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

// The acceptance scenarios of SPEC.md, run against the Swift engine. Scenario ids and
// titles match `test/e2e.mjs`; this file covers import (IMP01–IMP20).

import Foundation
import Testing
@testable import ZCodeMigrateCore
import TestWorld

private let world = World.shared

extension Acceptance.ImportScenarios {
    /// A number from a row, whether SQLite stored it as an integer or a real; -1 when it is absent.
    private func number(_ value: JSONValue?) -> Int {
        if let value = value?.int { return Int(value) }
        return value?.double.map { Int($0) } ?? -1
    }

    private func taskRows() throws -> [JSONObject] { try rows(world.newStores.tasksIndex, "tasks") }
    private func indexDump() throws -> [String: [String]] { try dump(world.newStores.tasksIndex) }
    private func cliDump() throws -> [String: [String]] { try dump(world.newStores.cliDb) }

    // ---- Import: planning -----------------------------------------------------------------------

    @Test("IMP01 import without --apply prints a plan and changes nothing")
    func imp01() throws {
        try world.freshTarget()
        let before = try [indexDump(), cliDump()]
        let result = try runImport(world.importOptions())
        #expect(!result.applied)
        #expect(!result.plan.blocked)
        #expect(try [indexDump(), cliDump()] == before)
        #expect(!isDirectory(join(world.newHome, "import-backups")))
    }

    @Test("IMP02 path maps match on the longest prefix at a segment boundary")
    func imp02() {
        let map = PathMapper([
            PathMapper.Entry(from: "/a", to: "/one", reason: nil),
            PathMapper.Entry(from: "/a/b/", to: "/two", reason: nil),
        ])
        #expect(map.map("/a/b") == "/two")
        #expect(map.map("/a/b/c/d") == "/two/c/d")
        #expect(map.map("/a/bc") == "/one/bc")
        #expect(map.map("/a/") == "/one/")
        #expect(map.map(nil) == nil)
    }

    @Test("IMP02b explicit, data-root and git-remote mappings are all applied")
    func imp02b() throws {
        try world.freshTarget()
        let plan = try runImport(world.importOptions()).plan
        let reason = Dictionary(plan.maps.map { ($0.from, $0.reason ?? "") }, uniquingKeysWith: { first, _ in first })
        #expect(reason[world.oldPaths.beta] == "--map")
        #expect(reason[world.oldHome] == "data root")
        #expect(reason[world.oldPaths.alpha] == "same git remote")
        let main = plan.tasks.first { $0.taskID == "sess_t1-main" }
        #expect(main?.row["workspace_path"]?.string == world.newPaths.alpha)
        #expect(plan.placements["sess_t5-def"]?.workspacePath == join(world.newHome, "workspace", "default"))
    }

    @Test("IMP04 a folder that exists nowhere on this Mac blocks the import until allowed")
    func imp04() throws {
        try world.freshTarget(beta2: false)
        let before = try indexDump()
        let blocked = try runImport(world.importOptions(apply: true))
        #expect(!blocked.applied)
        #expect(blocked.plan.blocked)
        #expect(blocked.plan.unresolved.map { $0.original } == [world.oldPaths.beta])
        #expect(try indexDump() == before)
        #expect(!isDirectory(join(world.newHome, "import-backups")))

        let allowed = try runImport(world.importOptions(apply: true, allowUnresolved: true))
        #expect(allowed.applied)
        // An explicit mapping is honoured even where its target is missing; only unmapped paths keep their old value.
        let running = try world.taskIn("tasks", "sess_t3-run")
        #expect(running?["workspace_path"]?.string == world.newPaths.beta2)
    }

    @Test("IMP15 an export from a newer ZCode is refused unless explicitly allowed")
    func imp15() throws {
        try world.freshTarget()
        let newer = join(world.root, "newer")
        try copyTree(world.archive.outDir.path, newer)
        let manifestPath = join(newer, "manifest.json")
        let text = try String(contentsOfFile: manifestPath, encoding: .utf8)
        try text.replacingOccurrences(of: "\"appVersion\": \"\(APP)\"", with: "\"appVersion\": \"99.0.0\"").write(toFile: manifestPath, atomically: true, encoding: .utf8)
        rejects("newer than ZCode") { try runImport(world.importOptions(archive: URL(fileURLWithPath: newer))) }
        #expect(try runImport(world.importOptions(archive: URL(fileURLWithPath: newer), allowNewerSource: true)).applied == false)
    }

    // ---- Import: applied ------------------------------------------------------------------------

    @Test("IMP05 a project already on this Mac is reused and gains the folders it lacks")
    func imp05() throws {
        try world.importedTarget()
        let roots = try rows(world.newStores.tasksIndex, "project_roots", "WHERE project_id = 'p-alpha-local' ORDER BY position")
        #expect(roots.map { $0["root_path"]?.string ?? "" } == [world.newPaths.alpha, world.newPaths.alphaExtra])
        #expect(roots.map { number($0["is_primary"]) } == [1, 0])
    }

    @Test("IMP06 a project whose name is taken is imported under a new name; the existing one is untouched")
    func imp06() throws {
        try world.importedTarget()
        let local = try rows(world.newStores.tasksIndex, "projects", "WHERE project_id = 'p-beta-local'")
        #expect(local.map { $0["name"]?.string ?? "" } == ["beta"])
        #expect(local.map { number($0["position"]) } == [1])
        let imported = try rows(world.newStores.tasksIndex, "projects", "WHERE name = 'beta (imported)'").first
        #expect(imported?["project_id"]?.string == "p-beta")
        #expect(number(imported?["position"]) == 2)
        let importedRoots = try rows(world.newStores.tasksIndex, "project_roots", "WHERE project_id = 'p-beta'")
        #expect(importedRoots.map { $0["root_path"]?.string ?? "" } == [world.newPaths.beta2])
    }

    @Test("IMP03 workspace_key, session.project_id and the snapshot folder follow the new paths")
    func imp03() throws {
        try world.importedTarget()
        let main = try world.taskIn("tasks", "sess_t1-main")
        #expect(main?["workspace_key"]?.string == world.newPaths.alpha)
        #expect(main?["root_path"]?.string == world.newPaths.alpha)
        #expect(main?["project_id"]?.string == "p-alpha-local")
        let session = try rows(world.newStores.cliDb, "session", "WHERE id = 'sess_t1-main'").first
        #expect(session?["directory"]?.string == world.newPaths.alpha)
        #expect(session?["path"]?.string == world.newPaths.alpha)
        #expect(session?["project_id"]?.string == projectIdFromDirectory(world.newPaths.alpha))
        #expect(session?["project_id"]?.string != projectIdFromDirectory(world.oldPaths.alpha))
        let snapshots = try FileManager.default.contentsOfDirectory(atPath: join(world.newStores.sessionsDir, workspaceHash(world.newPaths.alpha, nil))).sorted()
        #expect(snapshots == ["sess_t1-main.deleted.json", "sess_t1-main.json"])
    }

    @Test("IMP07 the import brings exactly the expected rows; a second import changes nothing")
    func imp07() throws {
        let first = try world.importedTarget()
        #expect(try taskRows().map { $0["task_id"]?.string ?? "" }.sorted() == ["sess_t1-main", "sess_t11-h0", "sess_t3-run", "sess_t4-wt", "sess_t5-def", "sess_t6-rm"])
        #expect(try rows(world.newStores.cliDb, "session").map { $0["id"]?.string ?? "" }.sorted() == ["sess_subagent_x", "sess_t1-main", "sess_t3-run", "sess_t4-wt"])
        var counts: [String: Int] = [:]
        for table in ["message", "part", "todo", "session_entry", "session_input", "tool_usage"] { counts[table] = try rows(world.newStores.cliDb, table).count }
        #expect(counts == ["message": 6, "part": 3, "todo": 2, "session_entry": 1, "session_input": 1, "tool_usage": 0])
        #expect(first.plan.counts.tasksPurged == 1)

        let before = try [indexDump(), cliDump()]
        let backupsBefore = try FileManager.default.contentsOfDirectory(atPath: join(world.newHome, "import-backups"))
        let again = try runImport(world.importOptions(apply: true))
        #expect([again.plan.counts.tasksImported, again.plan.counts.tasksExisting, again.plan.counts.sessionsImported] == [0, 6, 0] as [Int])
        // An import with nothing to write takes no backup and opens no transaction.
        #expect(again.noop)
        #expect(try FileManager.default.contentsOfDirectory(atPath: join(world.newHome, "import-backups")) == backupsBefore)
        #expect(try [indexDump(), cliDump()] == before)
    }

    @Test("IMP08 a task permanently deleted on this Mac is skipped without touching the purge guard")
    func imp08() throws {
        try world.importedTarget()
        #expect(try rows(world.newStores.tasksIndex, "tasks", "WHERE task_id = 'sess_t2-arch'").isEmpty)
        #expect(try rows(world.newStores.cliDb, "session", "WHERE id = 'sess_t2-arch'").isEmpty)
        #expect(try rows(world.newStores.cliDb, "message", "WHERE id = 'm5'").isEmpty)
    }

    @Test("IMP09 handoff_pending keeps only OWNERSHIP_DECIDED")
    func imp09() throws {
        try world.importedTarget()
        let handoff = Dictionary(uniqueKeysWithValues: try taskRows().map { ($0["task_id"]?.string ?? "", number($0["handoff_pending"])) })
        // No project: the source's ownership bit is kept, not forced on.
        #expect(handoff == [
            "sess_t1-main": 8,
            "sess_t3-run": 8,
            "sess_t4-wt": 8,
            "sess_t5-def": 8,
            "sess_t6-rm": 8,
            "sess_t11-h0": 0,
        ])
    }

    @Test("IMP10 sessions are written parents first; message order and content match the export")
    func imp10() throws {
        try world.importedTarget()
        let order = try rows(world.newStores.cliDb, "session", "ORDER BY rowid").map { $0["id"]?.string ?? "" }
        let parent = order.firstIndex(of: "sess_t1-main")
        let child = order.firstIndex(of: "sess_subagent_x")
        #expect(parent != nil && child != nil && parent! < child!, "\(order.joined(separator: ","))")
        #expect(try rows(world.newStores.cliDb, "message", "WHERE session_id = 'sess_t1-main' ORDER BY rowid").map { $0["id"]?.string ?? "" } == ["m2", "m3", "m1"])
        #expect(try rows(world.newStores.cliDb, "message", "WHERE session_id = 'sess_t1-main' ORDER BY sequence").map { number($0["sequence"]) } == [0, 1, 2])
        #expect(try rows(world.newStores.cliDb, "part", "WHERE session_id = 'sess_t1-main' ORDER BY rowid").map { $0["id"]?.string ?? "" } == ["p1", "p2"])

        func content(_ list: [JSONObject]) -> String {
            hashOf(list.sorted { ($0["id"]?.string ?? "") < ($1["id"]?.string ?? "") }.map { $0["data"]?.string ?? "" }.joined(separator: "\n"))
        }
        let tree = try world.openArchive().listFiles("sessions/")
        for table in ["message", "part"] {
            var exported: [JSONObject] = []
            for relPath in tree {
                if relPath.hasSuffix("sess_t2-arch.json") { continue } // its task is purged here
                exported += try world.openArchive().readJson(relPath)[table].objects
            }
            #expect(content(try rows(world.newStores.cliDb, table)) == content(exported), "\(table)")
        }
    }

    @Test("IMP11 a worktree task becomes an ordinary task of its repository")
    func imp11() throws {
        try world.importedTarget()
        let task = try world.taskIn("tasks", "sess_t4-wt")
        #expect(task?["worktree_root"] == .null)
        #expect(task?["workspace_path"]?.string == world.newPaths.alpha)
        #expect(task?["root_path"]?.string == world.newPaths.alpha)
        #expect(task?["workspace_key"]?.string == world.newPaths.alpha)
        #expect(task?["execution_directories"] == .null)
        #expect(task?["project_id"]?.string == "p-alpha-local")
        let session = try rows(world.newStores.cliDb, "session", "WHERE id = 'sess_t4-wt'").first
        let alpha = world.newPaths.alpha
        #expect([session?["directory"]?.string ?? "", session?["path"]?.string ?? "", session?["owner_project_path"]?.string ?? ""] == [alpha, alpha, alpha])
        #expect(session?["project_id"]?.string == projectIdFromDirectory(world.newPaths.alpha))
    }

    @Test("IMP12 meta_json follows the mappings; pendingInteraction and a running status are dropped")
    func imp12() throws {
        try world.importedTarget()
        let main = try JSON.parse(try world.taskIn("tasks", "sess_t1-main")?["meta_json"]?.string ?? "null")
        #expect(main["workspacePath"].string == world.newPaths.alpha)
        #expect(main["changeSummary"]["files"].objects.map { $0["path"]?.string ?? "" } == [join(world.newPaths.alpha, "src/a.ts"), "/elsewhere/b.ts"])
        let running = try JSON.parse(try world.taskIn("tasks", "sess_t3-run")?["meta_json"]?.string ?? "null")
        #expect(running.object?.keys.contains("status") == false)
        #expect(running.object?.keys.contains("pendingInteraction") == false)
    }

    @Test("IMP12b invalid meta_json is kept as it was and reported")
    func imp12b() throws {
        try world.freshTarget()
        let doctored = join(world.root, "doctored-meta")
        try copyTree(world.archive.outDir.path, doctored)
        try doctor(doctored, "tasks.json") { value in
            var tasks = value["tasks"].objects
            for index in tasks.indices where tasks[index]["task_id"]?.string == "sess_t5-def" { tasks[index]["meta_json"] = "{not json" }
            return ["tasks": .array(tasks.map(JSONValue.object))]
        }
        let plan = try runImport(world.importOptions(archive: URL(fileURLWithPath: doctored), apply: true)).plan
        let task = try world.taskIn("tasks", "sess_t5-def")
        #expect(task?["meta_json"]?.string == "{not json")
        #expect(plan.warnings.contains { matches($0, "meta_json of task sess_t5-def is not valid JSON") })
    }

    @Test("IMP13 automations are imported paused and re-pointed at the new folders")
    func imp13() throws {
        try world.importedTarget()
        let automation = try rows(world.newStores.tasksIndex, "automations").first
        #expect(automation?["automation_id"]?.string == "a-1")
        var runtime: [String: JSONValue] = [:]
        for column in ["enabled", "next_run_at", "claimed_at", "retry_at", "last_error", "run_count", "scheduled_run_count", "dispatch_status", "lifecycle_status"] {
            runtime[column] = automation?[column] ?? .null
        }
        #expect(runtime == [
            "enabled": 0, "next_run_at": nil, "claimed_at": nil, "retry_at": nil, "last_error": nil, "run_count": 0,
            "scheduled_run_count": 0, "dispatch_status": "idle", "lifecycle_status": "active",
        ])
        let alpha = world.newPaths.alpha
        #expect([automation?["workspace_key"]?.string ?? "", automation?["workspace_path"]?.string ?? "", automation?["project_id"]?.string ?? "", automation?["host_id"]?.string ?? ""]
            == [alpha, alpha, "p-alpha-local", "local"])
        #expect(try JSON.parse(automation?["additional_directories"]?.string ?? "null") == .array([.string(world.newPaths.alphaExtra)]))
        let again = try runImport(world.importOptions())
        // An automation already here is left alone.
        #expect(again.plan.automations.first?.action == .skip)
    }

    @Test("IMP20 groups follow their tasks; rows of tasks that are not imported are dropped")
    func imp20() throws {
        try world.importedTarget()
        let index = world.newStores.tasksIndex
        #expect(try rows(index, "task_groups").map { $0["group_id"]?.string ?? "" } == ["g-1"])
        #expect(try rows(index, "task_group_members").map { row in [row["task_id"]?.string ?? "", row["workspace_key"]?.string ?? "", row["workspace_path"]?.string ?? ""] }
            == [["sess_t1-main", world.newPaths.alpha, world.newPaths.alpha]])
        #expect(try rows(index, "task_group_admissions").map { [$0["task_id"]?.string ?? "", $0["workspace_key"]?.string ?? ""] } == [["sess_t1-main", world.newPaths.alpha]])
        #expect(try rows(index, "task_group_workspace_bootstraps").map { $0["workspace_key"]?.string ?? "" } == [world.newPaths.alpha])
        #expect(try rows(index, "task_group_view_node_orders").map { $0["node_key"]?.string ?? "" }.sorted() == ["g-1", "sess_t1-main"])
    }

    @Test("IMP16 an applied import leaves verified backups of both databases with restore steps")
    func imp16() throws {
        let result = try world.importedTarget()
        let backupDir = try #require(result.backupDir)
        #expect(try FileManager.default.contentsOfDirectory(atPath: backupDir).sorted() == ["backup.json", "db.sqlite", "import-report.json", "tasks-index.sqlite"])
        let manifest = try JSON.parse(try Data(contentsOf: URL(fileURLWithPath: join(backupDir, "backup.json"))))
        for (name, entry) in manifest["files"].object?.pairs ?? [] {
            try #expect(fileHash(join(backupDir, name)) == entry["sha256"].string, "\(name)")
        }
        // The backup holds the pre-import state: two projects, no imported tasks.
        #expect(try rows(join(backupDir, "tasks-index.sqlite"), "projects").count == 2)
        #expect(try rows(join(backupDir, "tasks-index.sqlite"), "tasks").count == 0)
        #expect((manifest["restore"].array ?? []).contains { matches($0.string ?? "", "Quit ZCode") })
        let report = try JSON.parse(try Data(contentsOf: URL(fileURLWithPath: join(backupDir, "import-report.json"))))
        #expect(number(report["counts"]["tasksImported"]) == 6)
        #expect((report["maps"].array ?? []).contains { $0["reason"].string == "data root" })
    }

    @Test("IMP18 columns unknown to the tool are carried as-is and listed; target-assigned ones are left to the target")
    func imp18() throws {
        let plan = try world.importedTarget().plan
        let main = try world.taskIn("tasks", "sess_t1-main")
        // The target's own trigger mints a fresh organization revision on every insert.
        #expect(matches(main?["pinned_revision"]?.string ?? "", "^[0-9a-f]{32}$"))
        #expect(matches(main?["archived_revision"]?.string ?? "", "^[0-9a-f]{32}$"))
        #expect(main?["pinned_revision"]?.string != "rev-pinned-1")
        // Unknown columns are reported.
        #expect(!plan.passthroughColumns.isEmpty)
        for column in plan.passthroughColumns { #expect(!["workspace_key", "meta_json", "title", "pinned_revision"].contains(column), "\(column)") }
        // The export carried the source value; whatever it was, the target mints its own.
        let exported = try world.openArchive().readJson("tasks.json")["tasks"].objects.first { $0["task_id"]?.string == "sess_t1-main" }
        #expect(exported?["pinned_revision"]?.string == world.sourceMain["pinned_revision"]?.string)
        #expect(main?["pinned_revision"]?.string != world.sourceMain["pinned_revision"]?.string)
    }

    @Test("IMP13b an automation row that cannot be inserted fails the whole import instead of being dropped")
    func imp13b() throws {
        try world.freshTarget()
        let before = try [indexDump(), cliDump()]
        let doctored = join(world.root, "doctored-automation")
        try copyTree(world.archive.outDir.path, doctored)
        // cron_expr is NOT NULL without a default: a row without it is exactly what INSERT OR IGNORE would have swallowed.
        try doctor(doctored, "automations.json") { value in
            var automations = value["automations"].objects
            automations[0].remove("cron_expr")
            return ["automations": .array(automations.map(JSONValue.object))]
        }
        rejects("rolled back.*automations a-1|automations a-1.*rolled back") {
            try runImport(world.importOptions(archive: URL(fileURLWithPath: doctored), apply: true))
        }
        #expect(try [indexDump(), cliDump()] == before)
    }

    @Test("IMP17 import refuses while ZCode is running; a stale lock does not count")
    func imp17() throws {
        try world.freshTarget()
        let locks = join(world.root, "locks")
        try FileManager.default.createDirectory(atPath: locks, withIntermediateDirectories: true)
        func marker(_ name: String) -> String { join(locks, name) }
        try "x".write(toFile: marker("plain"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: marker("live"), withDestinationPath: "somehost-\(ProcessInfo.processInfo.processIdentifier)")
        try FileManager.default.createSymbolicLink(atPath: marker("stale"), withDestinationPath: "somehost-2147483646")
        func apply(_ runningMarkers: [String]) throws -> ImportResult {
            try runImport(world.importOptions(apply: true, allowRunning: false, runningMarkers: runningMarkers))
        }

        rejects("ZCode appears to be running") { try apply([marker("plain")]) }
        rejects("ZCode appears to be running") { try apply([marker("live")]) }
        #expect(try apply([marker("stale"), marker("absent")]).applied)
    }

    @Test("IMP14 a failure mid-import rolls back both databases, and the next import succeeds")
    func imp14() throws {
        try world.freshTarget()
        let before = try [indexDump(), cliDump()]
        let hooks = ImportHooks()
        hooks.afterTasks = { throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "simulated crash after tasks"]) }
        rejects("rolled back: simulated crash after tasks") { try runImport(world.importOptions(apply: true, hooks: hooks)) }
        #expect(try [indexDump(), cliDump()] == before)
        #expect(try runImport(world.importOptions(apply: true)).plan.counts.tasksImported == 6)
    }

    @Test("IMP14b a constraint violation inside the transaction rolls everything back")
    func imp14b() throws {
        try world.freshTarget()
        let before = try [indexDump(), cliDump()]
        let doctored = join(world.root, "doctored")
        try copyTree(world.archive.outDir.path, doctored)
        // Drop a message but keep the parts that reference it: the foreign key on part.message_id fails deep inside the transaction.
        try doctor(doctored, "sessions/sess_t1-main.json") { value in
            setting(value, "message", .array(value["message"].array?.filter { $0["id"].string != "m2" } ?? []))
        }
        rejects("rolled back.*part p1|part p1.*rolled back") {
            try runImport(world.importOptions(archive: URL(fileURLWithPath: doctored), apply: true))
        }
        #expect(try [indexDump(), cliDump()] == before)
    }

    @Test("IMP22 an input whose id this computer already has for a conversation of its own comes in under a new id")
    func imp22() throws {
        // ZCode names the notice of a finished background task from a counter that starts again at 1 with every launch
        // (`runtime_command_6`), so both computers have that id, each for another conversation.
        let file = join(world.root, "imp22")
        try copyTree(world.archive.outDir.path, file)
        for (taskID, id) in [("sess_t1-main", "runtime_command_7"), ("sess_t3-run", "runtime_command_6")] {
            try doctor(file, "sessions/\(taskID).json") { value in
                setting(value, "session_input", .array((value["session_input"].array ?? []) + [.object(backgroundNotice(id, taskID))]))
            }
        }

        try world.freshTarget()
        // This computer has a conversation of its own with notices of the same ids, and already a row named as the
        // import would want to name the second one.
        do {
            let mine = try Database(path: world.newStores.cliDb, readOnly: false)
            defer { mine.close() }
            try ownConversation(mine, world.newPaths.alpha, ["runtime_command_6", "runtime_command_7", "runtime_command_7:sess_t1-main"])
        }
        let ownClause = "WHERE session_id = 'sess_mine' ORDER BY id"
        let own = try rows(world.newStores.cliDb, "session_input", ownClause)

        // Said before anything is written.
        let fileURL = URL(fileURLWithPath: file)
        let plan = try runImport(world.importOptions(archive: fileURL)).plan
        #expect(plan.counts.inputsWithNewIds == 2)
        #expect(plan.warnings == ["2 session_input row(s) have an id this computer already has for another conversation, and are imported under new ids."])

        #expect(try runImport(world.importOptions(archive: fileURL, apply: true)).applied)
        let inputs = try rows(world.newStores.cliDb, "session_input", "ORDER BY session_id, admitted_sequence, id")
        #expect(inputs.map { "\($0["id"]?.string ?? "") \($0["session_id"]?.string ?? "") \($0["payload"]?.string ?? "")" } == [
            "runtime_command_6 sess_mine {\"text\":\"notice runtime_command_6\"}",
            "runtime_command_7 sess_mine {\"text\":\"notice runtime_command_7\"}",
            "runtime_command_7:sess_t1-main sess_mine {\"text\":\"notice runtime_command_7:sess_t1-main\"}",
            "i1 sess_t1-main {\"text\":\"hi\"}",
            "runtime_command_7:sess_t1-main:2 sess_t1-main {\"text\":\"notice runtime_command_7\"}",
            "runtime_command_6:sess_t3-run sess_t3-run {\"text\":\"notice runtime_command_6\"}",
        ])
        // What this computer had is as it was.
        #expect(try rows(world.newStores.cliDb, "session_input", ownClause) == own)
        // Importing the same file again brings nothing, and names nothing again.
        let again = try runImport(world.importOptions(archive: fileURL, apply: true)).plan
        #expect(again.writes == 0)
        #expect(again.counts.inputsWithNewIds == 0)
    }

    @Test("IMP23 importing the same file again points what an earlier import left without a folder at the folder, once it is here")
    func imp23() throws {
        let file = join(world.root, "imp23")
        try copyTree(world.archive.outDir.path, file)
        try doctor(file, "projects.json") { value in
            var groups = value["groups"].object ?? JSONObject()
            let member: JSONObject = [
                "group_id": "g-1", "workspace_key": .string(world.oldPaths.beta), "workspace_path": .string(world.oldPaths.beta), "workspace_identity": .null,
                "task_id": "sess_t3-run", "sort_order": .int(0), "added_at": .int(T0), "created_at": .int(T0), "updated_at": .int(T0),
            ]
            let admission: JSONObject = ["workspace_key": .string(world.oldPaths.beta), "task_id": "sess_t3-run", "system_kind": "k", "user_organized": .int(1), "creation_id": "c2"]
            groups["task_group_members"] = .array((groups["task_group_members"]?.array ?? []) + [.object(member)])
            groups["task_group_admissions"] = .array((groups["task_group_admissions"]?.array ?? []) + [.object(admission)])
            return setting(value, "groups", .object(groups))
        }
        let fileURL = URL(fileURLWithPath: file)
        func options(_ maps: [String], apply: Bool = false, allowed: Set<String> = []) throws -> ImportOptions {
            var base = try world.importOptions(archive: fileURL, apply: apply)
            base.map = maps
            base.allowedUnresolved = allowed
            return base
        }
        // Everything mapped except beta, which is left as it was.
        let withoutBeta = try world.importOptions().map.filter { !$0.hasPrefix("\(world.oldPaths.beta)=") }
        // The person says where beta is now, as choosing a folder does.
        let withBeta = try world.importOptions().map

        // As on a real move: the first import happens before the folders have arrived, and beta's is left as it was.
        try world.freshTarget()
        let first = try runImport(try options(withoutBeta, apply: true, allowed: [world.oldPaths.beta]))
        #expect(first.plan.counts.tasksImported == 6)
        let project = try rows(world.newStores.tasksIndex, "projects", "WHERE name = 'beta (imported)'")
        #expect(project.count == 1, "the project came over the first time")
        let projectID = project.first?["project_id"]?.string ?? ""
        #expect(try rows(world.newStores.tasksIndex, "project_roots", "WHERE project_id = ?", [projectID]).map { $0["root_path"]?.string ?? "" } == [world.oldPaths.beta])

        // While the folder is still nowhere, importing again changes nothing.
        let before = try [indexDump(), cliDump()]
        let still = try runImport(try options(withoutBeta, allowed: [world.oldPaths.beta]))
        #expect(still.plan.writes == 0)
        #expect(try [indexDump(), cliDump()] == before)

        // The folder arrives somewhere else.
        try FileManager.default.createDirectory(atPath: world.newPaths.beta2, withIntermediateDirectories: true)
        let plan = try runImport(try options(withBeta)).plan
        #expect(!plan.blocked)
        #expect(plan.counts.projectsRepointed == 1)
        #expect(plan.counts.tasksRepointed == 1)
        #expect(plan.counts.sessionsRepointed == 1)
        #expect(plan.counts.tasksImported + plan.counts.projectsCreated == 0, "nothing is imported twice")
        #expect(plan.unresolved.isEmpty)
        let moved = plan.projects.filter { $0.action == .repoint }
        #expect(moved.map { "\($0.name) \($0.roots.joined(separator: ","))" } == ["beta (imported) \(world.newPaths.beta2)"])

        #expect(try runImport(try options(withBeta, apply: true)).applied)
        // The project has its folder and keeps its name and id; no second project appears.
        #expect(try rows(world.newStores.tasksIndex, "projects").count == 3)
        #expect(try rows(world.newStores.tasksIndex, "projects", "WHERE project_id = ?", [projectID]).map { $0["name"]?.string ?? "" } == ["beta (imported)"])
        #expect(try rows(world.newStores.tasksIndex, "project_roots", "WHERE project_id = ?", [projectID]).map { "\($0["root_path"]?.string ?? "") \($0["is_primary"]?.int ?? 0)" } == ["\(world.newPaths.beta2) 1"])
        // The task and its conversation point at the folder; nothing else about them changed.
        #expect(try rows(world.newStores.tasksIndex, "tasks").count == 6)
        let task = try rows(world.newStores.tasksIndex, "tasks", "WHERE task_id = 'sess_t3-run'")[0]
        #expect([task["workspace_path"]?.string ?? "", task["workspace_key"]?.string ?? "", task["project_id"]?.string ?? ""] == [world.newPaths.beta2, world.newPaths.beta2, projectID])
        #expect(try JSON.parse(Data((task["meta_json"]?.string ?? "").utf8))["workspacePath"].string == world.newPaths.beta2)
        let session = try rows(world.newStores.cliDb, "session", "WHERE id = 'sess_t3-run'")[0]
        #expect([session["directory"]?.string ?? "", session["project_id"]?.string ?? ""] == [world.newPaths.beta2, projectIdFromDirectory(world.newPaths.beta2)])
        // Rows that name the task by its folder follow it.
        #expect(try rows(world.newStores.tasksIndex, "task_group_members").map { "\($0["task_id"]?.string ?? "") \($0["workspace_key"]?.string ?? "") \($0["workspace_path"]?.string ?? "")" }
            == ["sess_t1-main \(world.newPaths.alpha) \(world.newPaths.alpha)", "sess_t3-run \(world.newPaths.beta2) \(world.newPaths.beta2)"])
        #expect(try rows(world.newStores.tasksIndex, "task_group_admissions").map { "\($0["task_id"]?.string ?? "") \($0["workspace_key"]?.string ?? "")" }
            == ["sess_t1-main \(world.newPaths.alpha)", "sess_t3-run \(world.newPaths.beta2)"])
        // A task whose folder is here is never moved, whatever the mappings say about its folder.
        #expect(try rows(world.newStores.tasksIndex, "tasks", "WHERE task_id = 'sess_t1-main'").first.flatMap { $0["workspace_path"]?.string } == world.newPaths.alpha)
        // A third time: everything is where it should be, and nothing is written.
        #expect(try runImport(try options(withBeta, apply: true)).plan.writes == 0)
        // Without saying where the folder is again: the project is known by its id, so it is not imported a second time.
        #expect(try runImport(try options(withoutBeta, apply: true, allowed: [world.oldPaths.beta])).plan.writes == 0)
        #expect(try rows(world.newStores.tasksIndex, "projects").count == 3)
        #expect(try rows(world.newStores.tasksIndex, "project_roots", "WHERE project_id = ?", [projectID]).map { $0["root_path"]?.string ?? "" } == [world.newPaths.beta2])
    }

    @Test("IMP24 what an import left without a folder is found on this computer for as long as its folder is not here")
    func imp24() throws {
        try world.freshTarget()
        #expect(try ZCodeMigrateCore.tasksWithoutFolder(zcodeHome: world.newHome) == .none)
        // The first import happens before the folder has arrived.
        let maps = try world.importOptions().map.filter { !$0.hasPrefix("\(world.oldPaths.beta)=") }
        var first = try world.importOptions(apply: true)
        first.map = maps
        first.allowedUnresolved = [world.oldPaths.beta]
        _ = try runImport(first)
        #expect(try ZCodeMigrateCore.tasksWithoutFolder(zcodeHome: world.newHome) == TasksWithoutFolder(
            taskCount: 1, projectCount: 1, folders: [TasksWithoutFolder.Folder(path: world.oldPaths.beta, project: "beta (imported)", taskCount: 1)]
        ))
        // Read only, so it is said while ZCode is open too: nothing changed.
        try FileManager.default.createDirectory(atPath: world.newPaths.beta2, withIntermediateDirectories: true)
        _ = try runImport(world.importOptions(apply: true))
        #expect(try ZCodeMigrateCore.tasksWithoutFolder(zcodeHome: world.newHome) == .none)
        // A computer where ZCode never ran has nothing to look at.
        #expect(try ZCodeMigrateCore.tasksWithoutFolder(zcodeHome: join(world.root, "nowhere", ".zcode")) == .none)
    }

    @Test("IMP19 a metadata-only export imports tasks without sessions")
    func imp19() throws {
        try world.freshTarget()
        let plan = try runImport(world.importOptions(archive: world.metadataOnlyArchive.outDir, apply: true)).plan
        #expect(plan.counts.tasksImported == 6)
        #expect(try taskRows().count == 6)
        #expect(try rows(world.newStores.cliDb, "session").isEmpty)
    }
}
