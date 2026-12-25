// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

// The acceptance scenarios of SPEC.md, run against the Swift engine. Scenario ids and
// titles match `test/e2e.mjs`; this file covers export (EXP01–EXP09).

import Foundation
import Testing
@testable import ZCodeMigrateCore
import TestWorld

private let world = World.shared

extension Acceptance.ExportScenarios {
    /// A number from a row, whether SQLite stored it as an integer or a real; -1 when it is absent.
    private func number(_ value: JSONValue?) -> Int {
        if let value = value?.int { return Int(value) }
        return value?.double.map { Int($0) } ?? -1
    }

    private func ids(_ values: [JSONObject], _ key: String = "id") -> [String] { values.map { $0[key]?.string ?? "" } }

    @Test("EXP01 export leaves the source databases byte-for-byte unchanged, and is repeatable")
    func exp01() throws {
        let files = [world.oldStores.tasksIndex, world.oldStores.cliDb]
        let before = try files.map(fileHash)
        let again = try runExport(ExportOptions(zcodeHome: world.oldHome, out: URL(fileURLWithPath: join(world.root, "export-again")), includeAutomations: true))
        #expect(try files.map(fileHash) == before)
        #expect(again.manifest["files"] == world.archive.manifest["files"])
        #expect(world.archive.manifest["appVersion"]?.string == APP)
    }

    @Test("EXP02 deleted, purged, remote-host and remote-identity tasks are not exported")
    func exp02() throws {
        let tasks = try world.openArchive().readJson("tasks.json")["tasks"].objects
        #expect(ids(tasks, "task_id").sorted() == ["sess_t1-main", "sess_t11-h0", "sess_t2-arch", "sess_t3-run", "sess_t4-wt", "sess_t5-def", "sess_t6-rm"])
        let projects = try world.openArchive().readJson("projects.json")["projects"].objects
        #expect(ids(projects, "project_id").sorted() == ["p-alpha", "p-beta"])
    }

    @Test("EXP03 subagent sessions travel with their parent; message and part rows keep their sequence")
    func exp03() throws {
        let file = try world.openArchive().readJson("sessions/sess_t1-main.json")
        #expect(ids(file["session"].objects).sorted() == ["sess_subagent_x", "sess_t1-main"])
        #expect(ids(file["message"].objects) == ["m2", "m3", "m1", "m4"])
        #expect(file["message"].objects.map { number($0["sequence"]) } == [0, 1, 2, 0])
        #expect(ids(file["part"].objects) == ["p1", "p2", "p3"])
        #expect(file["todo"].objects.count == 2)
        #expect(file["session_entry"].objects.count == 1)
        #expect(file["session_input"].objects.count == 1)
        #expect(file["leftBehind"] == ["tool_usage": 1])
    }

    @Test("EXP04 a task that was running is exported idle, in the column and in meta_json")
    func exp04() throws {
        let tasks = try world.openArchive().readJson("tasks.json")["tasks"].objects
        let running = tasks.first { $0["task_id"]?.string == "sess_t3-run" }
        #expect(running?["task_status"] == .null)
        let meta = try JSON.parse(running?["meta_json"]?.string ?? "null")
        #expect(meta.object?.keys.contains("status") == false)
        #expect(hasWarning(world.archive.manifest["warnings"], "1 task\\(s\\) were running at export time"))
    }

    @Test("EXP05 the manifest hashes every file; a modified or missing file is refused")
    func exp05() throws {
        let tampered = join(world.root, "tampered")
        try copyTree(world.archive.outDir.path, tampered)
        let tasksPath = join(tampered, "tasks.json")
        try ((try String(contentsOfFile: tasksPath, encoding: .utf8)) + " ").write(toFile: tasksPath, atomically: true, encoding: .utf8)
        rejects("does not match its manifest hash") { try openArchive(at: URL(fileURLWithPath: tampered)) }

        let truncated = join(world.root, "truncated")
        try copyTree(world.archive.outDir.path, truncated)
        try FileManager.default.removeItem(atPath: join(truncated, "automations.json"))
        rejects("incomplete") { try openArchive(at: URL(fileURLWithPath: truncated)) }
    }

    @Test("EXP06 the export contains only the kinds of files the spec names")
    func exp06() throws {
        let files = world.archive.manifest["files"]?.object?.keys ?? []
        let kinds = Set(files.map { $0.contains("/") ? String($0.split(separator: "/")[0]) : $0 }).sorted()
        #expect(kinds == ["automations.json", "projects.json", "sessions", "snapshots", "tasks.json"])
        let listing = try FileManager.default.contentsOfDirectory(atPath: world.archive.outDir.path).sorted()
        #expect(listing == (kinds + ["manifest.json"]).sorted())
    }

    @Test("EXP07 a worktree task is exported as it was; demotion happens on import")
    func exp07() throws {
        let tasks = try world.openArchive().readJson("tasks.json")["tasks"].objects
        let worktreeTask = tasks.first { $0["task_id"]?.string == "sess_t4-wt" }
        #expect(worktreeTask?["worktree_root"]?.string == world.oldPaths.worktree)
        #expect(worktreeTask?["workspace_path"]?.string == world.oldPaths.worktree)
    }

    @Test("EXP08 automations are opt-in and export definition columns only")
    func exp08() throws {
        let automations = try world.openArchive().readJson("automations.json")["automations"].objects
        #expect(ids(automations, "automation_id") == ["a-1"])
        for column in automations[0].keys { #expect(AUTOMATION_DEFINITION_COLUMNS.contains(column), "\(column) is not a definition column") }
        for runtime in ["enabled", "next_run_at", "run_count", "last_error", "dispatch_status"] {
            #expect(!automations[0].keys.contains(runtime), "\(runtime) is runtime state")
        }
        #expect(world.metadataOnlyArchive.manifest["files"]?.object?.keys.sorted() == ["projects.json", "tasks.json"])
        let counts = world.metadataOnlyArchive.manifest["counts"] ?? .null
        #expect([number(counts["sessions"]), number(counts["snapshots"])] == [0, 0] as [Int])
    }

    @Test("EXP09 a task of a removed project is exported uncategorized and counted")
    func exp09() throws {
        let tasks = try world.openArchive().readJson("tasks.json")["tasks"].objects
        let removed = tasks.first { $0["task_id"]?.string == "sess_t6-rm" }
        #expect(removed?["project_id"] == .null)
        #expect(hasWarning(world.archive.manifest["warnings"], "1 task\\(s\\) belonged to removed or remote projects"))
    }
}

func hasWarning(_ warnings: JSONValue?, _ pattern: String) -> Bool {
    (warnings?.array ?? []).contains { matches($0.string ?? "", pattern) }
}

/// The same value with one member replaced.
func setting(_ value: JSONValue, _ key: String, _ member: JSONValue) -> JSONValue {
    var copy = value
    copy[key] = member
    return copy
}
