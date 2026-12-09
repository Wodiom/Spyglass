import Foundation

/// The value types of Thrift's compact protocol.
public enum ThriftType: Equatable, Sendable {
    case bool, i8, i16, i32, i64, double, binary, list, set, map, `struct`, uuid

    /// The type with this 4-bit code from a field or collection header.
    /// Booleans have two codes, 1 and 2; in a field header the code is also
    /// the value.
    init?(code: UInt8) {
        switch code {
        case 1, 2: self = .bool
        case 3: self = .i8
        case 4: self = .i16
        case 5: self = .i32
        case 6: self = .i64
        case 7: self = .double
        case 8: self = .binary
        case 9: self = .list
        case 10: self = .set
        case 11: self = .map
        case 12: self = .struct
        case 13: self = .uuid
        default: return nil
        }
    }
}

/// A struct field's header: its id and the type of the value after it.
public struct ThriftField: Equatable, Sendable {
    public var id: Int16
    public var type: ThriftType
    /// A bool field has no value bytes; its header holds the value.
    fileprivate var boolValue: Bool
}

public enum ThriftError: Error, Equatable, CustomStringConvertible {
    /// The input ends inside a value, or a length or count runs past its end.
    case truncated
    /// A type code the protocol doesn't define.
    case invalidType(UInt8)
    /// A varint longer than 64 bits.
    case invalidVarint
    /// An integer too large for what holds it.
    case outOfRange
    /// A value of a different type than its definition says.
    case unexpectedType(ThriftType)
    case tooDeep
    case tooLarge

    public var description: String {
        switch self {
        case .truncated: return "the data ends inside a value"
        case .invalidType(let code): return "unknown type code \(code)"
        case .invalidVarint: return "a varint runs past 64 bits"
        case .outOfRange: return "an integer is out of range"
        case .unexpectedType(let type): return "found a \(type) where another type belongs"
        case .tooDeep: return "values are nested too deeply"
        case .tooLarge: return "the data is too large"
        }
    }
}

/// Reads Thrift's compact protocol (THRIFT-110), the encoding of Parquet's
/// footer.
///
/// Typed readers walk a struct with `readStruct`, reading the fields they
/// know; whatever they leave unread is skipped, so fields added to a format
/// after its reader was written are passed over. Lengths and counts are
/// checked against the bytes left before anything is allocated, and structs
/// and collections nest at most `Limits.maxDepth` deep, so malformed input
/// throws instead of reading out of bounds or overflowing the stack.
public struct ThriftCompactReader {

    public struct Limits: Sendable {
        /// Largest input accepted at all.
        public var maxSize: Int
        /// Structs, lists, sets and maps nested deeper than this are
        /// refused, which also bounds the reader's recursion.
        public var maxDepth: Int

        public init(maxSize: Int = 64 * 1024 * 1024, maxDepth: Int = 64) {
            self.maxSize = maxSize
            self.maxDepth = maxDepth
        }

        public static let standard = Limits()
    }

    private let bytes: [UInt8]
    private let limits: Limits
    private var depth = 0
    /// Bytes read so far.
    public private(set) var offset = 0

    public init(_ bytes: [UInt8], limits: Limits = .standard) throws {
        guard bytes.count <= limits.maxSize else { throw ThriftError.tooLarge }
        self.bytes = bytes
        self.limits = limits
    }

    // MARK: - Structs and lists

    /// Reads a struct (or union) up to its stop byte. `field` is called with
    /// each field's header and reads the value with the methods below; a
    /// value it leaves unread is skipped.
    public mutating func readStruct(_ type: ThriftType = .struct,
                                    _ field: (inout ThriftCompactReader, ThriftField) throws -> Void) throws {
        try expect(.struct, type)
        try enter()
        defer { depth -= 1 }
        var lastID: Int16 = 0
        while true {
            let header = try byte()
            if header == 0 { return }
            let code = header & 0x0F
            guard let valueType = ThriftType(code: code) else { throw ThriftError.invalidType(code) }
            // The high nibble adds to the previous field's id; zero means the
            // id follows in full.
            let delta = header >> 4
            let id = try delta == 0 ? readI16() : lastID &+ Int16(delta)
            lastID = id
            let start = offset
            try field(&self, ThriftField(id: id, type: valueType, boolValue: code == 1))
            // Every value but a bool field's takes at least a byte, so an
            // unmoved offset means the value went unread.
            if offset == start, valueType != .bool { try skip(valueType) }
        }
    }

    /// Reads a list or set. `element` is called once per element with the
    /// elements' type and must read exactly one value. More than `maxCount`
    /// elements throws `tooLarge` before any is read.
    public mutating func readList<T>(_ type: ThriftType, maxCount: Int = .max,
                                     _ element: (inout ThriftCompactReader, ThriftType) throws -> T) throws -> [T] {
        guard type == .list || type == .set else { throw ThriftError.unexpectedType(type) }
        let (count, elementType) = try collectionHeader()
        guard count <= maxCount else { throw ThriftError.tooLarge }
        guard let elementType else { return [] }
        try enter()
        defer { depth -= 1 }
        // No reserveCapacity: the count is only known to fit the input, and
        // a few bytes of input can decode into a much larger element.
        var items: [T] = []
        for _ in 0..<count {
            items.append(try element(&self, elementType))
        }
        return items
    }

    // MARK: - Values

    /// A bool field's value, which its header carries.
    public func readBool(_ field: ThriftField) throws -> Bool {
        try expect(.bool, field.type)
        return field.boolValue
    }

    /// An integer of any width that fits in 32 bits.
    public mutating func readI32(_ type: ThriftType) throws -> Int32 {
        guard let value = Int32(exactly: try readI64(type)) else { throw ThriftError.outOfRange }
        return value
    }

    /// An integer of any width: i8 is a plain byte, the others zigzag varints.
    public mutating func readI64(_ type: ThriftType) throws -> Int64 {
        switch type {
        case .i8: return Int64(Int8(bitPattern: try byte()))
        case .i16, .i32, .i64: return Self.zigzag(try varint())
        default: throw ThriftError.unexpectedType(type)
        }
    }

    /// A string: a binary value read as UTF-8, invalid bytes replaced.
    public mutating func readString(_ type: ThriftType) throws -> String {
        try expect(.binary, type)
        let count = try length()
        defer { offset += count }
        return String(decoding: bytes[offset..<(offset + count)], as: UTF8.self)
    }

    // MARK: - Skipping

    /// Steps over one value. A bool here is a collection element, which
    /// takes a byte.
    private mutating func skip(_ type: ThriftType) throws {
        switch type {
        case .bool, .i8:
            try advance(1)
        case .i16, .i32, .i64:
            _ = try varint()
        case .double:
            try advance(8)
        case .uuid:
            try advance(16)
        case .binary:
            try advance(try length())
        case .struct:
            try readStruct { _, _ in }
        case .list, .set:
            let (count, elementType) = try collectionHeader()
            guard let elementType else { return }
            try enter()
            defer { depth -= 1 }
            for _ in 0..<count { try skip(elementType) }
        case .map:
            // The size, then (unless it's empty) the key and value types.
            let count = try length()
            guard count > 0 else { return }
            let types = try byte()
            guard let keyType = ThriftType(code: types >> 4) else { throw ThriftError.invalidType(types >> 4) }
            guard let valueType = ThriftType(code: types & 0x0F) else { throw ThriftError.invalidType(types & 0x0F) }
            guard count <= remaining / 2 else { throw ThriftError.truncated }
            try enter()
            defer { depth -= 1 }
            for _ in 0..<count {
                try skip(keyType)
                try skip(valueType)
            }
        }
    }

    // MARK: - Bytes

    private var remaining: Int { bytes.count - offset }

    private mutating func byte() throws -> UInt8 {
        guard offset < bytes.count else { throw ThriftError.truncated }
        defer { offset += 1 }
        return bytes[offset]
    }

    private mutating func advance(_ count: Int) throws {
        guard count <= remaining else { throw ThriftError.truncated }
        offset += count
    }

    /// An unsigned LEB128 varint of up to 64 bits.
    private mutating func varint() throws -> UInt64 {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            let next = try byte()
            // The tenth byte holds the 64th bit and nothing more.
            if shift == 63, next > 1 { throw ThriftError.invalidVarint }
            value |= UInt64(next & 0x7F) << shift
            if next & 0x80 == 0 { return value }
            shift += 7
        }
    }

    private static func zigzag(_ value: UInt64) -> Int64 {
        Int64(bitPattern: (value >> 1) ^ (0 &- (value & 1)))
    }

    /// A field id in full: a zigzag varint i16.
    private mutating func readI16() throws -> Int16 {
        guard let value = Int16(exactly: Self.zigzag(try varint())) else { throw ThriftError.outOfRange }
        return value
    }

    /// A binary length or collection size: a plain varint that has to fit
    /// in the bytes left, since every byte or element takes at least one.
    private mutating func length() throws -> Int {
        let value = try varint()
        guard value <= UInt64(remaining) else { throw ThriftError.truncated }
        return Int(value)
    }

    /// The size and element type that start a list or set: the size in the
    /// high nibble, or 15 there and the size as a varint after. An empty
    /// collection's element type is ignored.
    private mutating func collectionHeader() throws -> (count: Int, type: ThriftType?) {
        let header = try byte()
        let count = try header >> 4 == 15 ? length() : Int(header >> 4)
        guard count > 0 else { return (0, nil) }
        guard count <= remaining else { throw ThriftError.truncated }
        guard let type = ThriftType(code: header & 0x0F) else { throw ThriftError.invalidType(header & 0x0F) }
        return (count, type)
    }

    private mutating func enter() throws {
        guard depth < limits.maxDepth else { throw ThriftError.tooDeep }
        depth += 1
    }

    private func expect(_ expected: ThriftType, _ found: ThriftType) throws {
        guard found == expected else { throw ThriftError.unexpectedType(found) }
    }
}
