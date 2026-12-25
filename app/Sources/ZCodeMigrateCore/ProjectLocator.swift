// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Foundation

/// A folder an export names, to be found again on another Mac.
public struct WantedFolder: Sendable, Hashable {
    /// The folder as it was on the old Mac.
    public let path: String
    /// Its `origin` remote, when it was a git repository that had one.
    public let remote: String?
    public init(path: String, remote: String?) {
        self.path = path
        self.remote = remote
    }
}

/// How a folder was recognised.
public enum FolderMatch: Sendable, Equatable {
    /// The one repository under the folder that has the same git remote.
    case sameRemote
    /// The only folder of that name under the folder the user chose.
    case sameName
}

public struct FolderSearch: Sendable {
    /// The path in the export → where the folder is on this Mac, and how it was recognised.
    public let matches: [String: (folder: String, how: FolderMatch)]
    /// How many folders were looked at, for "searched 1,204 folders".
    public let foldersSearched: Int
}

/// Finds where an old Mac's project folders are on this Mac, so that nobody has to type a path.
///
/// The user points at a folder that holds their work (their home folder, say, or "Projects").
/// Every repository below it is read, and each exported folder is matched to one of them: first
/// by git remote, which is precise, and then by folder name, which is only accepted when exactly
/// one folder of that name is in range. Anything ambiguous is left for the user to choose.
public enum ProjectLocator {
    /// Folders that hold dependencies or build output, never somebody's project.
    static let skipped: Set<String> = [
        "node_modules", "Pods", "DerivedData", "Library", "__pycache__", "site-packages", "venv",
        "Applications", "Pictures", "Music", "Movies",
    ]
    static let folderLimit = 50_000
    static let timeLimit: TimeInterval = 8

    public static func locate(_ wanted: [WantedFolder], under root: String, maxDepth: Int = 5) throws -> FolderSearch {
        guard isDirectory(root) else { throw UserError("\(root) is not a folder.") }
        let start = Date()
        var reposByRemote: [String: [String]] = [:]
        var foldersByName: [String: [String]] = [:]
        var remoteOf: [String: String] = [:]
        var searched = 0
        var frontier = [join(root)]
        for _ in 0...max(0, maxDepth) {
            var next: [String] = []
            for directory in frontier {
                searched += 1
                if searched > folderLimit || Date().timeIntervalSince(start) > timeLimit { break }
                let remote = gitOriginURL(at: directory)
                if let remote {
                    reposByRemote[remote, default: []].append(directory)
                    remoteOf[directory] = remote
                }
                foldersByName[(directory as NSString).lastPathComponent, default: []].append(directory)
                for name in (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [] {
                    // Hidden folders hold git's own data, caches and editor settings, not projects.
                    guard !name.hasPrefix("."), !skipped.contains(name) else { continue }
                    let child = join(directory, name)
                    if isDirectory(child) { next.append(child) }
                }
            }
            frontier = next
            if frontier.isEmpty || Date().timeIntervalSince(start) > timeLimit { break }
        }

        var matches: [String: (folder: String, how: FolderMatch)] = [:]
        var taken = Set<String>()
        let unique = Array(Set(wanted)).sorted { $0.path < $1.path }
        func unmatched() -> [WantedFolder] { unique.filter { matches[$0.path] == nil } }

        for folder in unmatched() {
            guard let remote = folder.remote else { continue }
            let candidates = (reposByRemote[remote] ?? []).filter { !taken.contains($0) }
            if candidates.count == 1 {
                matches[folder.path] = (candidates[0], .sameRemote)
                taken.insert(candidates[0])
            }
        }
        let namesWanted = Dictionary(grouping: unique, by: { ($0.path as NSString).lastPathComponent })
        for folder in unmatched() {
            let name = (folder.path as NSString).lastPathComponent
            // A name that two exported folders share cannot tell them apart.
            guard namesWanted[name]?.count == 1 else { continue }
            let candidates = (foldersByName[name] ?? []).filter { !taken.contains($0) }
            // Several folders of that name: one repository among plain folders is still a good answer.
            let repositories = candidates.filter { remoteOf[$0] != nil }
            let pick = candidates.count == 1 ? candidates.first : repositories.count == 1 ? repositories.first : nil
            if let pick {
                matches[folder.path] = (pick, .sameName)
                taken.insert(pick)
            }
        }
        return FolderSearch(matches: matches, foldersSearched: searched)
    }
}
