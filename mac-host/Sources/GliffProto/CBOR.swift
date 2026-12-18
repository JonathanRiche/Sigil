// Minimal definite-length CBOR (RFC 8949) for Gliff protocol v1 messages.
// Gliff encodes every message as `[variant, [field0, field1, ...]]` with
// minicbor; this covers exactly the types those messages use.
import Foundation

public indirect enum CBOR: Equatable {
    case unsigned(UInt64)
    case negative(Int64)  // the actual (negative) value
    case bytes([UInt8])
    case text(String)
    case array([CBOR])
    case map([(CBOR, CBOR)])
    case bool(Bool)
    case null
    case undefined
    case float(Double)

    public static func == (a: CBOR, b: CBOR) -> Bool {
        switch (a, b) {
        case let (.unsigned(x), .unsigned(y)): return x == y
        case let (.negative(x), .negative(y)): return x == y
        case let (.bytes(x), .bytes(y)): return x == y
        case let (.text(x), .text(y)): return x == y
        case let (.array(x), .array(y)): return x == y
        case let (.map(x), .map(y)):
            return x.count == y.count && zip(x, y).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        case let (.bool(x), .bool(y)): return x == y
        case (.null, .null), (.undefined, .undefined): return true
        case let (.float(x), .float(y)): return x == y || (x.isNaN && y.isNaN)
        default: return false
        }
    }

    // MARK: typed accessors (nil when the type does not match)

    public var uint: UInt64? {
        if case let .unsigned(v) = self { return v }
        return nil
    }
    public var u32: UInt32? { uint.flatMap { $0 <= UInt64(UInt32.max) ? UInt32($0) : nil } }
    public var u16: UInt16? { uint.flatMap { $0 <= UInt64(UInt16.max) ? UInt16($0) : nil } }
    public var int: Int64? {
        switch self {
        case let .unsigned(v): return v <= UInt64(Int64.max) ? Int64(v) : nil
        case let .negative(v): return v
        default: return nil
        }
    }
    public var double: Double? {
        if case let .float(v) = self { return v }
        return nil
    }
    public var boolValue: Bool? {
        if case let .bool(v) = self { return v }
        return nil
    }
    public var string: String? {
        if case let .text(v) = self { return v }
        return nil
    }
    public var array: [CBOR]? {
        if case let .array(v) = self { return v }
        return nil
    }
    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }
}

public enum CBORError: Error, Equatable {
    case truncated
    case unsupported(String)
    case limit
    case trailing
    case invalidUTF8
}

// MARK: - Encoding

public struct CBOREncoder {
    public private(set) var bytes: [UInt8] = []
    public init() {}

    private mutating func head(_ major: UInt8, _ value: UInt64) {
        let m = major << 5
        switch value {
        case 0..<24: bytes.append(m | UInt8(value))
        case 24...0xff: bytes.append(m | 24); bytes.append(UInt8(value))
        case 0x100...0xffff:
            bytes.append(m | 25)
            bytes.append(UInt8(value >> 8)); bytes.append(UInt8(value & 0xff))
        case 0x10000...0xffff_ffff:
            bytes.append(m | 26)
            for s in stride(from: 24, through: 0, by: -8) { bytes.append(UInt8((value >> UInt64(s)) & 0xff)) }
        default:
            bytes.append(m | 27)
            for s in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8((value >> UInt64(s)) & 0xff)) }
        }
    }

    public mutating func encode(_ v: CBOR) {
        switch v {
        case let .unsigned(u): head(0, u)
        case let .negative(n): head(1, UInt64(-(n + 1)))
        case let .bytes(b): head(2, UInt64(b.count)); bytes += b
        case let .text(s): let u = Array(s.utf8); head(3, UInt64(u.count)); bytes += u
        case let .array(a): head(4, UInt64(a.count)); for x in a { encode(x) }
        case let .map(m): head(5, UInt64(m.count)); for (k, x) in m { encode(k); encode(x) }
        case let .bool(b): bytes.append(b ? 0xf5 : 0xf4)
        case .null: bytes.append(0xf6)
        case .undefined: bytes.append(0xf7)
        case let .float(d):
            // Always f64, as minicbor does for f64 fields.
            bytes.append(0xfb)
            let bits = d.bitPattern
            for s in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8((bits >> UInt64(s)) & 0xff)) }
        }
    }

    public static func encode(_ v: CBOR) -> [UInt8] {
        var e = CBOREncoder()
        e.encode(v)
        return e.bytes
    }
}

// MARK: - Decoding

public struct CBORDecoder {
    let bytes: [UInt8]
    var pos = 0
    var nodes = 65536
    static let maxDepth = 16

    public init(_ bytes: [UInt8]) { self.bytes = bytes }

    /// Decode exactly one value occupying the whole input.
    public static func decode(_ bytes: [UInt8]) throws -> CBOR {
        var d = CBORDecoder(bytes)
        let v = try d.value(depth: 0)
        if d.pos != bytes.count { throw CBORError.trailing }
        return v
    }

    mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
        guard n >= 0, pos + n <= bytes.count else { throw CBORError.truncated }
        defer { pos += n }
        return bytes[pos..<pos + n]
    }

    mutating func argument(_ ai: UInt8) throws -> UInt64 {
        switch ai {
        case 0..<24: return UInt64(ai)
        case 24...27:
            let n = 1 << Int(ai - 24)
            return try take(n).reduce(0) { ($0 << 8) | UInt64($1) }
        default: throw CBORError.unsupported("indefinite or reserved length")
        }
    }

    mutating func value(depth: Int) throws -> CBOR {
        guard depth <= CBORDecoder.maxDepth, nodes > 0 else { throw CBORError.limit }
        nodes -= 1
        guard pos < bytes.count else { throw CBORError.truncated }
        let initial = bytes[pos]
        pos += 1
        let major = initial >> 5
        let ai = initial & 31
        switch major {
        case 0: return .unsigned(try argument(ai))
        case 1:
            let n = try argument(ai)
            guard n <= UInt64(Int64.max) else { throw CBORError.unsupported("negative integer too large") }
            return .negative(-1 - Int64(n))
        case 2, 3:
            let n = try argument(ai)
            guard n <= UInt64(bytes.count - pos) else { throw CBORError.truncated }
            let part = Array(try take(Int(n)))
            if major == 2 { return .bytes(part) }
            guard let s = String(bytes: part, encoding: .utf8) else { throw CBORError.invalidUTF8 }
            return .text(s)
        case 4:
            let n = try argument(ai)
            guard n <= UInt64(nodes) else { throw CBORError.limit }
            var items: [CBOR] = []
            items.reserveCapacity(Int(n))
            for _ in 0..<n { items.append(try value(depth: depth + 1)) }
            return .array(items)
        case 5:
            let n = try argument(ai)
            guard n <= UInt64(nodes / 2) else { throw CBORError.limit }
            var items: [(CBOR, CBOR)] = []
            for _ in 0..<n { items.append((try value(depth: depth + 1), try value(depth: depth + 1))) }
            return .map(items)
        case 6:
            _ = try argument(ai)  // tag: ignore, decode the tagged item
            return try value(depth: depth + 1)
        default:  // 7
            switch ai {
            case 20: return .bool(false)
            case 21: return .bool(true)
            case 22: return .null
            case 23: return .undefined
            case 25:
                let raw = try take(2).reduce(UInt16(0)) { ($0 << 8) | UInt16($1) }
                return .float(Double(Float16(bitPattern: raw)))
            case 26:
                let raw = try take(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                return .float(Double(Float(bitPattern: raw)))
            case 27:
                let raw = try take(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                return .float(Double(bitPattern: raw))
            default: throw CBORError.unsupported("simple value \(ai)")
            }
        }
    }
}
