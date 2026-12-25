// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import CryptoKit
import Foundation

/// Where a ZCode data root keeps its databases. Both keep these relative paths when the
/// data directory is relocated from within the app.
public struct Stores: Sendable {
    public let dataRoot: String

    public var tasksIndex: String { join(dataRoot, "v2", "tasks-index.sqlite") }
    public var cliDb: String { join(dataRoot, "cli", "db", "db.sqlite") }
    public var sessionsDir: String { join(dataRoot, "v2", "sessions") }

    public init(dataRoot: String) { self.dataRoot = dataRoot }
}

/// `join()` from Node's path module, for absolute paths.
public func join(_ parts: String...) -> String {
    var pieces: [String] = []
    for part in parts {
        for piece in part.split(separator: "/", omittingEmptySubsequences: true) {
            switch piece {
            case ".": continue
            case "..": if !pieces.isEmpty { pieces.removeLast() }
            default: pieces.append(String(piece))
            }
        }
    }
    return "/" + pieces.joined(separator: "/")
}

/// `resolve()` from Node's path module, with `~` expanded: absolute, normalized, symlinks left alone.
public func resolvePath(_ path: String) -> String {
    let expanded = expandHome(path)
    return expanded.hasPrefix("/") ? join(expanded) : join(FileManager.default.currentDirectoryPath, expanded)
}

public func expandHome(_ path: String) -> String {
    if path == "~" { return NSHomeDirectory() }
    if path.hasPrefix("~/") || path.hasPrefix("~\\") { return join(NSHomeDirectory(), String(path.dropFirst(2))) }
    return path
}

/// A path the way Windows writes it: a drive letter, or a network share (`\\server\share`).
public func isWindowsPath(_ path: String) -> Bool {
    path.range(of: #"^(?:[A-Za-z]:|\\\\)"#, options: .regularExpression) != nil
}

/// Where ZCode keeps its data unless it was moved: `~/.zcode`, or `.zcode` under `ZCODE_DATA_BASE_DIR`.
public func defaultDataRoot(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
    if let base = environment["ZCODE_DATA_BASE_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty {
        return join(expandHome(base), ".zcode")
    }
    return join(NSHomeDirectory(), ".zcode")
}

public func isFile(_ path: String) -> Bool {
    var directory: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && !directory.boolValue
}

public func isDirectory(_ path: String) -> Bool {
    var directory: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
}

public func nonEmpty(_ value: JSONValue) -> String? {
    if case .string(let text) = value, !text.trimmingCharacters(in: .whitespaces).isEmpty { return text }
    return nil
}

// Re-implementations of the path-derived identifiers ZCode computes. Each names its source of
// truth in the ZCode repository; they must stay byte-for-byte equivalent, because the desktop
// index and the CLI session store are joined on these values.

/// `resolveWorkspaceKey` — packages/shared/src/task-realtime-core.ts
public func workspaceKey(_ workspacePath: String, _ workspaceIdentity: String?) -> String {
    if let identity = workspaceIdentity?.trimmingCharacters(in: .whitespaces), !identity.isEmpty { return identity }
    return workspacePath
}

/// `getWorkspaceHash` — packages/services/src/paths.ts (sha256 prefix, 12 hex digits)
public func workspaceHash(_ workspacePath: String, _ workspaceIdentity: String?) -> String {
    sha256Hex(Data(workspaceKey(workspacePath, workspaceIdentity).utf8)).prefix(12).description
}

public func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// `slugify` + `projectIdFromDirectory` — apps/zcode-cli/packages/core/src/runtime/helpers/project.ts
public func projectIdFromDirectory(_ directory: String) -> String {
    let lowered = directory.lowercased()
    var slug = lowered.replacingOccurrences(of: "[^a-z0-9._-]+", with: "-", options: .regularExpression)
    // Trim leading and trailing dashes, the equivalent of /^-+|-+$/g.
    while slug.hasPrefix("-") { slug.removeFirst() }
    while slug.hasSuffix("-") { slug.removeLast() }
    if slug.isEmpty { slug = "session" }
    let cut = slug.prefix(80)
    return "proj_\(cut.isEmpty ? "default" : cut)"
}

/// A stable sort: equal elements keep their relative order, as Array.prototype.sort guarantees.
public func stableSort<T>(_ items: [T], by areInIncreasingOrder: (T, T) -> Bool) -> [T] {
    Array(items.enumerated().sorted { lhs, rhs in
        areInIncreasingOrder(lhs.element, rhs.element) || (lhs.offset < rhs.offset && !areInIncreasingOrder(rhs.element, lhs.element))
    }.map(\.element))
}

/// Orders row values the way SQL does: null first, then numbers, then text.
public func compareValues(_ lhs: JSONValue, _ rhs: JSONValue) -> Int {
    switch (lhs, rhs) {
    case (.null, .null): return 0
    case (.null, _): return -1
    case (_, .null): return 1
    default: break
    }
    if let left = lhs.double, let right = rhs.double {
        return left == right ? 0 : left < right ? -1 : 1
    }
    if case .string(let left) = lhs, case .string(let right) = rhs {
        return left == right ? 0 : left.utf8.lexicographicallyPrecedes(right.utf8) ? -1 : 1
    }
    // A number beside a text: numbers sort first.
    return lhs.double != nil ? -1 : 1
}

/// Longest-prefix path mapper. A mapping matches only on a segment boundary, so `/a/b` never
/// rewrites `/a/bc`. Mappings are applied once: a target that itself starts with another
/// source is not rewritten again.
///
/// Windows paths (`C:\Users\…`, `\\server\share\…`) are matched the way Windows treats
/// them: either slash is a separator, and letter case does not matter. What comes after the
/// mapping keeps its own letter case and takes the slash of the folder it is mapped to, so that
/// the result is the string ZCode itself writes on the target, whatever system the export came
/// from. ZCode hashes this string as it is, so two spellings of one folder would be two
/// workspaces to it.
public struct PathMapper: Sendable {
    public struct Entry: Sendable, Equatable {
        public let from: String
        public let to: String
        public let reason: String?

        public init(from: String, to: String, reason: String?) {
            self.from = from
            self.to = to
            self.reason = reason
        }
    }

    /// An entry as it is matched: its source folded the way its system folds paths.
    private struct Rule {
        let entry: Entry
        let windows: Bool
        let key: String
        /// The slash the target is written with, wherever the export came from.
        let separator: Character

        init(_ entry: Entry) {
            self.entry = entry
            windows = isWindowsPath(entry.from)
            let slashed = windows ? entry.from.replacingOccurrences(of: "\\", with: "/") : entry.from
            key = windows ? slashed.lowercased() : slashed
            separator = isWindowsPath(entry.to) && !entry.to.contains("/") ? "\\" : "/"
        }

        /// The part of `path` after the source, with `/` for every slash, or nil when the rule does not apply.
        func rest(after path: String) -> String? {
            guard isWindowsPath(path) == windows else { return nil }
            let slashed = windows ? path.replacingOccurrences(of: "\\", with: "/") : path
            let folded = windows ? slashed.lowercased() : slashed
            if folded == key { return "" }
            guard folded.hasPrefix(key + "/") else { return nil }
            // The rest keeps the letter case it was stored with. Folding case can change a string's
            // length, for a few characters; only then is the folded rest used.
            let source = slashed.utf16.count == folded.utf16.count ? slashed : folded
            return String(decoding: source.utf16.dropFirst(key.utf16.count), as: UTF16.self)
        }
    }

    private let rules: [Rule]

    public init(_ entries: [Entry]) {
        rules = stableSort(
            entries
                .filter { !$0.from.isEmpty }
                .map { Entry(from: stripTrailingSeparators($0.from), to: stripTrailingSeparators($0.to), reason: $0.reason) },
            by: { $0.from.utf16.count > $1.from.utf16.count }
        ).map(Rule.init)
    }

    public func map(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return path }
        for rule in rules {
            guard let rest = rule.rest(after: path) else { continue }
            return rule.entry.to + (rule.separator == "\\" ? rest.replacingOccurrences(of: "/", with: "\\") : rest)
        }
        return path
    }

    /// The mapping that applies to `path`, or nil when the path is left unchanged.
    public func rule(for path: String) -> Entry? {
        guard !path.isEmpty else { return nil }
        return rules.first { $0.rest(after: path) != nil }?.entry
    }
}

private func stripTrailingSeparators(_ path: String) -> String {
    guard path.utf16.count > 1 else { return path }
    var end = path.endIndex
    while end > path.startIndex, path[path.index(before: end)] == "/" || path[path.index(before: end)] == "\\" {
        end = path.index(before: end)
    }
    return String(path[path.startIndex..<end])
}
