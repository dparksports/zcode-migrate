// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Foundation
import Testing
@testable import ZCodeMigrateCore

@Suite("Reading a repository's git remote")
struct GitRemoteTests {
    @Test("a repository with an origin reports its URL")
    func originURL() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-git-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: join(root, "repo", ".git"), withIntermediateDirectories: true)
        try "[core]\n\tbare = false\n[remote \"origin\"]\n\turl = git@example.com:anna/alpha.git\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n"
            .write(toFile: join(root, "repo", ".git", "config"), atomically: true, encoding: .utf8)
        #expect(gitOriginURL(at: join(root, "repo")) == "git@example.com:anna/alpha.git")
        #expect(gitOriginURL(at: join(root, "missing")) == nil)
    }

    @Test("the config file is parsed the way git reads it")
    func parsing() {
        let config = """
        [core]
        \trepositoryformatversion = 0
        [remote "origin"]
        \turl = https://github.com/dparksports/zcode-migrate.git
        [remote "Up Stream"]
        \tURL = "ssh://git@host/repo"
        [branch "main"]
        \tremote = origin
        """
        let parsed = parseGitConfig(config)
        #expect(parsed["core"]?["repositoryformatversion"] == "0")
        #expect(parsed["remote.origin"]?["url"] == "https://github.com/dparksports/zcode-migrate.git")
        // The section is not case-sensitive, the quoted name is, and values lose their quotes.
        #expect(parsed["remote.Up Stream"]?["url"] == "ssh://git@host/repo")
        #expect(parsed["branch.main"]?["remote"] == "origin")
    }
}
