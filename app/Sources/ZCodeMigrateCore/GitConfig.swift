// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Foundation

public struct RepoFolder: Sendable, Equatable {
    public let path: String
    /// The `origin` remote, when the folder is a git repository that has one.
    public let remote: String?
}

/// `git remote get-url origin`, read from the repository's own config file instead of through git:
/// a Mac without the developer tools has no usable `git`, and the app asks this for every project.
/// Rewrites such as `url.<base>.insteadOf` are not applied.
public func gitOriginURL(at root: String) -> String? {
    let dotGit = join(root, ".git")
    var directory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &directory) else { return nil }

    var gitDir = dotGit
    if !directory.boolValue {
        // A submodule or a linked worktree keeps a "gitdir: <path>" pointer instead of the directory itself.
        guard let pointer = readText(dotGit), pointer.hasPrefix("gitdir: ") else { return nil }
        let target = pointer.dropFirst("gitdir: ".count).trimmingCharacters(in: .whitespacesAndNewlines)
        gitDir = target.hasPrefix("/") ? target : join(root, target)
    }
    // The config of every linked worktree lives in the repository's common directory.
    if let common = readText(join(gitDir, "commondir")) {
        let target = common.trimmingCharacters(in: .whitespacesAndNewlines)
        gitDir = target.hasPrefix("/") ? target : join(gitDir, target)
    }
    guard let config = readText(join(gitDir, "config")) else { return nil }
    return parseGitConfig(config)["remote.origin"]?["url"]
}

private func readText(_ path: String) -> String? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    return String(data: data, encoding: .utf8)
}

/// The keys of a git config file, as "<section>.<subsection-or-key>" → values.
/// Section names are case-insensitive, subsections (in quotes) keep their case.
func parseGitConfig(_ text: String) -> [String: [String: String]] {
    var result: [String: [String: String]] = [:]
    var section = ""
    for rawLine in text.components(separatedBy: .newlines) {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
        if line.hasPrefix("[") {
            let inner = line.dropFirst().prefix { $0 != "]" }.trimmingCharacters(in: .whitespaces)
            if let quote = inner.firstIndex(of: "\""), inner.hasSuffix("\""), quote < inner.index(before: inner.endIndex) {
                let name = inner[inner.startIndex..<quote].trimmingCharacters(in: .whitespaces).lowercased()
                let subsection = inner[inner.index(after: quote)..<inner.index(before: inner.endIndex)]
                section = "\(name).\( subsection.replacingOccurrences(of: "\\\"", with: "\""))"
            } else {
                section = inner.lowercased()
            }
            continue
        }
        guard let equals = line.firstIndex(of: "=") else { continue }
        let key = line[line.startIndex..<equals].trimmingCharacters(in: .whitespaces).lowercased()
        var value = String(line[line.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
        } else if let comment = value.range(of: " #") {
            value = String(value[value.startIndex..<comment.lowerBound])
        }
        result[section, default: [:]][key] = value
    }
    return result
}
