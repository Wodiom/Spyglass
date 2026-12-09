import Foundation

/// The header of a NumPy `.npy` file: magic, format version, then a Python
/// dict literal giving the dtype, memory order and shape. The literal is
/// parsed by hand; nothing is ever evaluated.
public struct NumPyHeader: Equatable, Sendable {
    /// The biggest header accepted. NumPy itself refuses headers past
    /// 10,000 bytes when reading, so this is generous.
    static let maxHeaderLength = 1 << 20

    public var majorVersion: UInt8
    public var minorVersion: UInt8
    public var dtype: NumPyDType
    public var fortranOrder: Bool
    public var shape: [UInt64]
    /// Where the array data starts: magic, version, length and header.
    public var dataOffset: Int

    public var elementCount: UInt64? { TensorFile.product(shape) }

    /// Bytes of array data; nil for object arrays, which are pickled.
    public var dataSize: UInt64? {
        guard let count = elementCount, let itemSize = dtype.itemSize else { return nil }
        let (size, overflow) = count.multipliedReportingOverflow(by: itemSize)
        return overflow ? nil : size
    }

    static let magic: [UInt8] = [0x93, 0x4E, 0x55, 0x4D, 0x50, 0x59]   // \x93NUMPY

    /// How many leading bytes the whole header takes, from the fixed
    /// preamble alone (the first 12 bytes are enough).
    static func headerEnd(_ prefix: [UInt8]) throws -> Int {
        guard prefix.count >= 8 else {
            if magic.starts(with: prefix.prefix(6)) { throw ArchiveError.truncated("The NumPy header is cut short") }
            throw ArchiveError.unrecognized("Not a NumPy array")
        }
        guard prefix.starts(with: magic) else { throw ArchiveError.unrecognized("Not a NumPy array") }
        let major = prefix[6]
        let length: Int
        let preamble: Int
        switch major {
        case 1:
            guard prefix.count >= 10 else { throw ArchiveError.truncated("The NumPy header is cut short") }
            length = Int(prefix[8]) | Int(prefix[9]) << 8
            preamble = 10
        case 2, 3:
            guard prefix.count >= 12 else { throw ArchiveError.truncated("The NumPy header is cut short") }
            length = Int(prefix[8]) | Int(prefix[9]) << 8 | Int(prefix[10]) << 16 | Int(prefix[11]) << 24
            preamble = 12
        default:
            throw ArchiveError.unsupported("NumPy format version \(major).\(prefix[7]) isn't supported")
        }
        guard length <= maxHeaderLength else { throw ArchiveError.tooLarge("The NumPy header is impossibly long") }
        return preamble + length
    }

    /// Parses the header from the file's first bytes, which must reach at
    /// least `headerEnd(_:)`.
    public init(_ bytes: [UInt8]) throws {
        let end = try Self.headerEnd(bytes)
        guard bytes.count >= end else { throw ArchiveError.truncated("The NumPy header is cut short") }
        majorVersion = bytes[6]
        minorVersion = bytes[7]
        dataOffset = end
        let start = majorVersion == 1 ? 10 : 12

        var parser = PythonLiteralParser(Array(bytes[start..<end]))
        guard case .dict(let pairs) = try parser.parseValue() else {
            throw ArchiveError.corrupt("The NumPy header isn't a dictionary")
        }
        let fields = Dictionary(pairs, uniquingKeysWith: { first, _ in first })
        guard let descr = fields["descr"] else { throw ArchiveError.corrupt("The NumPy header has no dtype") }
        dtype = try NumPyDType(descr)
        switch fields["fortran_order"] {
        case .bool(let value)?: fortranOrder = value
        case nil: fortranOrder = false
        default: throw ArchiveError.corrupt("The NumPy header's fortran_order isn't True or False")
        }
        guard case .tuple(let dims)? = fields["shape"] else {
            throw ArchiveError.corrupt("The NumPy header has no shape")
        }
        shape = try dims.map { dim in
            guard case .int(let value) = dim, value >= 0 else {
                throw ArchiveError.corrupt("The NumPy shape isn't a list of sizes")
            }
            return UInt64(value)
        }
    }
}

/// A NumPy dtype from an `.npy` header's `descr`.
public struct NumPyDType: Equatable, Sendable {
    /// Readable name: "float32", "int64, big-endian", "{x: float32, y: int8}".
    public var name: String
    /// Bytes per element; nil for object arrays.
    public var itemSize: UInt64?

    init(_ descr: PythonValue, depth: Int = 0) throws {
        guard depth < 8 else { throw ArchiveError.corrupt("The NumPy dtype is nested too deeply") }
        switch descr {
        case .string(let text):
            self = Self.simple(text)
        case .list(let fields):
            var names: [String] = []
            var total: UInt64? = 0
            for field in fields {
                guard case .tuple(let parts) = field, parts.count >= 2 else {
                    throw ArchiveError.corrupt("The NumPy dtype has a malformed field")
                }
                let fieldName: String
                switch parts[0] {
                case .string(let name): fieldName = name
                // (title, name) pairs.
                case .tuple(let pair) where pair.count == 2:
                    guard case .string(let name) = pair[1] else {
                        throw ArchiveError.corrupt("The NumPy dtype has a malformed field")
                    }
                    fieldName = name
                default: throw ArchiveError.corrupt("The NumPy dtype has a malformed field")
                }
                let type = try NumPyDType(parts[1], depth: depth + 1)
                var count: UInt64 = 1
                var shapeText = ""
                if parts.count >= 3 {
                    let dims: [PythonValue]
                    switch parts[2] {
                    case .tuple(let values): dims = values
                    case .int: dims = [parts[2]]
                    default: throw ArchiveError.corrupt("The NumPy dtype has a malformed field shape")
                    }
                    var sizes: [UInt64] = []
                    for dim in dims {
                        guard case .int(let value) = dim, value >= 0 else {
                            throw ArchiveError.corrupt("The NumPy dtype has a malformed field shape")
                        }
                        sizes.append(UInt64(value))
                    }
                    count = TensorFile.product(sizes) ?? 0
                    shapeText = "[" + sizes.map(String.init).joined(separator: ", ") + "]"
                }
                // NumPy names padding fields "" (or "f0" style when saved
                // unnamed); they add bytes but aren't worth naming.
                if !fieldName.isEmpty { names.append("\(fieldName): \(type.name)\(shapeText)") }
                if let current = total, let size = type.itemSize {
                    let (fieldSize, overflow1) = size.multipliedReportingOverflow(by: count)
                    let (sum, overflow2) = current.addingReportingOverflow(fieldSize)
                    total = overflow1 || overflow2 ? nil : sum
                } else {
                    total = nil
                }
            }
            name = "{" + names.joined(separator: ", ") + "}"
            itemSize = total
        default:
            throw ArchiveError.corrupt("The NumPy dtype isn't a type string or field list")
        }
    }

    init(name: String, itemSize: UInt64?) {
        self.name = name
        self.itemSize = itemSize
    }

    /// One array-protocol type string such as `<f4`, `|b1`, `<U12` or `<M8[ns]`.
    static func simple(_ descr: String) -> NumPyDType {
        var rest = Substring(descr)
        var bigEndian = false
        if let first = rest.first, "<>|=".contains(first) {
            bigEndian = first == ">"
            rest = rest.dropFirst()
        }
        guard let kind = rest.first else { return NumPyDType(name: descr, itemSize: nil) }
        rest = rest.dropFirst()
        var unit = ""
        if let open = rest.firstIndex(of: "["), rest.last == "]" {
            unit = String(rest[open...])
            rest = rest[..<open]
        }
        let digits = UInt64(rest)
        guard rest.isEmpty || digits != nil else { return NumPyDType(name: descr, itemSize: nil) }

        let name: String
        var size = digits
        switch (kind, digits) {
        case ("b", 1?): name = "bool"
        case ("i", let n?) where [1, 2, 4, 8].contains(n): name = "int\(n * 8)"
        case ("u", let n?) where [1, 2, 4, 8].contains(n): name = "uint\(n * 8)"
        case ("f", let n?) where [2, 4, 8, 12, 16].contains(n): name = "float\(n * 8)"
        case ("c", let n?) where [8, 16, 24, 32].contains(n): name = "complex\(n * 8)"
        case ("S", let n?), ("a", let n?): name = "S\(n)"
        case ("U", let n?):
            name = "U\(n)"
            let (bytes, overflow) = n.multipliedReportingOverflow(by: 4)
            size = overflow ? nil : bytes
        case ("V", let n?): name = "V\(n)"
        case ("O", _):
            name = "object"
            size = nil
        case ("M", 8?): name = "datetime64\(unit)"
        case ("m", 8?): name = "timedelta64\(unit)"
        default: return NumPyDType(name: descr, itemSize: digits)
        }
        let endianNote = bigEndian && (size ?? 0) > 1 && kind != "S" && kind != "a" && kind != "V"
        return NumPyDType(name: endianNote ? name + ", big-endian" : name, itemSize: size)
    }
}

/// The subset of Python literals NumPy writes in a header.
indirect enum PythonValue: Equatable, Sendable {
    case string(String)
    case int(Int64)
    case bool(Bool)
    case none
    case tuple([PythonValue])
    case list([PythonValue])
    case dict([(String, PythonValue)])

    static func == (a: PythonValue, b: PythonValue) -> Bool {
        switch (a, b) {
        case let (.string(x), .string(y)): return x == y
        case let (.int(x), .int(y)): return x == y
        case let (.bool(x), .bool(y)): return x == y
        case (.none, .none): return true
        case let (.tuple(x), .tuple(y)), let (.list(x), .list(y)): return x == y
        case let (.dict(x), .dict(y)):
            return x.count == y.count && zip(x, y).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        default: return false
        }
    }
}

/// Recursive-descent reader for `PythonValue`s. Bounded by the input and a
/// nesting limit, so hostile headers can only fail.
struct PythonLiteralParser {
    private let bytes: [UInt8]
    private var index = 0
    private var depth = 0
    private static let maxDepth = 32

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    private func fail(_ why: String = "The NumPy header is malformed") -> ArchiveError {
        .corrupt(why)
    }

    private mutating func skipSpace() {
        while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
    }

    private mutating func peek() -> UInt8? {
        skipSpace()
        return index < bytes.count ? bytes[index] : nil
    }

    private mutating func expect(_ byte: UInt8) throws {
        guard peek() == byte else { throw fail() }
        index += 1
    }

    mutating func parseValue() throws -> PythonValue {
        guard depth < Self.maxDepth else { throw fail("The NumPy header is nested too deeply") }
        depth += 1
        defer { depth -= 1 }
        guard let byte = peek() else { throw fail() }
        switch byte {
        case UInt8(ascii: "'"), UInt8(ascii: "\""):
            return .string(try parseString())
        case UInt8(ascii: "b"), UInt8(ascii: "u"):
            // b'...' and u'...' prefixes.
            if index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "'") || bytes[index + 1] == UInt8(ascii: "\"") {
                index += 1
                return .string(try parseString())
            }
            throw fail()
        case UInt8(ascii: "("):
            index += 1
            return .tuple(try parseItems(until: UInt8(ascii: ")")))
        case UInt8(ascii: "["):
            index += 1
            return .list(try parseItems(until: UInt8(ascii: "]")))
        case UInt8(ascii: "{"):
            index += 1
            return .dict(try parseDict())
        case UInt8(ascii: "-"), UInt8(ascii: "+"), UInt8(ascii: "0")...UInt8(ascii: "9"):
            return .int(try parseInt())
        default:
            for (word, value) in [("True", PythonValue.bool(true)), ("False", .bool(false)), ("None", .none)] {
                let utf8 = Array(word.utf8)
                if bytes[index...].starts(with: utf8) {
                    index += utf8.count
                    return value
                }
            }
            throw fail()
        }
    }

    private mutating func parseItems(until close: UInt8) throws -> [PythonValue] {
        var items: [PythonValue] = []
        while true {
            if peek() == close { index += 1; return items }
            items.append(try parseValue())
            switch peek() {
            case UInt8(ascii: ","): index += 1
            case close: index += 1; return items
            default: throw fail()
            }
        }
    }

    private mutating func parseDict() throws -> [(String, PythonValue)] {
        var pairs: [(String, PythonValue)] = []
        while true {
            if peek() == UInt8(ascii: "}") { index += 1; return pairs }
            guard case .string(let key) = try parseValue() else { throw fail("The NumPy header has a non-string key") }
            try expect(UInt8(ascii: ":"))
            pairs.append((key, try parseValue()))
            switch peek() {
            case UInt8(ascii: ","): index += 1
            case UInt8(ascii: "}"): index += 1; return pairs
            default: throw fail()
            }
        }
    }

    private mutating func parseString() throws -> String {
        let quote = bytes[index]
        index += 1
        var out: [UInt8] = []
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte == quote { return String(decoding: out, as: UTF8.self) }
            if byte == UInt8(ascii: "\\") {
                guard index < bytes.count else { break }
                let escaped = bytes[index]
                index += 1
                switch escaped {
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "\\"), UInt8(ascii: "'"), UInt8(ascii: "\""): out.append(escaped)
                default: out += [byte, escaped]
                }
            } else {
                out.append(byte)
            }
        }
        throw fail("The NumPy header has an unterminated string")
    }

    private mutating func parseInt() throws -> Int64 {
        var negative = false
        if bytes[index] == UInt8(ascii: "-") || bytes[index] == UInt8(ascii: "+") {
            negative = bytes[index] == UInt8(ascii: "-")
            index += 1
        }
        var value: Int64 = 0
        var digits = 0
        while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
            let (times10, o1) = value.multipliedReportingOverflow(by: 10)
            let (sum, o2) = times10.addingReportingOverflow(Int64(bytes[index] - UInt8(ascii: "0")))
            guard !o1, !o2 else { throw fail("The NumPy header has an impossibly large number") }
            value = sum
            digits += 1
            index += 1
        }
        // Python 2 longs: 3L.
        if index < bytes.count, bytes[index] == UInt8(ascii: "L") { index += 1 }
        guard digits > 0 else { throw fail() }
        return negative ? -value : value
    }
}
