// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

// What ZCode Transfer needs of the engine beyond the command line's own scenarios: one transfer
// file standing for a whole export (IMP21, IMP21b, CLI07), Windows paths (IMP02c), and where
// ZCode keeps its data (APP03). Scenario ids and titles match `test/app-scenarios.mjs`.

import Foundation
import Testing
@testable import ZCodeMigrateCore
import TestWorld

private let world = World.shared

extension Acceptance.TransferFileScenarios {
    /// Puts the old computer's project folders back, for a scenario that exports from it again.
    private func restoreOldComputer() throws {
        for directory in world.oldPaths.all {
            try? FileManager.default.removeItem(atPath: directory)
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }
        try initGitRepo(world.oldPaths.alpha, ALPHA_REMOTE)
    }

    private func mapping(_ from: String, _ to: String) -> PathMapper.Entry {
        PathMapper.Entry(from: from, to: to, reason: nil)
    }

    private func taskIDs() throws -> Set<String> {
        Set(try rows(world.newStores.tasksIndex, "tasks", "WHERE 1=1").compactMap { $0["task_id"]?.string })
    }

    @Test("IMP02c Windows paths match as Windows treats them: either slash, any letter case; the rest takes the target's slash")
    func imp02c() {
        let windows = PathMapper([mapping(#"C:\Users\anna"#, #"C:\Users\anna2"#)])
        #expect(windows.map(#"C:\Users\anna\Projects\shop-api"#) == #"C:\Users\anna2\Projects\shop-api"#)
        #expect(windows.map(#"c:\users\ANNA\Projects\shop-api"#) == #"C:\Users\anna2\Projects\shop-api"#)
        #expect(windows.map("C:/Users/anna/Projects/shop-api") == #"C:\Users\anna2\Projects\shop-api"#)
        #expect(windows.map(#"C:\Users\annex\x"#) == #"C:\Users\annex\x"#)
        #expect(windows.rule(for: #"c:\users\anna\Projects"#)?.to == #"C:\Users\anna2"#)
        // From one system to another, and back.
        #expect(PathMapper([mapping("/Users/anna/Projects", #"D:\anna2"#)]).map("/Users/anna/Projects/shop-api") == #"D:\anna2\shop-api"#)
        #expect(PathMapper([mapping(#"C:\Users\anna"#, "/home/anna2")]).map(#"C:\Users\anna\Projects\shop-api"#) == "/home/anna2/Projects/shop-api")
        // A drive, or a share, as the folder that moved.
        #expect(PathMapper([mapping(#"C:\"#, #"D:\"#)]).map(#"C:\x\y"#) == #"D:\x\y"#)
        #expect(PathMapper([mapping(#"\\old\share\work"#, #"\\new\share\work"#)]).map(#"\\old\share\work\p"#) == #"\\new\share\work\p"#)
        // A Windows path and a POSIX one are never taken for each other.
        #expect(PathMapper([mapping("/Users/anna", "/x")]).map(#"C:\Users\anna"#) == #"C:\Users\anna"#)
        #expect(windows.map("/Users/anna/Projects") == "/Users/anna/Projects")
        #expect(isWindowsPath(#"C:\x"#) && isWindowsPath(#"\\server\share\x"#) && !isWindowsPath("/Users/x"))
    }

    @Test("APP03 the data root is where ZCode itself keeps it: ~/.zcode, or under ZCODE_DATA_BASE_DIR")
    func app03() {
        #expect(defaultDataRoot(["ZCODE_DATA_BASE_DIR": " /somewhere/else "]) == "/somewhere/else/.zcode")
        #expect(defaultDataRoot(["ZCODE_DATA_BASE_DIR": ""]) == join(NSHomeDirectory(), ".zcode"))
        #expect(defaultDataRoot([:]) == join(NSHomeDirectory(), ".zcode"))
        // Local time, as the calendar of whoever runs this.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let christmas = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 12))!
        #expect(TransferFile.suggestedFileName(date: christmas) == "ZCode Transfer 2026-12-25.zcodetransfer")
    }

    @Test("IMP21 one transfer file carries the export, and imports exactly as the folder does")
    func imp21() throws {
        // Taken while the old computer's folders are where they were, as a person would.
        try restoreOldComputer()
        let file = URL(fileURLWithPath: join(world.root, "ZCode Transfer 2026-12-25.zcodetransfer"))
        try? FileManager.default.removeItem(at: file)
        let saved = try runExport(ExportOptions(zcodeHome: world.oldHome, out: file, includeAutomations: true))
        #expect(saved.outDir == file)
        #expect(isFile(file.path))
        #expect(try openArchive(at: file).listFiles() == world.openArchive().listFiles())
        #expect(try openArchive(at: file).readJson("tasks.json")["tasks"].array?.count == 7)
        rejects("Output file exists") { _ = try runExport(ExportOptions(zcodeHome: world.oldHome, out: file, includeAutomations: true)) }
        rejects("Output file exists") { _ = try runExport(ExportOptions(zcodeHome: world.oldHome, out: file)) }

        try world.freshTarget()
        let fromFile = try runImport(try world.importOptions(archive: file, apply: true))
        #expect(fromFile.applied)
        #expect(fromFile.plan.counts.tasksImported == 6)
        #expect(fromFile.archive.name == file.path)
        let imported = try taskIDs()
        try world.freshTarget()
        try runImport(try world.importOptions(apply: true))
        #expect(try taskIDs() == imported)

        // Damaged, or not a transfer file at all: refused in words.
        let broken = URL(fileURLWithPath: join(world.root, "broken.zcodetransfer"))
        try Data("not a transfer file".utf8).write(to: broken)
        rejects("is not a transfer file") { _ = try openArchive(at: broken) }

        let doctored = join(world.root, "doctored")
        try? FileManager.default.removeItem(atPath: doctored)
        try copyTree(world.archive.outDir.path, doctored)
        let tasksJSON = URL(fileURLWithPath: join(doctored, "tasks.json"))
        var text = String(decoding: try Data(contentsOf: tasksJSON), as: UTF8.self)
        try Data((text + " ").utf8).write(to: tasksJSON)
        let tampered = URL(fileURLWithPath: join(world.root, "tampered.zcodetransfer"))
        try? FileManager.default.removeItem(at: tampered)
        try TransferFile.write(directory: URL(fileURLWithPath: doctored), to: tampered)
        rejects("does not match its manifest hash") { _ = try openArchive(at: tampered) }

        // Read back what was written: a transfer file is a zip with one folder at the top.
        #expect(try TransferFile.open(file).listFiles().prefix(2) == ["automations.json", "manifest.json"])
    }

    @Test("IMP21b a transfer file packed by another zip tool is read too, folder entries and all")
    func imp21b() throws {
        // `zip` is on every Mac; elsewhere this tool's own writer is what is read.
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/zip") else { return }
        let packed = join(world.root, "packed")
        try? FileManager.default.removeItem(atPath: packed)
        try FileManager.default.createDirectory(atPath: packed, withIntermediateDirectories: true)
        try copyTree(world.archive.outDir.path, join(packed, "export"))
        let file = join(world.root, "by-zip.zip")
        try? FileManager.default.removeItem(atPath: file)
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q", "-r", file, "export"]
        zip.currentDirectoryURL = URL(fileURLWithPath: packed)
        zip.standardOutput = FileHandle.nullDevice
        zip.standardError = FileHandle.nullDevice
        try zip.run()
        zip.waitUntilExit()
        #expect(zip.terminationStatus == 0)

        // The folders the zip lists on their own are not "files nobody listed".
        #expect(try openArchive(at: URL(fileURLWithPath: file)).warnings.isEmpty)
        try world.freshTarget()
        #expect(try runImport(try world.importOptions(archive: URL(fileURLWithPath: file))).plan.counts.tasksImported == 6)
    }

    @Test("CLI07 the command line writes one transfer file, and reads it back")
    func cli07() throws {
        try restoreOldComputer()
        let file = join(world.root, "cli", "ZCode Transfer 2026-12-25.zcodetransfer")
        try? FileManager.default.removeItem(atPath: file)
        var out = ""
        var err = ""
        let saved = CommandLineTool.main(
            ["export", "--zcode-home", world.oldHome, "--out", file, "--include-automations"],
            out: { out += $0 }, err: { err += $0 }
        )
        #expect(saved == 0, "\(err)")
        #expect(matches(out, "Export written to .*\\.zcodetransfer"))
        #expect(matches(out, "Next: move the file to the new computer"))
        #expect(matches(out, "missing on this computer") == false)

        try world.freshTarget()
        out = ""
        var arguments = ["import", "--archive", file, "--zcode-home", world.newHome, "--json"]
        for entry in try world.importOptions(archive: URL(fileURLWithPath: file)).map { arguments += ["--map", entry] }
        let plan = CommandLineTool.main(arguments, out: { out += $0 }, err: { err += $0 })
        #expect(plan == 0, "\(err)")
        let report = try JSON.parse(Data(out.utf8))
        #expect(report["counts"].value("tasksImported").int == 6)
    }
}
