// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

// The flows behind the app's screens, driven end to end against a sandbox: a fake "desktop"
// stands in for the save and open panels, Finder and ZCode itself, so nothing here touches the
// person's real ZCode data, quits anything or opens a window.

import Foundation
import Testing
import ZCodeMigrateCore
import TestWorld
@testable import ZCodeTransferUI

/// The desktop as far as the flows are concerned, with canned answers.
@MainActor
private final class FakeDesktop: Platform {
    var dataRoot: String
    var saveLocation: URL?
    var transferFile: URL?
    var folderAnswers: [URL] = []
    var revealed: [URL] = []
    var running = false
    /// Set to make ZCode refuse to quit.
    var refusesToQuit = false
    var quitCalls = 0
    var openCalls = 0

    init(dataRoot: String) {
        self.dataRoot = dataRoot
    }

    func chooseSaveLocation(suggestedName: String) async -> URL? { saveLocation }
    func chooseTransferFile() async -> URL? { transferFile }
    func chooseFolder(message: String) async -> URL? { folderAnswers.isEmpty ? nil : folderAnswers.removeFirst() }
    func revealInFinder(_ url: URL) { revealed.append(url) }
    func isZCodeRunning() -> Bool { running }
    /// The sandbox has no lock files; the real ZCode on the machine running the tests is irrelevant here.
    func runningMarkers() -> [String] { [] }
    func quitZCode() async -> Bool {
        quitCalls += 1
        if refusesToQuit { return false }
        running = false
        return true
    }
    @discardableResult func openZCode() -> Bool {
        openCalls += 1
        return true
    }
}

/// A private pair of Macs for the app tests, apart from the one the engine scenarios rebuild.
@MainActor
private final class AppSandbox {
    let root: String
    let oldHome: String
    let newHome: String
    let oldPaths: OldPaths
    let newPaths: NewPaths
    let transferFile: URL
    let desktop: FakeDesktop

    init() throws {
        root = join(NSTemporaryDirectory(), "zcode-transfer-app-\(UUID().uuidString.prefix(6))")
        oldHome = join(root, "old", ".zcode")
        newHome = join(root, "new", ".zcode")
        oldPaths = try seedOldMac(oldHome)
        // What the app's save screen produces: an export folded into one transfer file.
        let export = try runExport(ExportOptions(zcodeHome: oldHome, out: URL(fileURLWithPath: join(root, "export")), includeAutomations: true))
        transferFile = URL(fileURLWithPath: join(root, "ZCode Transfer 2026-12-24.zcodetransfer"))
        try TransferFile.write(directory: export.outDir, to: transferFile)
        newPaths = try seedNewMac(newHome)
        // As ZCode's own SQLite leaves them after it quits: one file each, no -wal and no -shm.
        for database in [join(newHome, "v2", "tasks-index.sqlite"), join(newHome, "cli", "db", "db.sqlite")] {
            for sidecar in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: database + sidecar) }
        }
        desktop = FakeDesktop(dataRoot: newHome)
        desktop.transferFile = transferFile
    }

    /// The old Mac's folders are gone, as they would be on another computer.
    func retireOldMac() throws {
        for directory in oldPaths.all { try FileManager.default.removeItem(atPath: directory) }
    }

    var tasks: String { join(newHome, "v2", "tasks-index.sqlite") }
    func taskIDs() throws -> [String] { try rows(tasks, "tasks").map { $0["task_id"]?.string ?? "" }.sorted() }
    func backups() -> [ImportBackup] { listBackups(Stores(dataRoot: newHome)) }
}

@Suite("The app's flows", .serialized)
struct FlowTests {
    @MainActor
    private func withSandbox(_ body: (AppSandbox) async throws -> Void) async throws {
        let sandbox = try AppSandbox()
        defer { try? FileManager.default.removeItem(atPath: sandbox.root) }
        try await body(sandbox)
    }

    // ---- Saving --------------------------------------------------------------------------------

    @Test("Saving reads what there is, then writes one file that opens again") @MainActor
    func saving() async throws {
        try await withSandbox { sandbox in
            let old = FakeDesktop(dataRoot: sandbox.oldHome)
            let model = TransferModel(platform: old)
            await model.startSaving()
            #expect(model.screen == .save)
            #expect(model.save.stage == .ready)
            let summary = try #require(model.save.summary)
            #expect(summary.projects.map(\.name) == ["alpha", "beta"])
            #expect(summary.projects.map(\.taskCount) == [3, 1])
            #expect(summary.totalTasks == 7)
            #expect(summary.uncategorizedTasks == 3)
            #expect(summary.automations == 1)

            old.saveLocation = URL(fileURLWithPath: join(sandbox.root, "out", "Transfer.zcodetransfer"))
            await model.saveFile()
            #expect(model.save.stage == .saved, "\(model.problem.map { "\($0.title) \($0.text)" } ?? "no problem recorded")")
            #expect(model.save.savedFile == old.saveLocation)
            // The file is a whole export: the engine, and so the other tool, can read it.
            let archive = try openArchive(at: old.saveLocation!)
            #expect(archive.listFiles().count == 9)
            #expect(try archive.readJson("tasks.json")["tasks"].objects.count == 7)
            #expect(try JSON.parse(archive.readBytes("automations.json")).object?["automations"]?.objects.count == 1)
        }
    }

    @Test("Without automations, the saved file has none") @MainActor
    func savingWithoutAutomations() async throws {
        try await withSandbox { sandbox in
            let old = FakeDesktop(dataRoot: sandbox.oldHome)
            old.saveLocation = URL(fileURLWithPath: join(sandbox.root, "out", "Transfer.zcodetransfer"))
            let model = TransferModel(platform: old)
            await model.startSaving()
            await model.setIncludeAutomations(false)
            await model.saveFile()
            #expect(model.save.stage == .saved)
            let files = try openArchive(at: old.saveLocation!).listFiles()
            #expect(files.count == 8)
        }
    }

    @Test("A copy of what is saved is in the temp folder only while it is being saved") @MainActor
    func noCopiesLeftBehind() async throws {
        try await withSandbox { sandbox in
            let temporary = FileManager.default.temporaryDirectory.path
            func workFolders() throws -> [String] {
                try FileManager.default.contentsOfDirectory(atPath: temporary).filter { $0.hasPrefix("zcode-transfer-work-") }.sorted()
            }
            let before = try workFolders()

            let old = FakeDesktop(dataRoot: sandbox.oldHome)
            old.saveLocation = URL(fileURLWithPath: join(sandbox.root, "out", "Transfer.zcodetransfer"))
            let model = TransferModel(platform: old)
            await model.startSaving()
            await model.saveFile()
            #expect(model.save.stage == .saved)
            // Both exports ran through the work folder; what they left in it is nothing.
            let after = try workFolders()
            #expect(after.count == before.count + 1)
            for folder in Set(after).subtracting(before) {
                #expect(try FileManager.default.contentsOfDirectory(atPath: join(temporary, folder)).isEmpty)
            }
            model.discardWorkFolder()
            #expect(try workFolders() == before)

            // A run that could not end cleanly leaves a folder behind; the next run removes it.
            let stale = join(temporary, "zcode-transfer-work-stale")
            try FileManager.default.createDirectory(atPath: stale, withIntermediateDirectories: true)
            try Data("a copy of a conversation".utf8).write(to: URL(fileURLWithPath: join(stale, "sessions")))
            TransferModel.removeAbandonedWorkFolders()
            #expect(try workFolders() == before)
        }
    }

    @Test("On a Mac where ZCode has never run, saving says so instead of failing") @MainActor
    func savingBeforeZCodeRan() async throws {
        try await withSandbox { sandbox in
            let empty = join(sandbox.root, "empty", ".zcode")
            let model = TransferModel(platform: FakeDesktop(dataRoot: empty))
            await model.startSaving()
            #expect(model.save.stage == .failed)
            #expect(model.problem?.title == "ZCode hasn’t been set up on this Mac yet.")
        }
    }

    // ---- Bringing over -------------------------------------------------------------------------

    @Test("Opening a file shows what will happen, and where each folder is") @MainActor
    func reviewing() async throws {
        try await withSandbox { sandbox in
            try sandbox.retireOldMac()
            let model = TransferModel(platform: sandbox.desktop)
            await model.startBringingOver()
            #expect(model.bringOver.stage == .choosing)
            #expect(model.bringOver.backups.isEmpty)

            await model.openTransferFile(sandbox.transferFile)
            let flow = model.bringOver
            #expect(flow.stage == .reviewing)
            #expect(flow.projects.map(\.name) == ["alpha", "beta"])
            #expect(flow.projects.map(\.taskCount) == [3, 1])
            #expect(flow.looseTaskCount == 3)
            #expect(flow.sourceVersion == APP)
            #expect(flow.automations == 1)
            // alpha's own folder is recognised without help: this Mac already has a repository
            // with the same git remote, which is where the project here lives.
            #expect(flow.projects[0].folders.map { $0.found } == [true, false])
            #expect(flow.projects[0].folders.first?.how == "same git remote")
            #expect(flow.projects[0].joinsExisting == "alpha")
            // Still to find: alpha's second folder, beta, and a task outside every project.
            #expect(flow.missing.map(\.original) == [sandbox.oldPaths.alphaExtra, sandbox.oldPaths.beta, sandbox.oldPaths.removedRepo],
                    "\(flow.projects.map { "\($0.name): \($0.folders.map { "\($0.original) → \($0.mapped)" })" }) · loose: \(flow.looseFolders.map(\.original))")
            // Tasks outside every project: one works in ZCode’s own workspace, which is inside the
            // data folder that comes over by itself; the other’s folder is gone.
            #expect(flow.looseFolders.map { "\($0.original) → \($0.found) · \($0.how ?? "")" } == [
                "\(join(sandbox.oldHome, "workspace", "default")) → true · inside ZCode’s own folder",
                "\(sandbox.oldPaths.removedRepo) → false · ",
            ])
            // The engine's only report here is advice about a command-line option. The list above
            // already shows the folders, with a way to find each.
            #expect(flow.warnings.isEmpty)
            // Nothing has been written by looking.
            #expect(try sandbox.taskIDs().isEmpty)
            #expect(sandbox.backups().isEmpty)
        }
    }

    @Test("Every report of the engine is said in plain words, or left to the screens") @MainActor
    func plainWords() {
        let reports = [
            "2 task(s) belonged to removed or remote projects and are exported as uncategorized.",
            "1 task(s) were running at export time and are exported as idle.",
            "Not carried by this prototype: tool_usage=1 rows of workflow journals and usage records.",
            "3 CLI session(s) have no task row and were not exported.",
            "2 session_input row(s) have an id this computer already has for another conversation, and are imported under new ids.",
            "2 folders on this computer share the git remote of /old/beta; add --map to choose one.",
            "This ZCode has no task_group_members table; 4 row(s) are dropped.",
            "2 path(s) do not exist on this computer. Add --map OLD=NEW for each, or pass --allow-unresolved to keep the old paths.",
            "meta_json of task sess_t1 is not valid JSON; kept as is.",
            "File not listed in the manifest was ignored: sessions/extra.json",
            "Something no one has worded yet.",
        ]
        #expect(plainWarnings(reports) == [
            "1 task was still running when the file was saved. It comes over as not running.",
            "Usage statistics and workflow logs are not in the file.",
            "3 conversations from the command line have no task in ZCode, and are not in the file.",
            "2 queued messages in the file have the same id as ones already on this computer. They come over under new ids; nothing here is replaced.",
            "The ZCode on this Mac has no place for 4 entries of the file (“task_group_members”), so they are left out.",
            "The extra details saved with one task are not in their usual form. They are brought over as they are.",
            "Something that is not part of the transfer file was inside it (“extra.json”). It was ignored.",
            "Something no one has worded yet.",
        ])
        #expect(plainWarnings(["1 path(s) do not exist on this Mac. Add --map OLD=NEW for each, or pass --allow-unresolved to keep the old paths."]).isEmpty)
        let one = plainWarnings(["This ZCode has no task_groups table; 1 row(s) are dropped."])
        #expect(one == ["The ZCode on this Mac has no place for 1 entry of the file (“task_groups”), so it is left out."])
        let single = plainWarnings(["1 session_input row(s) have an id this computer already has for another conversation, and are imported under new ids."])
        #expect(single == ["1 queued message in the file has the same id as one already on this computer. It comes over under a new id; nothing here is replaced."])
    }

    @Test("Looking in the right folder finds the projects by git remote and by name, and the rest by hand") @MainActor
    func findingFolders() async throws {
        try await withSandbox { sandbox in
            try sandbox.retireOldMac()
            let model = TransferModel(platform: sandbox.desktop)
            await model.openTransferFile(sandbox.transferFile)

            // The person points at their home folder on the new Mac.
            sandbox.desktop.folderAnswers = [URL(fileURLWithPath: (sandbox.newHome as NSString).deletingLastPathComponent)]
            await model.lookForFolders()
            let alpha = model.bringOver.projects[0]
            #expect(alpha.joinsExisting == "alpha", "found by its git remote, so the tasks join the project already here")
            let allFound = alpha.folders.allSatisfy(\.found)
            #expect(allFound)
            #expect(alpha.folders.map { $0.how ?? "" } == ["same git remote", "same folder name"])
            // The removed project's folder is found too, and the row says where it went; beta has
            // a different name on this Mac.
            #expect(model.bringOver.missing.map(\.original) == [sandbox.oldPaths.beta])
            #expect(model.bringOver.looseFolders.map { "\($0.mapped) · \($0.how ?? "")" } == [
                "\(join(sandbox.newHome, "workspace", "default")) · inside ZCode’s own folder",
                "\(sandbox.newPaths.removedRepo) · same folder name",
            ])

            // One folder, chosen by hand.
            let beta2 = URL(fileURLWithPath: sandbox.newPaths.beta2)
            try FileManager.default.createDirectory(at: beta2, withIntermediateDirectories: true)
            sandbox.desktop.folderAnswers = [beta2]
            await model.chooseFolder(for: model.bringOver.projects[1].folders[0])
            let beta = model.bringOver.projects[1]
            #expect(beta.folders.map { $0.mapped } == [sandbox.newPaths.beta2])
            #expect(beta.folders.first?.how == "you chose it")
            #expect(beta.arrivesAs == "beta (imported)", "the name beta is taken by a project already here")
            #expect(model.bringOver.missing.isEmpty)
        }
    }

    @Test("Bringing everything over closes ZCode, writes, opens ZCode again, and can be undone") @MainActor
    func bringingOverAndUndo() async throws {
        try await withSandbox { sandbox in
            try sandbox.retireOldMac()
            let desktop = sandbox.desktop
            let model = TransferModel(platform: desktop)
            await model.openTransferFile(sandbox.transferFile)

            // Looking further, then going ahead.
            desktop.folderAnswers = [URL(fileURLWithPath: (sandbox.newHome as NSString).deletingLastPathComponent)]
            await model.lookForFolders()
            #expect(model.bringOver.missing.count == 1)
            desktop.running = true
            desktop.folderAnswers = [URL(fileURLWithPath: sandbox.newPaths.betaExisting)]
            await model.chooseFolder(for: model.bringOver.projects[1].folders[0])
            #expect(model.zcodeRunning)

            await model.bringOver()
            #expect(desktop.quitCalls == 1)
            #expect(desktop.openCalls == 1)
            #expect(model.bringOver.stage == .done)
            #expect(model.bringOver.resultTasks == 6)
            #expect(model.bringOver.resultProjects == 2)
            #expect(model.problem == nil, "\(model.problem.map { "\($0.title) \($0.text)" } ?? "")")
            #expect(try sandbox.taskIDs() == ["sess_t1-main", "sess_t11-h0", "sess_t3-run", "sess_t4-wt", "sess_t5-def", "sess_t6-rm"])
            // Both projects were already here by name and folder, so both grew.
            #expect(model.bringOver.projects[1].joinsExisting == "beta")
            let backup = try #require(model.bringOver.importBackup)
            #expect(model.bringOver.backups.map(\.dir) == [backup.dir])
            #expect(FileManager.default.fileExists(atPath: join(backup.dir, "tasks-index.sqlite")))

            // Undone: ZCode is back to how it was before.
            desktop.running = true
            await model.undo(backup)
            #expect(model.problem == nil)
            #expect(desktop.quitCalls == 2)
            #expect(desktop.openCalls == 2)
            #expect(try sandbox.taskIDs().isEmpty)
            #expect(try rows(sandbox.tasks, "projects").count == 2)
            #expect(model.bringOver.stage == .choosing)
            #expect(model.bringOver.undoNote?.hasPrefix("Undone.") == true)
            // An import that was put back is nothing left to undo, now or after the app is opened again.
            #expect(model.bringOver.backups.isEmpty)
            #expect(sandbox.backups().first?.restoredAt != nil)
        }
    }

    @Test("Folders nobody can find can be left out, and the tasks keep their old paths") @MainActor
    func skippingFolders() async throws {
        try await withSandbox { sandbox in
            try sandbox.retireOldMac()
            let model = TransferModel(platform: sandbox.desktop)
            await model.openTransferFile(sandbox.transferFile)

            // Nothing happens while a folder is missing.
            await model.bringOver()
            #expect(model.bringOver.stage == .reviewing)
            #expect(try sandbox.taskIDs().isEmpty)

            let beta = model.bringOver.projects[1].folders[0]
            await model.skip(beta)
            #expect(model.bringOver.projects[1].folders[0].skipped)
            #expect(!model.bringOver.missing.contains { $0.original == beta.original })
            await model.unskip(model.bringOver.projects[1].folders[0])
            #expect(model.bringOver.missing.count == 3, "\(model.bringOver.missing.map(\.original))")

            await model.skipAllMissing()
            #expect(model.bringOver.missing.isEmpty)
            await model.bringOver()
            #expect(model.bringOver.stage == .done)
            #expect(try sandbox.taskIDs().count == 6)
            let running = try rows(sandbox.tasks, "tasks", "WHERE task_id = 'sess_t3-run'")[0]
            #expect(running["workspace_path"]?.string == sandbox.oldPaths.beta)
        }
    }

    @Test("A file whose queued message has the id of one already here is brought over anyway, and says so first") @MainActor
    func queuedMessageWithTakenID() async throws {
        try await withSandbox { sandbox in
            try sandbox.retireOldMac()
            // ZCode numbers the notices of finished background tasks from 1 again on every computer, so this computer has
            // a `runtime_command_6` of its own.
            let cliDB = join(sandbox.newHome, "cli", "db", "db.sqlite")
            do {
                let mine = try Database(path: cliDB, readOnly: false)
                defer { mine.close() }
                try ownConversation(mine, sandbox.newPaths.alpha, ["runtime_command_6"])
            }
            for sidecar in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: cliDB + sidecar) }
            let notices = join(sandbox.root, "notices")
            try copyTree(join(sandbox.root, "export"), notices)
            try doctor(notices, "sessions/sess_t3-run.json") { value in
                var copy = value
                copy["session_input"] = .array((value["session_input"].array ?? []) + [.object(backgroundNotice("runtime_command_6", "sess_t3-run"))])
                return copy
            }
            let file = URL(fileURLWithPath: join(sandbox.root, "notices.zcodetransfer"))
            try TransferFile.write(directory: URL(fileURLWithPath: notices), to: file)
            let model = TransferModel(platform: sandbox.desktop)
            await model.openTransferFile(file)

            // Said in the review, before anything is written.
            #expect(model.bringOver.warnings == [
                "1 queued message in the file has the same id as one already on this computer. It comes over under a new id; nothing here is replaced.",
            ])
            await model.skipAllMissing()
            #expect(model.bringOver.missing.isEmpty)
            await model.bringOver()
            #expect(model.bringOver.stage == .done)
            #expect(model.bringOver.resultTasks == 6)
            // The notice is here under a new id; this computer's own `runtime_command_6` is still its own.
            let inputs = try rows(cliDB, "session_input", "ORDER BY session_id").map { "\($0["id"]?.string ?? "") \($0["session_id"]?.string ?? "")" }
            #expect(inputs == ["runtime_command_6 sess_mine", "i1 sess_t1-main", "runtime_command_6:sess_t3-run sess_t3-run"])
        }
    }

    @Test("A project brought over without its folder gets no new task, and the app says so; once the folder is here, the same file points it at the folder") @MainActor
    func projectWithoutFolder() async throws {
        try await withSandbox { sandbox in
            try sandbox.retireOldMac()
            let model = TransferModel(platform: sandbox.desktop)
            await model.openTransferFile(sandbox.transferFile)
            // The person goes on without the folders, as they may.
            await model.skipAllMissing()
            var flow = model.bringOver
            // ZCode starts no new task in a project whose main folder is not here: beta is the one.
            #expect(flow.noFolderHere == 1)
            #expect(flow.pointedNow == 0)
            await model.bringOver()
            flow = model.bringOver
            #expect(flow.stage == .done)
            #expect(flow.resultTasks == 6)
            #expect(flow.noFolderHere == 1, "said again when it is done, with how to mend it")
            let betaID = try rows(sandbox.tasks, "projects", "WHERE name = 'beta (imported)'").first?["project_id"]?.string ?? ""
            #expect(try rows(sandbox.tasks, "project_roots", "WHERE project_id = ?", [betaID]).map { $0["root_path"]?.string ?? "" } == [sandbox.oldPaths.beta])

            // The folder has arrived since, somewhere else on this Mac, and the person says where.
            let arrived = join((sandbox.newHome as NSString).deletingLastPathComponent, "beta-arrived")
            try FileManager.default.createDirectory(atPath: arrived, withIntermediateDirectories: true)
            await model.startAnotherFile()
            await model.openTransferFile(sandbox.transferFile)
            sandbox.desktop.folderAnswers = [URL(fileURLWithPath: arrived)]
            await model.chooseFolder(for: model.bringOver.projects[1].folders[0])
            flow = model.bringOver
            // Nothing is imported again; what is here is pointed at its folder.
            #expect(flow.pointedNow == 1)
            #expect(flow.noFolderHere == 0)
            // The project keeps its id, so it is the same project, not a second one.
            #expect(flow.projects.map { "\($0.name) \($0.pointed)" } == ["alpha false", "beta true"])
            await model.skipAllMissing()
            #expect(model.bringOver.missing.isEmpty)
            await model.bringOver()
            flow = model.bringOver
            #expect(flow.stage == .done)
            #expect(flow.resultTasks == 0)
            #expect(flow.resultPointed == 1)

            // The project and its task are pointed at the folder, under the names and ids they already had.
            #expect(try rows(sandbox.tasks, "projects").count == 3)
            #expect(try rows(sandbox.tasks, "tasks").count == 6)
            #expect(try rows(sandbox.tasks, "project_roots", "WHERE project_id = ?", [betaID]).map { $0["root_path"]?.string ?? "" } == [arrived])
            #expect(try rows(sandbox.tasks, "tasks", "WHERE task_id = 'sess_t3-run'").first?["workspace_path"]?.string == arrived)
            #expect(try rows(join(sandbox.newHome, "cli", "db", "db.sqlite"), "session", "WHERE id = 'sess_t3-run'").first?["directory"]?.string == arrived)

            // A third time: everything is where it should be.
            await model.startAnotherFile()
            await model.openTransferFile(sandbox.transferFile)
            await model.skipAllMissing()
            flow = model.bringOver
            #expect(flow.pointedNow == 0)
            #expect(flow.nothingToDo)
        }
    }

    @Test("Tasks brought over without their folder are counted where a file is opened, and are pointed at their folders without the old Mac's file") @MainActor
    func repairWithoutFile() async throws {
        try await withSandbox { sandbox in
            try sandbox.retireOldMac()
            // The app's work folders in the temporary folder, by name.
            let temporary = FileManager.default.temporaryDirectory.path
            func workFolders() throws -> [String] {
                try FileManager.default.contentsOfDirectory(atPath: temporary).filter { $0.hasPrefix("zcode-transfer-work-") }.sorted()
            }
            let before = try workFolders()
            let model = TransferModel(platform: sandbox.desktop)
            await model.startBringingOver()
            #expect(model.withoutFolder == .none)

            // The person goes on without the folders.
            await model.openTransferFile(sandbox.transferFile)
            await model.skipAllMissing()
            await model.bringOver()
            #expect(model.bringOver.stage == .done)
            // Said where a file is opened, in the engine's own counts.
            let counted = try ZCodeMigrateCore.tasksWithoutFolder(zcodeHome: sandbox.newHome)
            #expect(counted.projectCount == 1)
            #expect(counted.taskCount >= 1)
            #expect(model.withoutFolder == counted)

            // One of the folders arrives. No file from the old Mac is at hand, and none is needed: this Mac's own
            // file is saved and opened, with everything that is here in it, under the names and ids it already has.
            let arrived = join((sandbox.newHome as NSString).deletingLastPathComponent, "beta-arrived")
            try FileManager.default.createDirectory(atPath: arrived, withIntermediateDirectories: true)
            await model.repairFolders()
            var flow = model.bringOver
            #expect(flow.stage == .reviewing)
            #expect(flow.file?.lastPathComponent.range(of: "^ZCode Transfer \\d{4}-\\d{2}-\\d{2}\\.zcodetransfer$", options: .regularExpression) != nil)
            // Nothing in it is new: it is this Mac's own state, saved a moment ago.
            #expect(flow.pointedNow == 0)
            #expect(flow.noFolderHere == 1)
            let imported = try #require(flow.projects.first { $0.name == "beta (imported)" })
            #expect(imported.folders.map { "\($0.original) \($0.found)" } == ["\(sandbox.oldPaths.beta) false"])
            // This Mac's own project of nearly the same name has its folder, and is left alone.
            #expect(flow.projects.first { $0.name == "beta" }?.folders.allSatisfy { $0.found } == true)
            let betaID = try rows(sandbox.tasks, "projects", "WHERE name = 'beta (imported)'").first?["project_id"]?.string ?? ""
            sandbox.desktop.folderAnswers = [URL(fileURLWithPath: arrived)]
            await model.chooseFolder(for: imported.folders[0])
            await model.skipAllMissing()
            flow = model.bringOver
            #expect(flow.missing.isEmpty)
            // Said in the review, before anything is written.
            #expect(flow.pointedNow == 1)
            #expect(flow.noFolderHere == 0)
            #expect(flow.projects.map { "\($0.name) \($0.pointed)" } == ["alpha false", "beta false", "beta (imported) true"])
            await model.bringOver()
            flow = model.bringOver
            #expect(flow.stage == .done)
            // Nothing is imported twice: the task that was here is pointed at its folder.
            #expect(flow.resultTasks == 0)
            #expect(flow.resultPointed == 1)
            #expect(flow.noFolderHere == 0)
            // The project keeps its id, so it is the same project, not a second one.
            #expect(try rows(sandbox.tasks, "projects").count == 3)
            #expect(try rows(sandbox.tasks, "tasks").count == 6)
            #expect(try rows(sandbox.tasks, "project_roots", "WHERE project_id = ?", [betaID]).map { $0["root_path"]?.string ?? "" } == [arrived])
            #expect(try rows(sandbox.tasks, "tasks", "WHERE task_id = 'sess_t3-run'").first?["workspace_path"]?.string == arrived)
            #expect(try rows(join(sandbox.newHome, "cli", "db", "db.sqlite"), "session", "WHERE id = 'sess_t3-run'").first?["directory"]?.string == arrived)
            // What is mended is no longer counted.
            #expect(model.withoutFolder.taskCount < counted.taskCount)
            #expect(model.withoutFolder == (try ZCodeMigrateCore.tasksWithoutFolder(zcodeHome: sandbox.newHome)))

            // The file that was saved to mend it goes when the person leaves it, and leaves nothing in the temp folder.
            await model.startAnotherFile()
            let after = try workFolders()
            #expect(after.count == before.count + 1)
            for folder in Set(after).subtracting(before) {
                #expect(try FileManager.default.contentsOfDirectory(atPath: join(temporary, folder)).isEmpty)
            }
            model.discardWorkFolder()
            #expect(try workFolders() == before)
        }
    }

    @Test("A file with nothing new is recognised, and takes no backup") @MainActor
    func nothingToDo() async throws {
        try await withSandbox { sandbox in
            try sandbox.retireOldMac()
            let model = TransferModel(platform: sandbox.desktop)
            await model.openTransferFile(sandbox.transferFile)
            await model.skipAllMissing()
            await model.bringOver()
            #expect(sandbox.backups().count == 1)

            await model.startAnotherFile()
            await model.openTransferFile(sandbox.transferFile)
            #expect(model.bringOver.nothingToDo)
            // ZCode is open, and is left alone: there is nothing to write.
            sandbox.desktop.running = true
            await model.refreshBackups()
            await model.bringOver()
            #expect(model.bringOver.stage == .done)
            #expect(model.bringOver.nothingToDo)
            #expect(model.bringOver.importBackup == nil)
            #expect(sandbox.desktop.quitCalls == 0)
            #expect(model.problem == nil)
            #expect(sandbox.backups().count == 1)
        }
    }

    @Test("A file that isn't a transfer file is refused in plain words, and nothing changes") @MainActor
    func damagedFile() async throws {
        try await withSandbox { sandbox in
            try sandbox.retireOldMac()
            let model = TransferModel(platform: sandbox.desktop)
            let damaged = URL(fileURLWithPath: join(sandbox.root, "broken.zcodetransfer"))
            try Data("not a transfer file".utf8).write(to: damaged)
            await model.openTransferFile(damaged)
            #expect(model.screen == .bringOver)
            #expect(model.bringOver.stage == .choosing)
            #expect(model.problem?.text.contains("transfer file") == true)
            #expect(try sandbox.taskIDs().isEmpty)

        }
    }

    @Test("If ZCode will not quit, nothing is written") @MainActor
    func zcodeStaysOpen() async throws {
        try await withSandbox { sandbox in
            try sandbox.retireOldMac()
            let desktop = sandbox.desktop
            let model = TransferModel(platform: desktop)
            await model.openTransferFile(sandbox.transferFile)
            await model.skipAllMissing()
            desktop.running = true
            desktop.refusesToQuit = true
            await model.refreshBackups()
            await model.bringOver()
            #expect(model.bringOver.stage == .reviewing)
            #expect(model.problem?.title == "ZCode is still open.")
            #expect(desktop.openCalls == 0)
            #expect(try sandbox.taskIDs().isEmpty)
            #expect(sandbox.backups().isEmpty)
        }
    }
}
