// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Foundation
import ZCodeMigrateCore

/// A problem shown in the window, in words the person can act on.
public struct Problem: Identifiable, Equatable {
    public let title: String
    public let text: String
    public var id: String { title + "\n" + text }

    public init(_ title: String, _ text: String = "") {
        self.title = title
        self.text = text
    }

    public init(_ error: Error) {
        if let error = error as? UserError {
            // The engine's messages are complete sentences with a plain-language explanation.
            self.init("That didn’t work.", error.message + (error.detail.map { "\n" + $0 } ?? ""))
        } else {
            self.init("Something went wrong.", (error as NSError).localizedDescription)
        }
    }
}

/// Everything the flows need from the desktop: panels, Finder, and ZCode itself.
/// The app supplies the real one; tests and screen snapshots supply their own.
@MainActor
public protocol Platform: AnyObject {
    /// Where ZCode keeps its data on this Mac.
    var dataRoot: String { get }
    func chooseSaveLocation(suggestedName: String) async -> URL?
    func chooseTransferFile() async -> URL?
    func chooseFolder(message: String) async -> URL?
    func revealInFinder(_ url: URL)
    func isZCodeRunning() -> Bool
    /// Asks ZCode to quit and waits for it to be gone. False when it is still running.
    func quitZCode() async -> Bool
    /// Opens ZCode. False when it is not installed where Launch Services can find it.
    @discardableResult func openZCode() -> Bool
    /// Lock files that show ZCode is open. The engine refuses to write while one of them is live.
    func runningMarkers() -> [String]
}

public extension Platform {
    func runningMarkers() -> [String] { defaultRunningMarkers() }
}

/// Counts up to three things, in words: "4 projects, 23 tasks, 410 messages".
public func counted(_ number: Int, _ singular: String, _ plural: String? = nil) -> String {
    "\(number) \(number == 1 ? singular : plural ?? singular + "s")"
}

/// A path the way people write it: the home folder shown as `~`.
public func displayPath(_ path: String) -> String {
    let home = NSHomeDirectory()
    return path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
}

/// What the engine reports about a transfer, in words for someone who has never seen a command
/// line. Left out: advice about command-line options, since the screens deal with those cases by
/// showing the folders and asking what to do. A report that is not recognised here is shown as
/// it is, so that nothing is kept from the person.
public func plainWarnings(_ warnings: [String]) -> [String] {
    var shown: [String] = []
    for warning in warnings {
        // The screen counts the tasks without a project.
        if warning.hasSuffix("are exported as uncategorized.") { continue }
        if warning.hasPrefix("Not carried by this prototype: ") {
            shown.append("Usage statistics and workflow logs are not in the file.")
        } else if let count = leadingNumber(of: warning), warning.hasSuffix("task(s) were running at export time and are exported as idle.") {
            shown.append("\(counted(count, "task")) \(count == 1 ? "was" : "were") still running when the file was saved. \(count == 1 ? "It comes" : "They come") over as not running.")
        } else if let count = leadingNumber(of: warning), warning.hasSuffix("CLI session(s) have no task row and were not exported.") {
            shown.append("\(counted(count, "conversation")) from the command line \(count == 1 ? "has" : "have") no task in ZCode, and \(count == 1 ? "is" : "are") not in the file.")
        } else if let count = leadingNumber(of: warning), warning.hasSuffix(" session_input row(s) have an id this computer already has for another conversation, and are imported under new ids.") {
            shown.append("\(counted(count, "queued message")) in the file \(count == 1 ? "has" : "have") the same id as \(count == 1 ? "one" : "ones") already on this computer. \(count == 1 ? "It comes" : "They come") over under \(count == 1 ? "a new id" : "new ids"); nothing here is replaced.")
        } else if let table = between(warning, "This ZCode has no ", " table; "), let count = leadingNumber(of: after(warning, " table; ")) {
            shown.append("The ZCode on this Mac has no place for \(counted(count, "entry", "entries")) of the file (“\(table)”), so \(count == 1 ? "it is" : "they are") left out.")
        } else if warning.hasPrefix("meta_json of task "), warning.hasSuffix(" is not valid JSON; kept as is.") {
            shown.append("The extra details saved with one task are not in their usual form. They are brought over as they are.")
        } else if warning.hasPrefix("File not listed in the manifest was ignored: ") {
            let name = (String(warning.dropFirst("File not listed in the manifest was ignored: ".count)) as NSString).lastPathComponent
            shown.append("Something that is not part of the transfer file was inside it (“\(name)”). It was ignored.")
        } else if warning.hasSuffix("; add --map to choose one.") || warning.hasSuffix("or pass --allow-unresolved to keep the old paths.") {
            // Advice about options: the folder it is about is in the list, with a way to find it.
            continue
        } else {
            shown.append(warning)
        }
    }
    return shown
}

/// The number a report starts with, as in "3 task(s) …".
private func leadingNumber(of text: String) -> Int? {
    Int(text.prefix { $0.isNumber })
}

/// What `text` holds between its `prefix` and the first `mark` after it, or nil when either is missing.
private func between(_ text: String, _ prefix: String, _ mark: String) -> String? {
    guard text.hasPrefix(prefix), let range = text.range(of: mark, range: text.index(text.startIndex, offsetBy: prefix.count)..<text.endIndex) else { return nil }
    return String(text[text.index(text.startIndex, offsetBy: prefix.count)..<range.lowerBound])
}

private func after(_ text: String, _ mark: String) -> String {
    guard let range = text.range(of: mark) else { return "" }
    return String(text[range.upperBound...])
}

// ---- Saving ----------------------------------------------------------------------------------

public struct SaveFlow: Equatable {
    public enum Stage: Equatable { case reading, ready, failed, saved }
    public var stage: Stage = .reading
    public var summary: ExportSummary?
    /// Scheduled automations travel too. They arrive switched off.
    public var includeAutomations = true
    public var savedFile: URL?
    public var savedBytes = 0
    /// What did not fit in the file, in plain words.
    public var warnings: [String] = []
}

// ---- Bringing over ---------------------------------------------------------------------------

/// One folder of a project, and whether it can be found on this Mac.
public struct FolderReview: Identifiable, Equatable {
    public var id: String { original }
    /// The folder as it was on the old Mac.
    public let original: String
    /// The folder as it will be written into ZCode here.
    public let mapped: String
    public let found: Bool
    /// In a word, how it was found: "same git remote", "same folder name", "you chose it"…
    public let how: String?
    /// The person accepted bringing tasks over with this folder missing.
    public let skipped: Bool
    /// The one task this folder is for, when it is not the project's own folder.
    public let taskTitle: String?
    /// The project's main folder: ZCode starts a new task only where that one is.
    public var primary = false
}

public struct ProjectReview: Identifiable, Equatable {
    public var id: String { sourceID }
    public let sourceID: String
    public let name: String
    public let taskCount: Int
    /// The project already on this Mac that these tasks are added to, if there is one.
    public let joinsExisting: String?
    /// The name it gets here when its old name is already taken.
    public let arrivesAs: String?
    /// Already on this Mac without a folder, and now pointed at the one that is found.
    public var pointed = false
    public var folders: [FolderReview]
}

public struct BringOverFlow: Equatable {
    public enum Stage: Equatable { case choosing, reviewing, done }
    public var stage: Stage = .choosing
    public var file: URL?
    public var savedAt: Date?
    public var sourceVersion: String?
    public var projects: [ProjectReview] = []
    /// Folders of tasks that belong to no project.
    public var looseFolders: [FolderReview] = []
    public var looseTaskCount = 0
    public var withoutConversations = false
    public var alreadyHere = 0
    public var deletedHere = 0
    /// Tasks already on this Mac that this import points at their folders, found now.
    public var pointedNow = 0
    /// Projects whose main folder is not on this Mac: ZCode starts no new task in them until it is.
    public var noFolderHere = 0
    public var automations = 0
    /// Nothing in the file is new to this Mac.
    public var nothingToDo = false
    /// What the last search for folders found, in a sentence.
    public var searchNote: String?
    /// Earlier imports on this Mac, newest first, each of which can be undone.
    public var backups: [ImportBackup] = []
    public var warnings: [String] = []

    /// Folder mappings the person chose, each `OLD=NEW`.
    var maps: [String] = []
    /// Mapped folders the person agreed to leave missing.
    var skipped: Set<String> = []
    /// How each folder the person pointed at was found, by its old path.
    var howChosen: [String: String] = [:]

    public var resultTasks = 0
    public var resultProjects = 0
    public var resultPointed = 0
    public var importBackup: ImportBackup?
    /// ZCode was open, so it was closed for the import and is being opened again.
    public var reopened = false
    public var undoNote: String?

    /// Folders that still have to be found, or accepted, before anything can be brought over.
    public var missing: [FolderReview] {
        (projects.flatMap(\.folders) + looseFolders).filter { !$0.found && !$0.skipped }
    }
}

// ---- The model -------------------------------------------------------------------------------

@MainActor
public final class TransferModel: ObservableObject {
    public enum Screen: Equatable { case welcome, save, bringOver }
    public enum Target { case oldMac, newMac }

    @Published public var screen: Screen = .welcome
    /// What is happening while the person waits, or nil when nothing is.
    @Published public var activity: String?
    @Published public var problem: Problem?
    @Published public var save = SaveFlow()
    @Published public var bringOver = BringOverFlow()
    /// Tasks already on this Mac whose folder is not here: ZCode cannot run commands in them until it is.
    @Published public var withoutFolder = TasksWithoutFolder.none
    /// Whether the "this is my new Mac" screen has been shown already, so a file opened from
    /// Finder lands on the right screen.
    @Published public private(set) var zcodeRunning = false

    public let platform: Platform
    private var work: WorkFolder?
    /// The file saved to point tasks at their folders. It is this app's own, and goes when the person leaves it.
    private var repairFile: URL?

    public init(platform: Platform) {
        self.platform = platform
    }

    public var stores: Stores { Stores(dataRoot: platform.dataRoot) }

    /// False when ZCode has not been set up on this Mac yet: it creates its data the first time it runs.
    public var zcodeIsSetUp: Bool { isFile(stores.tasksIndex) && isFile(stores.cliDb) }

    private func background<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do { continuation.resume(returning: try work()) } catch { continuation.resume(throwing: error) }
            }
        }
    }

    @discardableResult
    private func busy(_ text: String?, _ body: () async throws -> Void) async -> Bool {
        activity = text
        defer { activity = nil }
        do {
            try await body()
            return true
        } catch {
            problem = Problem(error)
            return false
        }
    }

    /// A private folder for what is being worked on. Between steps it is empty, and it goes away
    /// with the model or when the app quits: what passes through it is a copy of the person's data.
    private func scratch() throws -> URL {
        if let work { return work.url }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-transfer-work-\(randomUUID().prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        work = WorkFolder(url: url)
        return url
    }

    /// Removes the work folder now, if there is one. The app calls this when it quits.
    public func discardWorkFolder() {
        work = nil
    }

    /// Removes work folders left behind by an earlier run that could not end cleanly.
    public static func removeAbandonedWorkFolders() {
        let temporary = FileManager.default.temporaryDirectory.path
        for name in (try? FileManager.default.contentsOfDirectory(atPath: temporary)) ?? [] where name.hasPrefix("zcode-transfer-work-") {
            try? FileManager.default.removeItem(atPath: join(temporary, name))
        }
    }

    private func freshScratch(_ name: String) throws -> URL {
        let url = try scratch().appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.removeItem(at: url)
        return url
    }

    public func go(to screen: Screen) {
        problem = nil
        self.screen = screen
    }

    // ---- Saving on the old Mac ---------------------------------------------------------------

    public func startSaving() async {
        go(to: .save)
        save = SaveFlow(includeAutomations: save.includeAutomations)
        await readForSaving()
    }

    /// Reads what there is to save, so the screen can show it before anything is written.
    /// Automations are always counted here: the person needs to see that there are some before
    /// deciding whether they should travel.
    public func readForSaving() async {
        save.stage = .reading
        guard zcodeIsSetUp else {
            save.stage = .failed
            problem = Problem("ZCode hasn’t been set up on this Mac yet.", "Open ZCode once, then come back here.")
            return
        }
        await busy("Reading your projects…") { [self] in
            let out = try freshScratch("preview")
            let root = platform.dataRoot
            let summary = try await background {
                // The copy has done its job once it has been looked at.
                defer { try? FileManager.default.removeItem(at: out) }
                let result = try runExport(ExportOptions(zcodeHome: root, out: out, includeAutomations: true))
                return try summarizeExport(try openArchive(at: result.outDir))
            }
            save.summary = summary
            save.warnings = plainWarnings(summary.warnings)
            save.stage = .ready
        }
        if save.stage != .ready { save.stage = .failed }
    }

    public func setIncludeAutomations(_ include: Bool) async {
        save.includeAutomations = include
    }

    /// Saves everything as one transfer file where the person chooses.
    public func saveFile() async {
        guard let url = await platform.chooseSaveLocation(suggestedName: TransferFile.suggestedFileName()) else { return }
        let ok = await busy("Saving your transfer file…") { [self] in
            // Taken again at the last moment, so the file holds what ZCode knows right now.
            let out = try freshScratch("saving")
            let (root, automations) = (platform.dataRoot, save.includeAutomations)
            // The folder the person picked to save into may not exist yet.
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            save.savedBytes = try await background {
                // The copy has done its job once the file is written, or has failed to be.
                defer { try? FileManager.default.removeItem(at: out) }
                let result = try runExport(ExportOptions(zcodeHome: root, out: out, includeAutomations: automations))
                do {
                    try TransferFile.write(directory: result.outDir, to: url)
                } catch {
                    try? FileManager.default.removeItem(at: url)
                    throw error
                }
                let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
                return size?.intValue ?? 0
            }
        }
        guard ok else { return }
        save.savedFile = url
        save.stage = .saved
    }

    public func showSavedFileInFinder() {
        if let file = save.savedFile { platform.revealInFinder(file) }
    }

    // ---- Bringing over on the new Mac --------------------------------------------------------

    public func startBringingOver() async {
        go(to: .bringOver)
        if bringOver.stage == .done { await startAnotherFile() }
        await refreshBackups()
    }

    /// Back to the drop zone, ready for the next file.
    public func startAnotherFile() async {
        problem = nil
        bringOver = BringOverFlow(backups: bringOver.backups, undoNote: bringOver.undoNote)
        // The file saved to point tasks at their folders has done its job.
        if let repairFile { try? FileManager.default.removeItem(at: repairFile) }
        repairFile = nil
    }

    public func refreshBackups() async {
        let root = platform.dataRoot
        // An import that was put back is no longer in ZCode, so it is nothing to undo.
        let found = (try? await background { listBackups(Stores(dataRoot: root)) }) ?? []
        bringOver.backups = found.filter { $0.restoredAt == nil }
        zcodeRunning = platform.isZCodeRunning()
        // What is here without its folder is only a note: a lookup that fails is a note gone, never a screen that will not show.
        withoutFolder = (try? await background { try ZCodeMigrateCore.tasksWithoutFolder(zcodeHome: root) }) ?? .none
    }

    /// Points tasks already on this Mac at their folders, found now, without a file from the old Mac: this Mac's own
    /// file is saved, and opened as one from the old Mac would be. What is already here is then only pointed at the
    /// folders, never imported twice.
    public func repairFolders() async {
        problem = nil
        guard zcodeIsSetUp else {
            problem = Problem("ZCode hasn’t been set up on this Mac yet.", "Open ZCode once and quit it, then point your tasks at their folders.")
            return
        }
        let root = platform.dataRoot
        let name = TransferFile.suggestedFileName()
        let ok = await busy("Saving a file of what is on this Mac…") { [self] in
            let out = try freshScratch("repairing")
            // The folder it was saved into has done its job once it is folded into the one file.
            defer { try? FileManager.default.removeItem(at: out) }
            let saved = try await background {
                let result = try runExport(ExportOptions(zcodeHome: root, out: out, includeAutomations: false))
                let file = try self.scratch().appendingPathComponent(name)
                try? FileManager.default.removeItem(at: file)
                try TransferFile.write(directory: result.outDir, to: file)
                return file
            }
            repairFile = saved
        }
        guard ok else { return }
        await openTransferFile(repairFile ?? URL(fileURLWithPath: "/"))
    }

    public func chooseTransferFile() async {
        if let url = await platform.chooseTransferFile() { await openTransferFile(url) }
    }

    /// Opens a transfer file, whether chosen, dropped on the window or double-clicked in Finder.
    public func openTransferFile(_ url: URL) async {
        screen = .bringOver
        problem = nil
        // Another file takes the place of the one saved to point tasks at their folders, which has done its job.
        if let repairFile, repairFile != url {
            try? FileManager.default.removeItem(at: repairFile)
            self.repairFile = nil
        }
        guard zcodeIsSetUp else {
            problem = Problem("ZCode hasn’t been set up on this Mac yet.", "Open ZCode once and quit it, then bring your file over.")
            return
        }
        bringOver = BringOverFlow(stage: .reviewing, file: url, backups: bringOver.backups)
        await busy("Checking the transfer file…") { [self] in try await review() }
        if bringOver.projects.isEmpty && bringOver.looseTaskCount == 0 { bringOver.stage = .choosing }
    }

    /// Works out what the file would change here, without writing anything.
    private func review() async throws {
        let options = importOptions(apply: false)
        let result = try await background { try runImport(options) }
        let document = try result.archive.readJson("projects.json")
        let tasks = try result.archive.readJson("tasks.json")["tasks"].objects
        let mapper = PathMapper(result.plan.maps.map { PathMapper.Entry(from: $0.from, to: $0.to, reason: $0.reason) })
        let rootRows = document["project_roots"].objects.sorted { ($0["position"]?.double ?? 0) < ($1["position"]?.double ?? 0) }

        func folder(_ old: String, mapped: String, ofTask taskID: String? = nil, primary: Bool = false) -> FolderReview {
            let skipped = bringOver.skipped.contains(mapped)
            let exists = isDirectory(mapped)
            var how: String?
            if !skipped, exists {
                if let chosen = bringOver.howChosen[old] {
                    how = chosen
                } else if let reason = mapper.rule(for: old)?.reason {
                    switch reason {
                    case "--map": how = nil
                    case "data root": how = "inside ZCode’s own folder"
                    default: how = reason
                    }
                } else if mapped == old {
                    how = "same place as before"
                }
            }
            return FolderReview(original: old, mapped: mapped, found: exists, how: how, skipped: skipped, taskTitle: taskID.flatMap { titleOfTask[$0] }, primary: primary)
        }
        let projectOfTask = Dictionary(tasks.compactMap { task in task["task_id"]?.string.map { ($0, task["project_id"]?.string) } }, uniquingKeysWith: { first, _ in first })
        let titleOfTask = Dictionary(tasks.compactMap { task in task["task_id"]?.string.map { ($0, task["title"]?.string ?? "") } }, uniquingKeysWith: { first, _ in first })
        let projectsInFile = document["projects"].objects
        let foldersOfProject = projectsInFile.map { project -> (id: String, folders: [FolderReview]) in
            let id = project["project_id"]?.string ?? ""
            let rows = rootRows.filter { $0["project_id"]?.string == id }
            let namesPrimary = rows.contains { ($0["is_primary"]?.int ?? 0) == 1 }
            // ZCode's rule: a new task needs the project's main folder. The first folder stands in when none is marked.
            let folders = rows.enumerated().map { at, row in
                let old = row["root_path"]?.string ?? ""
                return folder(old, mapped: mapper.map(old) ?? old, primary: (row["is_primary"]?.int ?? 0) == 1 || (!namesPrimary && at == 0))
            }
            return (id, folders)
        }
        // A task's own folder, when it is not its project's: ZCode needs each of them. It is listed
        // when it is missing, or when it is somewhere else on this Mac than it was on the old one.
        // A task that belongs to no project is listed apart from every project.
        let workspaces = Dictionary(tasks.compactMap { task in task["task_id"]?.string.map { ($0, task["workspace_path"]?.string ?? "") } }, uniquingKeysWith: { first, _ in first })
        var listed = Set(foldersOfProject.flatMap { $0.folders.map { $0.mapped } })
        var taskFolders: [String?: [FolderReview]] = [:]
        func listTaskFolder(_ old: String, _ mapped: String, _ taskID: String?) {
            guard let taskID, !mapped.isEmpty, !listed.contains(mapped), mapped != old || !isDirectory(mapped) else { return }
            listed.insert(mapped)
            taskFolders[projectOfTask[taskID] ?? nil, default: []].append(folder(old, mapped: mapped, ofTask: taskID))
        }
        for entry in result.plan.tasks where entry.action == .insert {
            listTaskFolder(workspaces[entry.taskID] ?? "", entry.row["workspace_path"]?.string ?? "", entry.taskID)
        }
        // A task already here, pointed at its folder now.
        for entry in result.plan.tasks where entry.action == .repoint {
            let old = workspaces[entry.taskID] ?? ""
            listTaskFolder(old, entry.changes["workspace_path"]?.string ?? (mapper.map(old) ?? old), entry.taskID)
        }
        // A session of a task can have a folder of its own.
        for entry in result.plan.unresolved where entry.sessionID != nil {
            listTaskFolder(entry.original, entry.mapped, entry.taskID)
        }
        let projects: [ProjectReview] = projectsInFile.compactMap { project in
            guard let id = project["project_id"]?.string else { return nil }
            let plan = result.plan.projects.first { $0.sourceID == id }
            let arrivesAs = plan?.action == .create && plan?.renamed == true ? plan?.name : nil
            return ProjectReview(
                sourceID: id, name: project["name"]?.string ?? id, taskCount: tasks.filter { $0["project_id"]?.string == id }.count,
                joinsExisting: plan?.action == .merge ? plan?.name : nil, arrivesAs: arrivesAs,
                pointed: plan?.action == .repoint && !(plan?.moves.isEmpty ?? true),
                folders: (foldersOfProject.first { $0.id == id }?.folders ?? []) + (taskFolders[id] ?? [])
            )
        }
        bringOver.savedAt = result.archive.createdAt.flatMap { ISO8601DateFormatter().date(from: $0.replacingOccurrences(of: "\\.\\d+", with: "", options: .regularExpression)) }
        bringOver.sourceVersion = result.plan.sourceVersion
        bringOver.withoutConversations = result.archive.listFiles("sessions/").isEmpty
        bringOver.projects = projects
        bringOver.looseTaskCount = tasks.filter { nonEmpty($0["project_id"] ?? .null) == nil }.count
        bringOver.looseFolders = taskFolders[nil] ?? []
        bringOver.alreadyHere = result.plan.counts.tasksExisting
        bringOver.deletedHere = result.plan.counts.tasksPurged
        bringOver.pointedNow = result.plan.counts.tasksRepointed
        // ZCode starts no new task in a project whose main folder is not on this Mac.
        bringOver.noFolderHere = projects.filter { $0.folders.contains { $0.primary && !$0.found } }.count
        bringOver.automations = result.plan.automations.filter { $0.action == .insert }.count
        bringOver.nothingToDo = result.plan.writes == 0
        bringOver.warnings = plainWarnings(result.plan.warnings)
        zcodeRunning = platform.isZCodeRunning()
    }

    private func importOptions(apply: Bool) -> ImportOptions {
        var options = ImportOptions(
            archive: bringOver.file ?? URL(fileURLWithPath: "/"), zcodeHome: platform.dataRoot, map: bringOver.maps,
            apply: apply, allowRunning: !apply, allowedUnresolved: bringOver.skipped, runningMarkers: platform.runningMarkers()
        )
        options.progress = { [weak self] step in Task { @MainActor in self?.activity = step.text } }
        return options
    }

    /// The person points at one folder for one exported folder.
    public func chooseFolder(for folder: FolderReview) async {
        guard let chosen = await platform.chooseFolder(message: "Choose the folder “\(folder.original)” became on this Mac") else { return }
        point(folder.original, at: chosen.path, how: "you chose it")
        await replan()
    }

    /// Searches a folder the person picks for all the missing project folders at once.
    public func lookForFolders() async {
        guard let root = await platform.chooseFolder(message: "Choose the folder that holds your projects on this Mac") else { return }
        await busy("Looking for your projects…") { [self] in
            let wanted = bringOver.missing.map { WantedFolder(path: $0.original, remote: remoteOf($0.original)) }
            let found = try ProjectLocator.locate(wanted, under: root.path)
            for match in found.matches { point(match.key, at: match.value.folder, how: match.value.how == .sameRemote ? "same git remote" : "same folder name") }
            let names = found.matches.keys
            if names.isEmpty {
                bringOver.searchNote = "None of the \(counted(wanted.count, "missing folder")) turned up among the \(counted(found.foldersSearched, "folder")) in \(displayPath(root.path))."
            } else {
                bringOver.searchNote = "Found \(counted(names.count, "of the missing folder")) in \(displayPath(root.path)) by looking at \(counted(found.foldersSearched, "folder"))."
            }
            try await review()
        }
    }

    private func remoteOf(_ oldPath: String) -> String? {
        // Read again from the open file; it is verified and small.
        guard let file = bringOver.file, let archive = try? openArchive(at: file), let document = try? archive.readJson("projects.json").object else { return nil }
        return document.value("roots", oldPath, "gitRemote").string
    }

    private func point(_ old: String, at new: String, how: String) {
        bringOver.maps.removeAll { $0.hasPrefix(old + "=") }
        bringOver.maps.append("\(old)=\(new)")
        bringOver.skipped.remove(new)
        bringOver.howChosen[old] = how
    }

    /// Brings the tasks over with this folder missing, keeping the path it had.
    public func skip(_ folder: FolderReview) async {
        bringOver.skipped.insert(folder.mapped)
        await replan()
    }

    /// Goes ahead without every folder that could not be found.
    public func skipAllMissing() async {
        for folder in bringOver.missing { bringOver.skipped.insert(folder.mapped) }
        await replan()
    }

    public func unskip(_ folder: FolderReview) async {
        bringOver.skipped.remove(folder.mapped)
        await replan()
    }

    private func replan() async {
        await busy("Checking the transfer file…") { [self] in try await review() }
    }

    /// Writes everything into ZCode. ZCode must not be running: it is asked to quit, and opened again afterwards.
    public func bringOver() async {
        guard bringOver.file != nil, bringOver.missing.isEmpty || bringOver.nothingToDo else { return }
        if bringOver.nothingToDo {
            // Nothing will be written, so ZCode stays open and nothing is run.
            bringOver.stage = .done
            return
        }
        guard let reopen = await setAsideZCode() else { return }
        let ok = await busy(nil) { [self] in
            let options = importOptions(apply: true)
            let root = platform.dataRoot
            let (tasks, projects, pointed, backup, applied) = try await background {
                let result = try runImport(options)
                let backup = result.backupDir.flatMap { dir in listBackups(Stores(dataRoot: root)).first { $0.dir == dir } }
                let counts = result.plan.counts
                return (counts.tasksImported, counts.projectsCreated + counts.projectsMerged, counts.tasksRepointed, backup, result.applied)
            }
            guard applied else {
                // The engine holds back, rather than writes half a plan, when a folder that was
                // there a moment ago is gone. Show the list as it is now.
                bringOver.stage = .reviewing
                try await review()
                problem = Problem("Nothing was brought over.", "A folder went missing since this file was checked. Look at the list, then try again.")
                return
            }
            bringOver.resultTasks = tasks
            bringOver.resultProjects = projects
            bringOver.resultPointed = pointed
            bringOver.importBackup = backup
            bringOver.nothingToDo = false
        }
        if reopen { bringOver.reopened = platform.openZCode() }
        guard ok else { return }
        bringOver.stage = .done
        await refreshBackups()
    }

    /// Puts ZCode back as it was right before an import.
    public func undo(_ backup: ImportBackup) async {
        guard let reopen = await setAsideZCode() else { return }
        let target = stores
        let ok = await busy(nil) { try await background { try restoreBackup(target, backup) } }
        if reopen { platform.openZCode() }
        guard ok else { return }
        await startAnotherFile()
        await refreshBackups()
        let when = backup.createdAt.formatted(date: .abbreviated, time: .shortened)
        bringOver.undoNote = "Undone. ZCode is back to how it was before the import at \(when)."
    }

    /// Asks ZCode to quit if it is running. nil when the person has to quit it by hand;
    /// otherwise, whether ZCode was open and so is to be opened again afterwards.
    private func setAsideZCode() async -> Bool? {
        let reopen = platform.isZCodeRunning()
        zcodeRunning = reopen
        guard reopen else { return false }
        await busy("Quitting ZCode…") { _ = await platform.quitZCode() }
        guard !platform.isZCodeRunning() else {
            problem = Problem("ZCode is still open.", "Quit ZCode yourself, then try again. Nothing has been changed.")
            return nil
        }
        zcodeRunning = false
        return true
    }
}

/// A model's work folder. Removed, with whatever is in it, when the last reference goes away.
private final class WorkFolder: @unchecked Sendable {
    let url: URL
    init(url: URL) { self.url = url }
    deinit { try? FileManager.default.removeItem(at: url) }
}

extension ImportStep {
    /// The same step, for someone who has never seen the word "schema".
    var text: String {
        switch self {
        case .verifying: return "Checking the transfer file…"
        case .planning: return "Working out what goes where…"
        case .backingUp: return "Making a safety copy of ZCode’s data…"
        case .writingSessions: return "Bringing over the conversations…"
        case .writingTasks: return "Bringing over the tasks…"
        case .finishing: return "Finishing up…"
        }
    }
}
