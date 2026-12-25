// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Foundation

public let FORMAT = "zcode-export"
public let FORMAT_VERSION: Int64 = 1

/// Files an export may legitimately gain in transit (Finder, zip tooling).
private let TRANSIT_NOISE: Set<String> = [".DS_Store", "__MACOSX"]

/// Where the files of an export are read from: a folder, or a single transfer file.
public protocol ArchiveSource {
    /// Every file, as paths relative to the export root, in sorted order.
    func listFiles() throws -> [String]
    func readFile(_ relPath: String) throws -> Data
}

/// An export that is a folder on disk, as the command-line tool writes it.
public struct DirectorySource: ArchiveSource {
    public let root: URL

    public init(root: URL) { self.root = root }

    public func listFiles() throws -> [String] {
        try walkFiles(root.standardizedFileURL.path)
    }

    public func readFile(_ relPath: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: join(root.path, relPath)))
    }
}

public struct Archive {
    /// A description of where the export was read from, for reports.
    public let name: String
    public let manifest: JSONObject
    public let warnings: [String]
    let source: ArchiveSource
    let listed: [String]

    public var createdAt: String? { manifest["createdAt"]?.string }
    public var appVersion: String? { manifest["appVersion"]?.string }
    public var dataRoot: String? { manifest["dataRoot"]?.string }

    /// Every listed file below `prefix`, as paths relative to the export root.
    public func listFiles(_ prefix: String = "") -> [String] {
        listed.filter { $0.hasPrefix(prefix) }
    }

    public func readJson(_ relPath: String) throws -> JSONValue {
        try JSON.parse(try source.readFile(relPath))
    }

    public func readBytes(_ relPath: String) throws -> Data {
        try source.readFile(relPath)
    }
}

/// Opens an export and verifies it before anything is read from it: format, version, and the
/// size and sha256 of every file listed in the manifest.
public func openArchive(_ source: ArchiveSource, name: String) throws -> Archive {
    let rawManifest: Data
    do {
        rawManifest = try source.readFile("manifest.json")
    } catch {
        throw UserError("Not a ZCode export: no readable manifest.json in \(name).")
    }
    guard let parsed = try? JSON.parse(rawManifest), let manifest = parsed.object, manifest["format"]?.string == FORMAT else {
        throw UserError("Not a ZCode export: manifest format is not \"\(FORMAT)\" in \(name).")
    }
    let version = manifest["formatVersion"]?.int
    guard let version, version >= 1, version <= FORMAT_VERSION else {
        throw UserError("Unsupported export formatVersion in \(name) (this tool reads up to \(FORMAT_VERSION)).")
    }

    let listed = manifest["files"]?.object ?? [:]
    for (relPath, expected) in listed.pairs {
        try assertSafeRelative(relPath)
        let bytes: Data
        do {
            bytes = try source.readFile(relPath)
        } catch {
            throw UserError("Export is incomplete: a file listed in the manifest is missing (\(relPath)).")
        }
        guard let expected = expected.object, bytes.count == Int(expected["bytes"]?.int ?? -1),
              expected["sha256"]?.string == sha256Hex(bytes) else {
            throw UserError("Export file does not match its manifest hash (\(relPath)).", detail: "The export was modified or damaged in transit. Export again and do not edit files inside the export.")
        }
    }

    var warnings: [String] = []
    let present = try source.listFiles()
    for relPath in present where relPath != "manifest.json" && listed[relPath] == nil {
        let isTransitNoise = relPath.split(separator: "/").contains { TRANSIT_NOISE.contains(String($0)) }
        if !isTransitNoise { warnings.append("File not listed in the manifest was ignored: \(relPath)") }
    }
    return Archive(name: name, manifest: manifest, warnings: warnings, source: source, listed: listed.keys.sorted())
}

/// Opens an export from a folder or, through `TransferFile`, from a single file.
public func openArchive(at url: URL) throws -> Archive {
    var directory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) else {
        throw UserError("No export found at \(url.path).")
    }
    if directory.boolValue { return try openArchive(DirectorySource(root: url), name: url.path) }
    return try openArchive(TransferFile.open(url), name: url.path)
}

func assertSafeRelative(_ relPath: String) throws {
    let segments = relPath.split(separator: "/", omittingEmptySubsequences: false)
    guard !relPath.isEmpty, !relPath.contains("\\"), !relPath.contains("\0"),
          segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
        throw UserError("Unsafe file path in export manifest: \(relPath)")
    }
}

public func assertTaskID(_ taskID: JSONValue?, _ where_: String) throws -> String {
    guard let taskID = taskID?.string, isValidTaskID(taskID) else {
        throw UserError("Invalid task id in \(where_): \(taskID.map { "\( $0 )" } ?? "none").", detail: "Task ids may only contain letters, digits, '_' and '-'.")
    }
    return taskID
}

/// Writes an export folder and its manifest, hashing every file on the way out.
public final class ArchiveWriter {
    public let root: URL
    public private(set) var files = JSONObject()

    public init(root: URL) { self.root = root }

    public func writeJson(_ relPath: String, _ value: JSONValue, compact: Bool = false) throws {
        let text = JSON.stringify(value, pretty: !compact)
        try writeBytes(relPath, Data((compact ? text : text + "\n").utf8))
    }

    public func writeBytes(_ relPath: String, _ bytes: Data) throws {
        let url = URL(fileURLWithPath: join(root.path, relPath))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
        record(relPath, bytes)
    }

    public func copy(_ relPath: String, from source: URL) throws {
        let url = URL(fileURLWithPath: join(root.path, relPath))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        try FileManager.default.copyItem(at: source, to: url)
        record(relPath, try Data(contentsOf: url))
    }

    private func record(_ relPath: String, _ bytes: Data) {
        files[relPath] = .object(["sha256": .string(sha256Hex(bytes)), "bytes": .int(Int64(bytes.count))])
    }

    /// Adds the fields to the file list and writes `manifest.json`.
    public func finish(_ fields: JSONObject) throws -> JSONObject {
        var manifest = JSONObject()
        manifest["format"] = .string(FORMAT)
        manifest["formatVersion"] = .int(FORMAT_VERSION)
        for (key, value) in fields.pairs { manifest[key] = value }
        manifest["files"] = .object(files)
        let text = JSON.stringify(.object(manifest), pretty: true) + "\n"
        try Data(text.utf8).write(to: URL(fileURLWithPath: join(root.path, "manifest.json")))
        return manifest
    }
}
