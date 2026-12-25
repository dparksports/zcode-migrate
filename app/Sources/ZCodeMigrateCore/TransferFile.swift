// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Compression
import Foundation

/// A whole export as one file, so that a non-technical user has exactly one thing to move.
///
/// It is an ordinary zip archive with a top-level folder, read and written here without
/// extracting anything to disk: every entry is unpacked into memory, and only entries the
/// manifest lists are ever looked at. A file that is not a zip, or that names a path outside
/// the archive, is refused.
public enum TransferFile {
    public static let fileExtension = "zcodetransfer"

    public static func suggestedFileName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return "ZCode Transfer \(formatter.string(from: date)).\(fileExtension)"
    }

    public static func write(directory: URL, to file: URL) throws {
        let root = directory.standardizedFileURL.path
        let folder = file.deletingPathExtension().lastPathComponent
        let names = try walkFiles(root)
        guard !names.isEmpty else { throw UserError("The export folder \(directory.path) is empty.") }

        var out = ZipWriter()
        for name in names {
            let url = URL(fileURLWithPath: join(root, name))
            let modified = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? Date(timeIntervalSince1970: 0)
            try out.add(name: "\(folder)/\(name)", bytes: Data(contentsOf: url), date: modified)
        }
        try out.finish().write(to: file, options: .atomic)
    }

    public static func open(_ file: URL) throws -> ZipSource {
        try ZipSource(data: try Data(contentsOf: file), name: file.path)
    }
}

/// The entries of a zip file, addressed by their path inside the archive.
public final class ZipSource: ArchiveSource {
    private struct Entry {
        let method: UInt16
        let compressedRange: Range<Int>
        let uncompressedSize: Int
    }

    private let data: Data
    private let name: String
    private var entries: [String: Entry] = [:]

    init(data: Data, name: String) throws {
        self.data = data
        self.name = name
        try readCentralDirectory()
    }

    public func listFiles() -> [String] { entries.keys.sorted() }

    public func readFile(_ relPath: String) throws -> Data {
        guard let entry = entries[relPath] else {
            throw UserError("The transfer file \(name) has no entry named \(relPath).")
        }
        let compressed = data.subdata(in: entry.compressedRange)
        if entry.method == 0 { return compressed }
        guard entry.method == 8 else {
            throw UserError("The transfer file \(name) uses a compression method this version cannot read.")
        }
        var output = Data(count: entry.uncompressedSize)
        let written = compressed.withUnsafeBytes { source -> Int in
            output.withUnsafeMutableBytes { destination -> Int in
                compression_decode_buffer(
                    destination.bindMemory(to: UInt8.self).baseAddress!, entry.uncompressedSize,
                    source.bindMemory(to: UInt8.self).baseAddress!, compressed.count, nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written == entry.uncompressedSize else {
            throw UserError("A file inside the transfer file \(name) could not be unpacked.")
        }
        return output
    }

    private func u16(_ offset: Int) -> Int { Int(data[data.startIndex + offset]) | Int(data[data.startIndex + offset + 1]) << 8 }
    private func u32(_ offset: Int) -> Int {
        [0, 1, 2, 3].reduce(0) { $0 | Int(data[data.startIndex + offset + $1]) << (8 * $1) }
    }

    private func readCentralDirectory() throws {
        guard data.count >= 22 else { throw UserError("\(name) is not a transfer file: it is too short.") }
        // The end-of-central-directory record is at the end of the file, behind an optional comment.
        var end = -1
        let lowest = max(0, data.count - 22 - 65_535)
        var candidate = data.count - 22
        while candidate >= lowest {
            if u32(candidate) == 0x0605_4B50 { end = candidate; break }
            candidate -= 1
        }
        guard end >= 0 else { throw UserError("\(name) is not a transfer file: it is not in the expected format.") }
        let total = u16(end + 10)
        let directorySize = u32(end + 12)
        var offset = u32(end + 16)
        guard total != 0xFFFF, directorySize != 0xFFFF_FFFF, offset != 0xFFFF_FFFF else {
            throw UserError("\(name) is too large for this version to read.")
        }

        for _ in 0..<total {
            guard offset + 46 <= data.count, u32(offset) == 0x0201_4B50 else {
                throw UserError("\(name) is damaged: its file index cannot be read.")
            }
            let method = UInt16(u16(offset + 10))
            let compressedSize = u32(offset + 20)
            let uncompressedSize = u32(offset + 24)
            let nameLength = u16(offset + 28)
            let extraLength = u16(offset + 30)
            let commentLength = u16(offset + 32)
            let localOffset = u32(offset + 42)
            let rawName = data.subdata(in: (data.startIndex + offset + 46)..<(data.startIndex + offset + 46 + nameLength))
            let entryName = String(decoding: rawName, as: UTF8.self)

            // The local header repeats the name with its own lengths; the data follows those.
            guard localOffset + 30 <= data.count, u32(localOffset) == 0x0403_4B50 else {
                throw UserError("\(name) is damaged: an entry header cannot be read.")
            }
            let start = localOffset + 30 + u16(localOffset + 26) + u16(localOffset + 28)
            guard start + compressedSize <= data.count else {
                throw UserError("\(name) is damaged: an entry runs past the end of the file.")
            }
            // Refuse anything that tries to leave the archive before it is ever used.
            if entryName.contains("\0") { throw UserError("\(name) is not safe to read.") }
            // Folders other zip tools list on their own hold nothing.
            if entryName.hasSuffix("/") {
                offset += 46 + nameLength + extraLength + commentLength
                continue
            }
            entries[entryName] = Entry(method: method, compressedRange: (data.startIndex + start)..<(data.startIndex + start + compressedSize), uncompressedSize: uncompressedSize)
            offset += 46 + nameLength + extraLength + commentLength
        }

        // Pack the export inside one folder, so that unpacking it by hand gives one folder, not a scatter of files.
        let tops = Set(entries.keys.map { $0.split(separator: "/").first.map(String.init) ?? $0 })
        if tops.count == 1, let top = tops.first, entries.keys.allSatisfy({ $0.contains("/") }) {
            var stripped: [String: Entry] = [:]
            for (name, entry) in entries { stripped[String(name.dropFirst(top.count + 1))] = entry }
            entries = stripped
        }
    }
}

/// A minimal zip writer: one entry per file, deflate where that helps, stored where it does not.
private struct ZipWriter {
    private struct Central {
        let name: Data
        let method: UInt16
        let crc: UInt32
        let compressedSize: Int
        let uncompressedSize: Int
        let offset: Int
        let time: UInt16
        let date: UInt16
    }

    private var body: [UInt8] = []
    private var central: [Central] = []

    mutating func add(name: String, bytes: Data, date: Date) throws {
        let nameBytes = Array(name.utf8)
        let uncompressed = [UInt8](bytes)
        var method: UInt16 = 0
        var stored = uncompressed
        if !uncompressed.isEmpty {
            var compressed = [UInt8](repeating: 0, count: uncompressed.count)
            let written = uncompressed.withUnsafeBufferPointer { source -> Int in
                compressed.withUnsafeMutableBufferPointer { destination -> Int in
                    compression_encode_buffer(
                        destination.baseAddress!, destination.count,
                        source.baseAddress!, source.count,
                        nil, COMPRESSION_ZLIB
                    )
                }
            }
            // Deflate only where it actually makes the file smaller.
            if written > 0 && written < uncompressed.count {
                method = 8
                stored = Array(compressed[0..<written])
            }
        }
        let crc = crc32(uncompressed)
        let (time, dateWords) = dosDateTime(date)
        let offset = body.count

        body.append(contentsOf: words(0x0403_4B50, bits: 32))
        body.append(contentsOf: words(20, bits: 16))                     // version needed
        body.append(contentsOf: words(0x0800, bits: 16))                 // UTF-8 names
        body.append(contentsOf: words(UInt64(method), bits: 16))
        body.append(contentsOf: words(UInt64(time), bits: 16))
        body.append(contentsOf: words(UInt64(dateWords), bits: 16))
        body.append(contentsOf: words(UInt64(crc), bits: 32))
        body.append(contentsOf: words(UInt64(stored.count), bits: 32))
        body.append(contentsOf: words(UInt64(uncompressed.count), bits: 32))
        body.append(contentsOf: words(UInt64(nameBytes.count), bits: 16))
        body.append(contentsOf: words(0, bits: 16))             // no extra field
        body.append(contentsOf: nameBytes)
        body.append(contentsOf: stored)
        central.append(Central(name: Data(nameBytes), method: method, crc: crc, compressedSize: stored.count, uncompressedSize: uncompressed.count, offset: offset, time: time, date: dateWords))
    }

    func finish() -> Data {
        var out = Data(body)
        let directoryStart = out.count
        for entry in central {
            var record: [UInt8] = []
            record.append(contentsOf: words(0x0201_4B50, bits: 32))
            record.append(contentsOf: words(0x031E, bits: 16))   // made by: macOS, zip 3.0
            record.append(contentsOf: words(20, bits: 16))
            record.append(contentsOf: words(0x0800, bits: 16))
            record.append(contentsOf: words(UInt64(entry.method), bits: 16))
            record.append(contentsOf: words(UInt64(entry.time), bits: 16))
            record.append(contentsOf: words(UInt64(entry.date), bits: 16))
            record.append(contentsOf: words(UInt64(entry.crc), bits: 32))
            record.append(contentsOf: words(UInt64(entry.compressedSize), bits: 32))
            record.append(contentsOf: words(UInt64(entry.uncompressedSize), bits: 32))
            record.append(contentsOf: words(UInt64(entry.name.count), bits: 16))
            record.append(contentsOf: words(0, bits: 16))         // no extra field
            record.append(contentsOf: words(0, bits: 16))         // no comment
            record.append(contentsOf: words(0, bits: 16))         // disk number
            record.append(contentsOf: words(0, bits: 16))         // internal attributes
            record.append(contentsOf: words(0, bits: 32))         // external attributes
            record.append(contentsOf: words(UInt64(entry.offset), bits: 32))
            record.append(contentsOf: [UInt8](entry.name))
            out.append(contentsOf: record)
        }
        let directorySize = out.count - directoryStart
        var end: [UInt8] = []
        end.append(contentsOf: words(0x0605_4B50, bits: 32))
        end.append(contentsOf: words(0, bits: 16))
        end.append(contentsOf: words(0, bits: 16))
        end.append(contentsOf: words(UInt64(central.count), bits: 16))
        end.append(contentsOf: words(UInt64(central.count), bits: 16))
        end.append(contentsOf: words(UInt64(directorySize), bits: 32))
        end.append(contentsOf: words(UInt64(directoryStart), bits: 32))
        end.append(contentsOf: words(0, bits: 16))
        out.append(contentsOf: end)
        return out
    }
}

private func words(_ value: UInt64, bits: Int) -> [UInt8] {
    (0..<(bits / 8)).map { UInt8((value >> (8 * UInt64($0))) & 0xFF) }
}

private func dosDateTime(_ date: Date) -> (time: UInt16, date: UInt16) {
    let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    let year = max(1980, parts.year ?? 1980) - 1980
    let time = UInt16((parts.hour ?? 0) << 11 | (parts.minute ?? 0) << 5 | (parts.second ?? 0) >> 1)
    let day = UInt16(year << 9 | (parts.month ?? 1) << 5 | (parts.day ?? 1))
    return (time, day)
}

private let crcTable: [UInt32] = (0..<256).map { index -> UInt32 in
    var value = UInt32(index)
    for _ in 0..<8 { value = value & 1 == 1 ? (value >> 1) ^ 0xEDB8_8320 : value >> 1 }
    return value
}

private func crc32(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in bytes { crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
    return ~crc
}

/// Every regular file below `root`, as paths relative to it, in sorted order. The walk builds the
/// relative path itself instead of trimming a prefix off an absolute one, so it does not depend
/// on how macOS reports `/tmp` versus `/private/tmp`.
func walkFiles(_ root: String) throws -> [String] {
    var files: [String] = []
    func descend(_ directory: String, _ relative: String) throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: directory) {
            let full = join(directory, name)
            let rel = relative.isEmpty ? name : "\(relative)/\(name)"
            if isDirectory(full) { try descend(full, rel) } else if isFile(full) { files.append(rel) }
        }
    }
    try descend(root, "")
    return files.sorted()
}
