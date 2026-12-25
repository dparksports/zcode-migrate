// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Foundation
import Testing
@testable import ZCodeMigrateCore

@Suite("Finding project folders on a new Mac")
struct ProjectLocatorTests {
    private func makeRepo(_ path: String, remote: String?) throws {
        try FileManager.default.createDirectory(atPath: join(path, ".git"), withIntermediateDirectories: true)
        if let remote {
            try "[remote \"origin\"]\n\turl = \(remote)\n".write(toFile: join(path, ".git", "config"), atomically: true, encoding: .utf8)
        }
    }

    private func base(_ name: String) throws -> String {
        let root = join(NSTemporaryDirectory(), "zcode-locate-\(UUID().uuidString.prefix(6))", name)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }

    @Test("folders are matched by git remote, then by a unique name; ambiguity is left alone")
    func locating() throws {
        let root = try base("mixed")
        defer { try? FileManager.default.removeItem(atPath: (root as NSString).deletingLastPathComponent) }
        // The old Mac kept three folders side by side; here they have moved and two were renamed.
        try makeRepo(join(root, "work", "alpha"), remote: "git@example.com:anna/alpha.git")
        try makeRepo(join(root, "work", "renamed-beta"), remote: "git@example.com:anna/beta.git")
        try FileManager.default.createDirectory(atPath: join(root, "documents", "notes"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: join(root, "work", "node_modules", "notes"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: join(root, "work", ".hidden", "notes"), withIntermediateDirectories: true)
        // Two plain folders share this name: there is no way to tell which one is meant.
        try FileManager.default.createDirectory(atPath: join(root, "a", "scratch"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: join(root, "b", "scratch"), withIntermediateDirectories: true)

        let wanted = [
            WantedFolder(path: "/Users/anna/alpha", remote: "git@example.com:anna/alpha.git"),
            WantedFolder(path: "/Users/anna/Projects/beta", remote: "git@example.com:anna/beta.git"),
            WantedFolder(path: "/Users/anna/notes", remote: nil),
            WantedFolder(path: "/Users/anna/scratch", remote: nil),
            WantedFolder(path: "/Users/anna/gone", remote: nil),
        ]
        let found = try ProjectLocator.locate(wanted, under: root)
        #expect(found.matches["/Users/anna/alpha"]?.folder == join(root, "work", "alpha"))
        #expect(found.matches["/Users/anna/alpha"]?.how == .sameRemote)
        // A different folder name does not matter when the remote is the same.
        #expect(found.matches["/Users/anna/Projects/beta"]?.folder == join(root, "work", "renamed-beta"))
        #expect(found.matches["/Users/anna/Projects/beta"]?.how == .sameRemote)
        #expect(found.matches["/Users/anna/notes"]?.folder == join(root, "documents", "notes"))
        #expect(found.matches["/Users/anna/notes"]?.how == .sameName)
        #expect(found.matches["/Users/anna/scratch"] == nil, "two folders of that name")
        #expect(found.matches["/Users/anna/gone"] == nil)
        #expect(found.foldersSearched > 5)
    }

    @Test("one local folder is never used for two exported folders, and the search has bounds")
    func bounds() throws {
        let root = try base("bounds")
        defer { try? FileManager.default.removeItem(atPath: (root as NSString).deletingLastPathComponent) }
        try makeRepo(join(root, "deep", "deeper", "deepest", "repo"), remote: "git@example.com:anna/one.git")
        let both = [
            WantedFolder(path: "/old/one", remote: "git@example.com:anna/one.git"),
            WantedFolder(path: "/old/two", remote: "git@example.com:anna/one.git"),
        ]
        #expect(try ProjectLocator.locate(both, under: root, maxDepth: 1).matches.isEmpty)
        let found = try ProjectLocator.locate(both, under: root, maxDepth: 4)
        #expect(found.matches.count == 1)
        #expect(throws: UserError.self) { try ProjectLocator.locate(both, under: join(root, "missing")) }
    }
}
