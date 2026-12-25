// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import Foundation

/// A JSON value that keeps integers and doubles apart and preserves object key order,
/// the way database rows and the export format need.
public enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object(JSONObject)
}

extension JSONValue: CustomStringConvertible {
    /// Compact JSON, so that a value dropped into a message reads as it would in a file
    /// rather than as an enum case with its payload.
    public var description: String { JSON.stringify(self) }
}

/// A JSON object with its keys in insertion order, matching JavaScript's object semantics:
/// assigning an existing key keeps its position, assigning a new one appends it.
public struct JSONObject: Equatable, Sendable {
    public private(set) var keys: [String] = []
    private var values: [String: JSONValue] = [:]

    public init() {}

    public init(_ pairs: [(String, JSONValue)]) {
        for (key, value) in pairs { self[key] = value }
    }

    public subscript(key: String) -> JSONValue? {
        get { values[key] }
        set {
            if let value = newValue {
                if values.updateValue(value, forKey: key) == nil { keys.append(key) }
            } else if values.removeValue(forKey: key) != nil {
                keys.removeAll { $0 == key }
            }
        }
    }

    public var count: Int { keys.count }
    public var isEmpty: Bool { keys.isEmpty }
    public var pairs: [(String, JSONValue)] { keys.map { ($0, values[$0]!) } }

    public mutating func remove(_ key: String) { self[key] = nil }
}

extension JSONObject: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self.init(elements)
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByNilLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int64) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(nilLiteral: ()) { self = .null }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(JSONObject(elements)) }
}

public extension JSONValue {
    var isNull: Bool { if case .null = self { return true }; return false }

    var string: String? { if case .string(let value) = self { return value }; return nil }
    var int: Int64? { if case .int(let value) = self { return value }; return nil }

    /// The number as a Double, whichever JSON number kind it was.
    var double: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    var bool: Bool? { if case .bool(let value) = self { return value }; return nil }
    var array: [JSONValue]? { if case .array(let value) = self { return value }; return nil }
    var object: JSONObject? { if case .object(let value) = self { return value }; return nil }
    /// The object members of an array, skipping anything that is not an object.
    var objects: [JSONObject] { array?.compactMap { $0.object } ?? [] }
    /// A member reached through nested objects: `value("a", "b")` is `a.b`, null when anything on the way is missing.
    func value(_ path: [String]) -> JSONValue { path.reduce(self) { $0[$1] } }
    func value(_ path: String...) -> JSONValue { value(path) }

    /// The member of an object, or null for anything that is not an object.
    subscript(key: String) -> JSONValue {
        get { object?[key] ?? .null }
        set {
            guard case .object(var copy) = self else { return }
            copy[key] = newValue
            self = .object(copy)
        }
    }
}

public extension Optional where Wrapped == JSONValue {
    /// The same lookup on a value that may be absent. Use this instead of chaining a second
    /// subscript: `x?["a"]?["b"]` does not type-check the way it reads.
    func value(_ path: [String]) -> JSONValue { map { $0.value(path) } ?? .null }
    func value(_ path: String...) -> JSONValue { value(path) }
}

public extension Optional where Wrapped == JSONObject {
    func value(_ path: [String]) -> JSONValue { map { $0.value(path) } ?? .null }
    func value(_ path: String...) -> JSONValue { value(path) }
}

public extension JSONObject {
    /// The same lookup from an object.
    func value(_ path: [String]) -> JSONValue { path.reduce(JSONValue.object(self)) { $0[$1] } }
    func value(_ path: String...) -> JSONValue { value(path) }
}

/// Parsing and printing that reproduce `JSON.parse` / `JSON.stringify`, so both implementations
/// of the export can write the same bytes for the same data.
public enum JSON {
    public static func parse(_ data: Data) throws -> JSONValue {
        var parser = Parser(bytes: [UInt8](data))
        return try parser.parseDocument()
    }

    public static func parse(_ text: String) throws -> JSONValue {
        try parse(Data(text.utf8))
    }

    /// `stringify(value)` when `pretty` is false, `stringify(value, null, 2)` when it is true.
    public static func stringify(_ value: JSONValue, pretty: Bool = false) -> String {
        var out: [UInt8] = []
        write(value, indent: 0, pretty: pretty, into: &out)
        return String(decoding: out, as: UTF8.self)
    }

    // ---- Writing -----------------------------------------------------------------------------

    private static func write(_ value: JSONValue, indent: Int, pretty: Bool, into out: inout [UInt8]) {
        switch value {
        case .null: out.append(contentsOf: Array("null".utf8))
        case .bool(let value): out.append(contentsOf: Array((value ? "true" : "false").utf8))
        case .int(let value): out.append(contentsOf: Array(String(value).utf8))
        case .double(let value): out.append(contentsOf: Array(format(value).utf8))
        case .string(let value): writeString(value, into: &out)
        case .array(let items):
            guard !items.isEmpty else { out.append(contentsOf: [UInt8(ascii: "["), UInt8(ascii: "]")]); return }
            out.append(UInt8(ascii: "["))
            for (index, item) in items.enumerated() {
                if pretty { newlineAndIndent(indent + 1, into: &out) }
                write(item, indent: indent + 1, pretty: pretty, into: &out)
                if index < items.count - 1 { out.append(UInt8(ascii: ",")) }
            }
            if pretty { newlineAndIndent(indent, into: &out) }
            out.append(UInt8(ascii: "]"))
        case .object(let object):
            guard !object.isEmpty else { out.append(contentsOf: [UInt8(ascii: "{"), UInt8(ascii: "}")]); return }
            out.append(UInt8(ascii: "{"))
            for (index, pair) in object.pairs.enumerated() {
                if pretty { newlineAndIndent(indent + 1, into: &out) }
                writeString(pair.0, into: &out)
                out.append(UInt8(ascii: ":"))
                if pretty { out.append(UInt8(ascii: " ")) }
                write(pair.1, indent: indent + 1, pretty: pretty, into: &out)
                if index < object.count - 1 { out.append(UInt8(ascii: ",")) }
            }
            if pretty { newlineAndIndent(indent, into: &out) }
            out.append(UInt8(ascii: "}"))
        }
    }

    private static func newlineAndIndent(_ indent: Int, into out: inout [UInt8]) {
        out.append(UInt8(ascii: "\n"))
        out.append(contentsOf: [UInt8](repeating: UInt8(ascii: " "), count: indent * 2))
    }

    private static func writeString(_ text: String, into out: inout [UInt8]) {
        out.append(UInt8(ascii: "\""))
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out.append(contentsOf: Array("\\\"".utf8))
            case "\\": out.append(contentsOf: Array("\\\\".utf8))
            case "\n": out.append(contentsOf: Array("\\n".utf8))
            case "\r": out.append(contentsOf: Array("\\r".utf8))
            case "\t": out.append(contentsOf: Array("\\t".utf8))
            case "\u{08}": out.append(contentsOf: Array("\\b".utf8))
            case "\u{0C}": out.append(contentsOf: Array("\\f".utf8))
            default:
                if scalar.value < 0x20 {
                    out.append(contentsOf: Array(String(format: "\\u%04x", scalar.value).utf8))
                } else {
                    out.append(contentsOf: Array(scalar.utf8))
                }
            }
        }
        out.append(UInt8(ascii: "\""))
    }

    /// A double the way JavaScript prints it: integral values without a fraction or exponent,
    /// otherwise the shortest round-trip digits, with fixed or exponent notation by
    /// JavaScript's thresholds.
    static func format(_ value: Double) -> String {
        guard value.isFinite else { return "null" }
        if value == 0 { return "0" }
        if value == value.rounded(.towardZero), abs(value) < 1e21 { return String(format: "%.0f", value) }

        // Swift's description is the shortest string that round-trips: digits, and an exponent.
        var text = "\(value)"
        let negative = text.hasPrefix("-")
        if negative { text.removeFirst() }
        var mantissa = text
        var point: Int
        if let e = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            mantissa = String(text[text.startIndex..<e])
            let exponent = Int(text[text.index(after: e)...]) ?? 0
            point = exponent + 1  // d.ddd × 10^exp  =  0.dddd × 10^(exp + 1)
        } else {
            point = mantissa.contains(".") ? mantissa.distance(from: mantissa.startIndex, to: mantissa.firstIndex(of: ".")!) : mantissa.count
        }
        var digits = mantissa.replacingOccurrences(of: ".", with: "")
        // value = 0.<digits> × 10^point, with no leading or trailing zeros in the digits.
        while digits.first == "0" { digits.removeFirst(); point -= 1 }
        while digits.last == "0" { digits.removeLast() }
        let k = digits.count

        let sign = negative ? "-" : ""
        if k <= point, point <= 21 {
            return sign + digits + String(repeating: "0", count: point - k)
        }
        if 0 < point, point <= 21 {
            let split = digits.index(digits.startIndex, offsetBy: point)
            return sign + digits[..<split] + "." + digits[split...]
        }
        if -6 < point, point <= 0 {
            return sign + "0." + String(repeating: "0", count: -point) + digits
        }
        let e = point - 1
        let head = String(digits.first!)
        let tail = k > 1 ? "." + digits.dropFirst() : ""
        return sign + head + tail + "e" + (e < 0 ? "-" : "+") + String(abs(e))
    }

    // ---- Reading -----------------------------------------------------------------------------

    private struct Parser {
        let bytes: [UInt8]
        var index = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func parseDocument() throws -> JSONValue {
            skipWhitespace()
            let value = try parseValue()
            skipWhitespace()
            guard index == bytes.count else { throw malformed("unexpected text after the value") }
            return value
        }

        func malformed(_ what: String) -> UserError {
            UserError("Not valid JSON at byte \(index): \(what).")
        }

        mutating func skipWhitespace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        }

        mutating func parseValue() throws -> JSONValue {
            guard index < bytes.count else { throw malformed("value expected") }
            switch bytes[index] {
            case UInt8(ascii: "{"): return try parseObject()
            case UInt8(ascii: "["): return try parseArray()
            case UInt8(ascii: "\""): return .string(try parseString())
            case UInt8(ascii: "t"): try literal("true"); return .bool(true)
            case UInt8(ascii: "f"): try literal("false"); return .bool(false)
            case UInt8(ascii: "n"): try literal("null"); return .null
            case UInt8(ascii: "-"), 0x30...0x39: return try parseNumber()
            default: throw malformed("unexpected character")
            }
        }

        mutating func literal(_ text: String) throws {
            for byte in text.utf8 {
                guard index < bytes.count, bytes[index] == byte else { throw malformed("\"\(text)\" expected") }
                index += 1
            }
        }

        mutating func parseObject() throws -> JSONValue {
            index += 1
            var object = JSONObject()
            skipWhitespace()
            if index < bytes.count, bytes[index] == UInt8(ascii: "}") { index += 1; return .object(object) }
            while true {
                skipWhitespace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw malformed("key expected") }
                let key = try parseString()
                skipWhitespace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { throw malformed("\":\" expected") }
                index += 1
                skipWhitespace()
                object[key] = try parseValue()
                skipWhitespace()
                guard index < bytes.count else { throw malformed("object not closed") }
                if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                if bytes[index] == UInt8(ascii: "}") { index += 1; return .object(object) }
                throw malformed("\",\" or \"}\" expected")
            }
        }

        mutating func parseArray() throws -> JSONValue {
            index += 1
            var items: [JSONValue] = []
            skipWhitespace()
            if index < bytes.count, bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
            while true {
                skipWhitespace()
                items.append(try parseValue())
                skipWhitespace()
                guard index < bytes.count else { throw malformed("array not closed") }
                if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                if bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
                throw malformed("\",\" or \"]\" expected")
            }
        }

        mutating func parseString() throws -> String {
            index += 1
            var out: [UInt8] = []
            while index < bytes.count {
                let byte = bytes[index]
                if byte == UInt8(ascii: "\"") {
                    index += 1
                    return String(decoding: out, as: UTF8.self)
                }
                if byte < 0x20 { throw malformed("control character in string") }
                if byte != UInt8(ascii: "\\") { out.append(byte); index += 1; continue }
                index += 1
                guard index < bytes.count else { throw malformed("escape not finished") }
                let escape = bytes[index]
                index += 1
                switch escape {
                case UInt8(ascii: "\""): out.append(UInt8(ascii: "\""))
                case UInt8(ascii: "\\"): out.append(UInt8(ascii: "\\"))
                case UInt8(ascii: "/"): out.append(UInt8(ascii: "/"))
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0C)
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "u"):
                    var scalarValue = try hex4()
                    // A high surrogate followed by an escaped low surrogate is one character.
                    if (0xD800...0xDBFF).contains(scalarValue), index + 1 < bytes.count,
                       bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u") {
                        let save = index
                        index += 2
                        let low = try hex4()
                        if (0xDC00...0xDFFF).contains(low) {
                            scalarValue = 0x10000 + ((scalarValue - 0xD800) << 10) + (low - 0xDC00)
                        } else {
                            index = save
                        }
                    }
                    if let scalar = Unicode.Scalar(scalarValue) ?? Unicode.Scalar(0xFFFD) {
                        out.append(contentsOf: Array(scalar.utf8))
                    }
                default: throw malformed("unknown escape")
                }
            }
            throw malformed("string not closed")
        }

        mutating func hex4() throws -> UInt32 {
            var value: UInt32 = 0
            for _ in 0..<4 {
                guard index < bytes.count else { throw malformed("\\u escape not finished") }
                let byte = bytes[index]
                let digit: UInt32
                switch byte {
                case 0x30...0x39: digit = UInt32(byte - 0x30)
                case 0x41...0x46: digit = UInt32(byte - 0x41 + 10)
                case 0x61...0x66: digit = UInt32(byte - 0x61 + 10)
                default: throw malformed("hexadecimal digit expected")
                }
                value = value << 4 | digit
                index += 1
            }
            return value
        }

        mutating func parseNumber() throws -> JSONValue {
            let start = index
            while index < bytes.count, [0x2B, 0x2D, 0x2E, 0x45, 0x65].contains(bytes[index]) || (0x30...0x39).contains(bytes[index]) {
                index += 1
            }
            let text = String(decoding: bytes[start..<index], as: UTF8.self)
            if let value = Int64(text) { return .int(value) }
            guard let value = Double(text), value.isFinite else { throw malformed("bad number \"\(text)\"") }
            return .double(value)
        }
    }
}
