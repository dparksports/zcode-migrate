// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

// The acceptance scenarios of SPEC.md, run against the Swift engine. Scenario ids and
// titles match `test/e2e.mjs`; this file covers the command line (CLI01–CLI06).

import Foundation
import Testing
@testable import ZCodeMigrateCore
import TestWorld

private let world = World.shared

extension Acceptance.CommandLineScenarios {
    struct Output {
        let code: Int32
        let out: String
        let err: String
    }

    /// Runs the command-line entry point the way a user does. Never throws: the exit code is in the result.
    private func cli(_ arguments: [String]) -> Output {
        var out = ""
        var err = ""
        let code = CommandLineTool.main(arguments, out: { out += $0 }, err: { err += $0 })
        return Output(code: code, out: out, err: err)
    }

    private func cliImport(_ extra: [String] = [], archive: URL? = nil) throws -> Output {
        var arguments = ["import", "--archive", archive?.path ?? world.archive.outDir.path, "--zcode-home", world.newHome]
        for entry in try world.importOptions(archive: archive).map { arguments += ["--map", entry] }
        return cli(arguments + extra)
    }

    @Test("CLI00 the built executable runs and exits with the code the tool reports")
    func cli00() throws {
        let executable = packageRoot.appendingPathComponent(".build/debug/zcode-migrate")
        // The binary sits next to the test bundle only in a debug build; the logic itself is covered below either way.
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["frobnicate"]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let output = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 1)
        #expect(matches(output, "Unknown command \"frobnicate\""))
    }

    @Test("CLI01 --help and a bare invocation print usage and exit 0")
    func cli01() {
        for arguments in [["--help"], []] {
            let result = cli(arguments)
            #expect(result.code == 0, "\(result.err)")
            #expect(matches(result.out, "zcode-migrate export"))
            #expect(matches(result.out, "zcode-migrate import"))
        }
    }

    @Test("CLI02 export lists every project with its folders and task counts, and writes what the library writes")
    func cli02() throws {
        let library = try runExport(ExportOptions(zcodeHome: world.oldHome, out: URL(fileURLWithPath: join(world.root, "export-for-cli-comparison")), includeAutomations: true))
        let result = cli(["export", "--zcode-home", world.oldHome, "--out", join(world.root, "export-cli"), "--include-automations"])
        #expect(result.code == 0, "\(result.err)")
        #expect(matches(result.out, "alpha\\s+\\(2 folders, 3 tasks\\)"))
        #expect(matches(result.out, "beta\\s+\\(1 folder, 1 task\\)"))
        #expect(matches(result.out, "\\(not in any project\\)\\s+\\(3 tasks\\)"))
        // Every folder is listed.
        #expect(result.out.contains(world.oldPaths.alphaExtra))
        let written = try JSON.parse(try Data(contentsOf: URL(fileURLWithPath: join(world.root, "export-cli", "manifest.json"))))
        #expect(written["files"].object?.keys.sorted() == library.manifest["files"]?.object?.keys.sorted())
    }

    @Test("CLI03 import without --apply prints the plan, exits 0 and writes nothing")
    func cli03() throws {
        try world.freshTarget()
        let before = try [dump(world.newStores.tasksIndex), dump(world.newStores.cliDb)]
        let result = try cliImport(["--json"])
        let plan = try JSON.parse(result.out)
        #expect(plan["applied"] == false)
        #expect(plan["counts"]["tasksImported"].int == 6)
        #expect(try [dump(world.newStores.tasksIndex), dump(world.newStores.cliDb)] == before)
    }

    @Test("CLI04 the plan shows every project and where its folder goes")
    func cli04() throws {
        try world.freshTarget()
        let result = try cliImport()
        #expect(result.code == 0, "\(result.err)")
        #expect(matches(result.out, "plan only, nothing was written"))
        #expect(matches(result.out, "same git remote"))
        #expect(matches(result.out, "merge\\s+alpha"))
        #expect(matches(result.out, "create\\s+beta"))
        // A project's folder is printed as a path.
        #expect(result.out.contains(world.newPaths.alpha))
        #expect(!result.out.contains("[object Object]"))
    }

    @Test("CLI05 import --apply reports what it imported; a repeat reports nothing to write")
    func cli05() throws {
        try world.freshTarget()
        let first = try cliImport(["--apply", "--allow-running"])
        #expect(first.code == 0, "\(first.err)")
        #expect(matches(first.out, "Done\\. 6 task\\(s\\) imported"))
        let again = try cliImport(["--apply", "--allow-running"])
        #expect(again.code == 0, "\(again.err)")
        #expect(matches(again.out, "Nothing to write"))
    }

    @Test("CLI06 a blocked plan, a damaged export and an unknown option exit 1")
    func cli06() throws {
        try world.freshTarget(beta2: false)
        let blocked = try cliImport(["--apply", "--allow-running"])
        #expect(blocked.code == 1)
        #expect(matches(blocked.out, "blocked, nothing was written"))

        let tampered = join(world.root, "export-tampered")
        try copyTree(world.archive.outDir.path, tampered)
        let tasksPath = join(tampered, "tasks.json")
        let text = try String(contentsOfFile: tasksPath, encoding: .utf8)
        try (text + " ").write(toFile: tasksPath, atomically: true, encoding: .utf8)
        let damaged = try cliImport([], archive: URL(fileURLWithPath: tampered))
        #expect(damaged.code == 1)
        #expect(matches(damaged.err, "does not match its manifest hash"))

        let unknown = cli(["frobnicate"])
        #expect(unknown.code == 1)
        #expect(matches(unknown.err, "Unknown command \"frobnicate\""))
    }
}
