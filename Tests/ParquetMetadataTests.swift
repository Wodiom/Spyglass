import XCTest
@testable import SpyglassKit

/// Thrift compact-protocol writer for building test input from readable
/// values. Struct fields are written in the order given.
private indirect enum TC {
    case bool(Bool)
    case i8(Int8)
    case i16(Int16)
    case i32(Int32)
    case i64(Int64)
    case double(Double)
    case binary([UInt8])
    case uuid([UInt8])
    /// Element type code, then the elements.
    case list(UInt8, [TC])
    case set(UInt8, [TC])
    /// Key and value type codes, then the pairs.
    case map(UInt8, UInt8, [(TC, TC)])
    case `struct`([(Int16, TC)])

    static func string(_ text: String) -> TC { .binary(Array(text.utf8)) }

    /// Element type codes for list, set and map headers.
    static let boolCode: UInt8 = 1, i8Code: UInt8 = 3, i32Code: UInt8 = 5, i64Code: UInt8 = 6
    static let binaryCode: UInt8 = 8, listCode: UInt8 = 9, structCode: UInt8 = 12

    /// The type code in a field header, where a bool's value lives too.
    var fieldCode: UInt8 {
        switch self {
        case .bool(let value): return value ? 1 : 2
        case .i8: return 3
        case .i16: return 4
        case .i32: return 5
        case .i64: return 6
        case .double: return 7
        case .binary: return 8
        case .list: return 9
        case .set: return 10
        case .map: return 11
        case .struct: return 12
        case .uuid: return 13
        }
    }

    /// The value's bytes; a bool here is a list element (one byte).
    var encoded: [UInt8] {
        switch self {
        case .bool(let value): return [value ? 1 : 2]
        case .i8(let value): return [UInt8(bitPattern: value)]
        case .i16(let value): return varint(zigzag(Int64(value)))
        case .i32(let value): return varint(zigzag(Int64(value)))
        case .i64(let value): return varint(zigzag(value))
        case .double(let value): return withUnsafeBytes(of: value.bitPattern.littleEndian, Array.init)
        case .binary(let bytes): return varint(UInt64(bytes.count)) + bytes
        case .uuid(let bytes): return bytes
        case .list(let type, let items), .set(let type, let items):
            let header = items.count < 15
                ? [UInt8(items.count) << 4 | type]
                : [0xF0 | type] + varint(UInt64(items.count))
            return header + items.flatMap(\.encoded)
        case .map(let keyType, let valueType, let pairs):
            guard !pairs.isEmpty else { return [0] }
            return varint(UInt64(pairs.count)) + [keyType << 4 | valueType]
                + pairs.flatMap { $0.0.encoded + $0.1.encoded }
        case .struct(let fields):
            var bytes: [UInt8] = []
            var lastID: Int16 = 0
            for (id, value) in fields {
                let delta = Int(id) - Int(lastID)
                if (1...15).contains(delta) {
                    bytes.append(UInt8(delta) << 4 | value.fieldCode)
                } else {
                    bytes.append(value.fieldCode)
                    bytes += varint(zigzag(Int64(id)))
                }
                if case .bool = value {} else { bytes += value.encoded }
                lastID = id
            }
            return bytes + [0]
        }
    }
}

private func zigzag(_ value: Int64) -> UInt64 {
    UInt64(bitPattern: (value << 1) ^ (value >> 63))
}

private func varint(_ value: UInt64) -> [UInt8] {
    var value = value
    var bytes: [UInt8] = []
    while value >= 0x80 {
        bytes.append(UInt8(value & 0x7F) | 0x80)
        value >>= 7
    }
    return bytes + [UInt8(value)]
}

private func le32(_ value: UInt32) -> [UInt8] {
    withUnsafeBytes(of: value.littleEndian, Array.init)
}

final class ThriftCompactReaderTests: XCTestCase {

    func testDecodesTheProtocolSpecsVarintExample() throws {
        // 50399 is DF 89 03 as a varint (the spec's example), and the zigzag
        // form of -25200. 0x15 is field 1, type i32.
        var reader = try ThriftCompactReader([0x15, 0xDF, 0x89, 0x03, 0x00])
        var value: Int32?
        try reader.readStruct { r, field in
            XCTAssertEqual(field.id, 1)
            XCTAssertEqual(field.type, .i32)
            value = try r.readI32(field.type)
        }
        XCTAssertEqual(value, -25_200)
        XCTAssertEqual(reader.offset, 5)
    }

    func testZigzagIntegersRoundTrip() throws {
        let values: [Int64] = [0, -1, 1, -2, 63, -64, 64, 300, -300,
                               Int64(Int32.max), Int64(Int32.min), .max, .min]
        let message = TC.struct(values.enumerated().map { (Int16($0.offset + 1), TC.i64($0.element)) })
        var reader = try ThriftCompactReader(message.encoded)
        var decoded: [Int64] = []
        try reader.readStruct { r, field in decoded.append(try r.readI64(field.type)) }
        XCTAssertEqual(decoded, values)
    }

    func testNarrowIntegersWidenAndOutOfRangeOnesThrow() throws {
        // i8 is a plain byte, i16 a zigzag varint; both read as i32. The
        // i64 that follows doesn't fit in one.
        let message = TC.struct([(1, .i8(-128)), (2, .i16(-1)), (3, .i64(1 << 40))])
        var reader = try ThriftCompactReader(message.encoded)
        var small: [Int32] = []
        XCTAssertThrowsError(try reader.readStruct { r, field in small.append(try r.readI32(field.type)) }) { error in
            XCTAssertEqual(error as? ThriftError, .outOfRange)
        }
        XCTAssertEqual(small, [-128, -1])
    }

    func testBoolFieldsCarryTheirValueInTheHeader() throws {
        var reader = try ThriftCompactReader([0x11, 0x12, 0x00])
        var values: [Bool] = []
        try reader.readStruct { r, field in values.append(try r.readBool(field)) }
        XCTAssertEqual(values, [true, false])
        XCTAssertEqual(reader.offset, 3)
    }

    func testFieldIDDeltasRestartInsideNestedStructs() throws {
        // Field 2 follows field 1's nested struct, whose last field is 3, so
        // it's written as a delta of 1 from the outer struct's field 1.
        // Field 300 is too far for a delta and takes the long form.
        let message = TC.struct([
            (1, .struct([(1, .i32(7)), (3, .i32(9))])),
            (2, .i32(5)),
            (300, .i32(6)),
        ])
        let bytes = message.encoded
        XCTAssertEqual(Array(bytes.prefix(2)), [0x1C, 0x15])
        XCTAssertEqual(Array(bytes[6...10]), [0x15, 0x0A, 0x05, 0xD8, 0x04])
        var reader = try ThriftCompactReader(bytes)
        var seen: [String] = []
        try reader.readStruct { r, field in
            if field.id == 1 {
                try r.readStruct(field.type) { r, inner in seen.append("1.\(inner.id)=\(try r.readI32(inner.type))") }
            } else {
                seen.append("\(field.id)=\(try r.readI32(field.type))")
            }
        }
        XCTAssertEqual(seen, ["1.1=7", "1.3=9", "2=5", "300=6"])
    }

    func testSkipsEveryKindOfFieldItDoesNotRead() throws {
        let message = TC.struct([
            (1, .bool(true)),
            (2, .i8(-5)),
            (3, .double(2.5)),
            (4, .string("skipped")),
            (5, .list(TC.i32Code, [.i32(1), .i32(-70_000)])),
            (6, .set(TC.binaryCode, [.string("a"), .string("b")])),
            (7, .map(TC.binaryCode, TC.i64Code, [(.string("k"), .i64(1)), (.string("l"), .i64(-1))])),
            (8, .map(TC.binaryCode, TC.binaryCode, [])),
            (9, .struct([
                (1, .list(TC.structCode, [.struct([(4, .bool(false))]), .struct([])])),
                (2, .uuid(Array(0..<16))),
            ])),
            (10, .list(TC.boolCode, [.bool(true), .bool(false), .bool(true)])),
            (11, .uuid(Array(repeating: 0xAB, count: 16))),
            (12, .list(TC.listCode, [.list(TC.i8Code, [.i8(1)]), .list(TC.i8Code, [])])),
            (13, .i16(-300)),
            (40, .i32(42)),
        ])
        var reader = try ThriftCompactReader(message.encoded)
        var answer: Int32?
        try reader.readStruct { r, field in
            if field.id == 40 { answer = try r.readI32(field.type) }
        }
        XCTAssertEqual(answer, 42)
        XCTAssertEqual(reader.offset, message.encoded.count)
    }

    func testListsOfFifteenOrMoreUseTheLongHeader() throws {
        let numbers = (0..<20).map { Int32($0) * 1_000 }
        let message = TC.struct([(1, .list(TC.i32Code, numbers.map(TC.i32)))])
        XCTAssertEqual(Array(message.encoded.prefix(3)), [0x19, 0xF5, 20])
        var reader = try ThriftCompactReader(message.encoded)
        var decoded: [Int32] = []
        try reader.readStruct { r, field in
            decoded = try r.readList(field.type) { r, type in try r.readI32(type) }
        }
        XCTAssertEqual(decoded, numbers)
    }

    func testTruncatedInputThrows() throws {
        let message = TC.struct([
            (1, .string("hello")),
            (2, .list(TC.structCode, [.struct([(1, .i64(123_456_789))])])),
            (3, .double(1)),
        ]).encoded
        for cut in 0..<message.count {
            var reader = try ThriftCompactReader(Array(message.prefix(cut)))
            XCTAssertThrowsError(try reader.readStruct { _, _ in }, "cut at \(cut)") { error in
                XCTAssertEqual(error as? ThriftError, .truncated, "cut at \(cut)")
            }
        }
    }

    func testLengthsAndCountsLargerThanTheInputThrow() throws {
        // A string claiming 1,000 bytes; a list claiming a million i32s.
        let inputs: [[UInt8]] = [
            [0x18, 0xE8, 0x07, 0x41],
            [0x19, 0xF5] + varint(1_000_000) + [0x02],
        ]
        for bytes in inputs {
            var reader = try ThriftCompactReader(bytes)
            XCTAssertThrowsError(try reader.readStruct { _, _ in }) { error in
                XCTAssertEqual(error as? ThriftError, .truncated)
            }
        }
    }

    func testMalformedHeadersThrow() throws {
        // Type codes 0 (only valid as the stop byte) and 14 don't exist.
        for header: UInt8 in [0x10, 0x1E] {
            var reader = try ThriftCompactReader([header, 0x00])
            XCTAssertThrowsError(try reader.readStruct { _, _ in }) { error in
                XCTAssertEqual(error as? ThriftError, .invalidType(header & 0x0F))
            }
        }
        // i64 varints that run past 64 bits: an eleventh byte, or a tenth
        // byte with more than the 64th bit in it.
        let overlong: [[UInt8]] = [
            [0x16] + Array(repeating: 0xFF, count: 10) + [0x01, 0x00],
            [0x16] + Array(repeating: 0xFF, count: 9) + [0x02, 0x00],
        ]
        for bytes in overlong {
            var reader = try ThriftCompactReader(bytes)
            XCTAssertThrowsError(try reader.readStruct { _, _ in }) { error in
                XCTAssertEqual(error as? ThriftError, .invalidVarint)
            }
        }
        // The largest value that fits still reads.
        var reader = try ThriftCompactReader([0x16] + Array(repeating: 0xFF, count: 9) + [0x01, 0x00])
        var value: Int64?
        try reader.readStruct { r, field in value = try r.readI64(field.type) }
        XCTAssertEqual(value, .min)
    }

    func testAFieldOfTheWrongTypeThrows() throws {
        let message = TC.struct([(1, .string("not a number"))])
        var reader = try ThriftCompactReader(message.encoded)
        XCTAssertThrowsError(try reader.readStruct { r, field in _ = try r.readI32(field.type) }) { error in
            XCTAssertEqual(error as? ThriftError, .unexpectedType(.binary))
        }
    }

    func testRefusesNestingDeeperThanTheLimit() throws {
        // 100 levels of field 1 holding a struct, then the stops.
        let bytes = Array(repeating: UInt8(0x1C), count: 100) + Array(repeating: UInt8(0x00), count: 101)
        var deep = try ThriftCompactReader(bytes, limits: .init(maxDepth: 64))
        XCTAssertThrowsError(try deep.readStruct { _, _ in }) { error in
            XCTAssertEqual(error as? ThriftError, .tooDeep)
        }
        var allowed = try ThriftCompactReader(bytes, limits: .init(maxDepth: 128))
        XCTAssertNoThrow(try allowed.readStruct { _, _ in })
        XCTAssertEqual(allowed.offset, bytes.count)
    }

    func testRefusesInputOverTheSizeLimitAndListsOverTheirCap() throws {
        XCTAssertThrowsError(try ThriftCompactReader([0, 0, 0], limits: .init(maxSize: 2))) { error in
            XCTAssertEqual(error as? ThriftError, .tooLarge)
        }
        let message = TC.struct([(1, .list(TC.i32Code, [.i32(1), .i32(2), .i32(3)]))])
        var reader = try ThriftCompactReader(message.encoded)
        XCTAssertThrowsError(try reader.readStruct { r, field in
            _ = try r.readList(field.type, maxCount: 2) { r, type in try r.readI32(type) }
        }) { error in
            XCTAssertEqual(error as? ThriftError, .tooLarge)
        }
    }
}

// MARK: - Parquet

/// parquet.thrift enum values.
private enum PQ {
    static let int32: Int32 = 1, int64: Int32 = 2, byteArray: Int32 = 6, fixedLenByteArray: Int32 = 7
    static let required: Int32 = 0, optional: Int32 = 1, repeated: Int32 = 2
    static let utf8: Int32 = 0, list: Int32 = 3, decimal: Int32 = 5
    static let snappy: Int32 = 1, zstd: Int32 = 6
    static let plain: Int32 = 0, rle: Int32 = 3, rleDictionary: Int32 = 8
}

/// `LogicalType` union members.
private enum Logical {
    static let string = TC.struct([(1, .struct([]))])
    static let list = TC.struct([(3, .struct([]))])
    static func decimal(precision: Int32, scale: Int32) -> TC {
        .struct([(5, .struct([(1, .i32(scale)), (2, .i32(precision))]))])
    }
    /// `unit` is the `TimeUnit` member: 1 millis, 2 micros, 3 nanos.
    static func timestamp(utc: Bool, unit: Int16) -> TC {
        .struct([(8, .struct([(1, .bool(utc)), (2, .struct([(unit, .struct([]))]))]))])
    }
}

private func schemaElement(_ name: String?, type: Int32? = nil, length: Int32? = nil, repetition: Int32? = nil,
                           children: Int32? = nil, converted: Int32? = nil, scale: Int32? = nil,
                           precision: Int32? = nil, fieldID: Int32? = nil, logical: TC? = nil) -> TC {
    var fields: [(Int16, TC)] = []
    if let type { fields.append((1, .i32(type))) }
    if let length { fields.append((2, .i32(length))) }
    if let repetition { fields.append((3, .i32(repetition))) }
    if let name { fields.append((4, .string(name))) }
    if let children { fields.append((5, .i32(children))) }
    if let converted { fields.append((6, .i32(converted))) }
    if let scale { fields.append((7, .i32(scale))) }
    if let precision { fields.append((8, .i32(precision))) }
    if let fieldID { fields.append((9, .i32(fieldID))) }
    if let logical { fields.append((10, logical)) }
    return .struct(fields)
}

private func leaf(_ name: String) -> TC {
    schemaElement(name, type: PQ.int64, repetition: PQ.required)
}

/// A column chunk with its metadata inline. Statistics, when there's a
/// null count, also carry min and max values the reader skips.
private func columnChunk(type: Int32, path: [String], codec: Int32, values: Int64,
                         uncompressed: Int64, compressed: Int64, nulls: Int64?,
                         encodings: [Int32] = [PQ.plain, PQ.rle]) -> TC {
    var fields: [(Int16, TC)] = [
        (1, .i32(type)),
        (2, .list(TC.i32Code, encodings.map(TC.i32))),
        (3, .list(TC.binaryCode, path.map(TC.string))),
        (4, .i32(codec)),
        (5, .i64(values)),
        (6, .i64(uncompressed)),
        (7, .i64(compressed)),
        (9, .i64(4)),
    ]
    if let nulls {
        fields.append((12, .struct([(1, .binary([9])), (3, .i64(nulls)), (5, .binary([1, 2])), (6, .binary([0]))])))
    }
    fields.append((13, .list(TC.structCode, [.struct([(1, .i32(0)), (2, .i32(PQ.plain)), (3, .i32(1))])])))
    return .struct([(2, .i64(0)), (3, .struct(fields))])
}

private func rowGroup(rows: Int64, _ chunks: [TC]) -> TC {
    .struct([(1, .list(TC.structCode, chunks)), (2, .i64(1_000)), (3, .i64(rows)), (5, .i64(4)), (7, .i16(0))])
}

private func fileMetaData(schema: [TC], rows: Int64 = 0, rowGroups: [TC] = [],
                          keyValues: [(String, String?)] = [], createdBy: String? = nil) -> TC {
    var fields: [(Int16, TC)] = [
        (1, .i32(2)),
        (2, .list(TC.structCode, schema)),
        (3, .i64(rows)),
        (4, .list(TC.structCode, rowGroups)),
    ]
    if !keyValues.isEmpty {
        fields.append((5, .list(TC.structCode, keyValues.map { key, value -> TC in
            var entry: [(Int16, TC)] = [(1, .string(key))]
            if let value { entry.append((2, .string(value))) }
            return .struct(entry)
        })))
    }
    if let createdBy { fields.append((6, .string(createdBy))) }
    // Column orders: one TYPE_ORDER union per leaf, skipped.
    fields.append((7, .list(TC.structCode, [.struct([(1, .struct([]))])])))
    return .struct(fields)
}

final class ParquetMetadataTests: XCTestCase {

    /// An int, a string, a timestamp, a decimal and a list of strings, in
    /// two row groups. The second row group has no statistics for `price`.
    private func sampleFooter() -> TC {
        let schema = [
            schemaElement("schema", children: 5),
            schemaElement("id", type: PQ.int64, repetition: PQ.required, fieldID: 1),
            schemaElement("name", type: PQ.byteArray, repetition: PQ.optional, converted: PQ.utf8,
                          logical: Logical.string),
            schemaElement("created", type: PQ.int64, repetition: PQ.optional,
                          logical: Logical.timestamp(utc: true, unit: 2)),
            schemaElement("price", type: PQ.fixedLenByteArray, length: 16, repetition: PQ.optional,
                          converted: PQ.decimal, scale: 4, precision: 38,
                          logical: Logical.decimal(precision: 38, scale: 4)),
            schemaElement("tags", repetition: PQ.optional, children: 1, converted: PQ.list, logical: Logical.list),
            schemaElement("list", repetition: PQ.repeated, children: 1),
            schemaElement("element", type: PQ.byteArray, repetition: PQ.optional, converted: PQ.utf8,
                          logical: Logical.string),
        ]
        let first = rowGroup(rows: 3, [
            columnChunk(type: PQ.int64, path: ["id"], codec: PQ.snappy, values: 3,
                        uncompressed: 100, compressed: 50, nulls: 0),
            columnChunk(type: PQ.byteArray, path: ["name"], codec: PQ.snappy, values: 3,
                        uncompressed: 200, compressed: 120, nulls: 1),
            columnChunk(type: PQ.int64, path: ["created"], codec: PQ.zstd, values: 3,
                        uncompressed: 300, compressed: 90, nulls: 0),
            columnChunk(type: PQ.fixedLenByteArray, path: ["price"], codec: PQ.snappy, values: 3,
                        uncompressed: 400, compressed: 300, nulls: 2),
            columnChunk(type: PQ.byteArray, path: ["tags", "list", "element"], codec: PQ.snappy, values: 5,
                        uncompressed: 500, compressed: 250, nulls: 3),
        ])
        let second = rowGroup(rows: 2, [
            columnChunk(type: PQ.int64, path: ["id"], codec: PQ.snappy, values: 2,
                        uncompressed: 10, compressed: 5, nulls: 0),
            columnChunk(type: PQ.byteArray, path: ["name"], codec: PQ.snappy, values: 2,
                        uncompressed: 20, compressed: 12, nulls: 0,
                        encodings: [PQ.rleDictionary, PQ.plain, PQ.rle]),
            columnChunk(type: PQ.int64, path: ["created"], codec: PQ.zstd, values: 2,
                        uncompressed: 30, compressed: 9, nulls: 1),
            columnChunk(type: PQ.fixedLenByteArray, path: ["price"], codec: PQ.snappy, values: 2,
                        uncompressed: 40, compressed: 30, nulls: nil),
            columnChunk(type: PQ.byteArray, path: ["tags", "list", "element"], codec: PQ.snappy, values: 2,
                        uncompressed: 50, compressed: 25, nulls: 0),
        ])
        return fileMetaData(schema: schema, rows: 5, rowGroups: [first, second],
                            keyValues: [("pandas", "{\"columns\": []}"), ("empty", nil)],
                            createdBy: "parquet-cpp-arrow version 15.0.0")
    }

    private func parse(_ footer: TC, limits: ParquetMetadata.Limits = .standard) throws -> ParquetMetadata {
        try ParquetMetadata.parse(footer: footer.encoded, limits: limits)
    }

    private func assertMalformed(_ footer: TC, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try parse(footer), file: file, line: line) { error in
            guard case ParquetError.malformed = error else {
                return XCTFail("expected malformed, got \(error)", file: file, line: line)
            }
        }
    }

    // MARK: - Footer

    func testDecodesTheFileMetadata() throws {
        let metadata = try parse(sampleFooter())
        XCTAssertEqual(metadata.version, 2)
        XCTAssertEqual(metadata.rowCount, 5)
        XCTAssertEqual(metadata.rowGroups.map(\.rowCount), [3, 2])
        XCTAssertEqual(metadata.rowGroups.map(\.totalByteSize), [1_000, 1_000])
        XCTAssertEqual(metadata.columnCount, 5)
        XCTAssertEqual(metadata.createdBy, "parquet-cpp-arrow version 15.0.0")
        XCTAssertEqual(metadata.keyValueMetadata, [
            ParquetKeyValue(key: "pandas", value: "{\"columns\": []}"),
            ParquetKeyValue(key: "empty", value: nil),
        ])

        let name = try XCTUnwrap(metadata.rowGroups[0].columns[1].metadata)
        XCTAssertEqual(name.type.name, "BYTE_ARRAY")
        XCTAssertEqual(name.encodings.map(\.name), ["PLAIN", "RLE"])
        XCTAssertEqual(name.path, ["name"])
        XCTAssertEqual(name.codec.name, "SNAPPY")
        XCTAssertEqual(name.valueCount, 3)
        XCTAssertEqual(name.uncompressedSize, 200)
        XCTAssertEqual(name.compressedSize, 120)
        XCTAssertEqual(name.nullCount, 1)
        XCTAssertNil(metadata.rowGroups[1].columns[3].metadata?.nullCount)
        XCTAssertEqual(metadata.rowGroups[1].columns[1].metadata?.encodings.map(\.name),
                       ["RLE_DICTIONARY", "PLAIN", "RLE"])
        XCTAssertEqual(metadata.rowGroups[0].columns[4].metadata?.path, ["tags", "list", "element"])
    }

    func testFlattensTheSchemaTree() throws {
        let metadata = try parse(sampleFooter())
        XCTAssertEqual(metadata.fields.map(\.element.name),
                       ["id", "name", "created", "price", "tags", "list", "element"])
        XCTAssertEqual(metadata.fields.map(\.depth), [0, 0, 0, 0, 0, 1, 2])
        XCTAssertEqual(metadata.fields.map(\.parent), [nil, nil, nil, nil, nil, 4, 5])
        XCTAssertEqual(metadata.fields.map(\.isLeaf), [true, true, true, true, false, false, true])
        XCTAssertEqual(metadata.fields.map(\.columns), [0..<1, 1..<2, 2..<3, 3..<4, 4..<5, 4..<5, 4..<5])
        XCTAssertEqual(metadata.fields.map { $0.element.repetition?.name }, [
            "REQUIRED", "OPTIONAL", "OPTIONAL", "OPTIONAL", "OPTIONAL", "REPEATED", "OPTIONAL",
        ])
        XCTAssertEqual(metadata.fields[0].element.fieldID, 1)
        XCTAssertEqual(metadata.fields.map(\.element.typeDescription), [
            "INT64",
            "BYTE_ARRAY · STRING",
            "INT64 · TIMESTAMP(MICROS, UTC)",
            "FIXED_LEN_BYTE_ARRAY(16) · DECIMAL(38,4)",
            "group · LIST",
            "group",
            "BYTE_ARRAY · STRING",
        ])
    }

    func testGroupsWithoutLeavesAndDeeperNesting() throws {
        // a, b { c, d { e } }, empty {}, f
        let metadata = try parse(fileMetaData(schema: [
            schemaElement("schema", children: 4),
            leaf("a"),
            schemaElement("b", repetition: PQ.optional, children: 2),
            leaf("c"),
            schemaElement("d", repetition: PQ.required, children: 1),
            leaf("e"),
            schemaElement("empty", repetition: PQ.optional, children: 0),
            leaf("f"),
        ]))
        XCTAssertEqual(metadata.fields.map(\.element.name), ["a", "b", "c", "d", "e", "empty", "f"])
        XCTAssertEqual(metadata.fields.map(\.depth), [0, 0, 1, 1, 2, 0, 0])
        XCTAssertEqual(metadata.fields.map(\.parent), [nil, nil, 1, 1, 3, nil, nil])
        XCTAssertEqual(metadata.fields.map(\.columns), [0..<1, 1..<3, 1..<2, 2..<3, 2..<3, 3..<3, 3..<4])
        XCTAssertEqual(metadata.columnCount, 4)
    }

    func testAddsUpEachColumnOverTheRowGroups() throws {
        let metadata = try parse(sampleFooter())
        let totals = metadata.columnTotals()
        XCTAssertEqual(totals.map(\.compressedSize), [55, 132, 99, 330, 275])
        XCTAssertEqual(totals.map(\.uncompressedSize), [110, 220, 330, 440, 550])
        // `price` has no null count in the second row group, so its total is unknown.
        XCTAssertEqual(totals.map(\.nullCount), [0, 1, 1, nil, 3])
        XCTAssertEqual(totals.map { $0.encodings.map(\.name) }, [
            ["PLAIN", "RLE"], ["PLAIN", "RLE", "RLE_DICTIONARY"], ["PLAIN", "RLE"], ["PLAIN", "RLE"], ["PLAIN", "RLE"],
        ])
        XCTAssertEqual(metadata.compressedSize, 891)
        XCTAssertEqual(metadata.uncompressedSize, 1_650)
        XCTAssertEqual(metadata.codecs.map(\.name), ["SNAPPY", "ZSTD"])
    }

    func testColumnsWithoutMetadataHaveNoTotals() throws {
        // A chunk encrypted with its own key has no plaintext metadata.
        let metadata = try parse(fileMetaData(schema: [schemaElement("schema", children: 1), leaf("secret")],
                                              rows: 1, rowGroups: [rowGroup(rows: 1, [.struct([(2, .i64(0))])])]))
        XCTAssertNil(metadata.rowGroups[0].columns[0].metadata)
        XCTAssertEqual(metadata.columnTotals(), [ParquetMetadata.ColumnTotals()])
        XCTAssertEqual(metadata.compressedSize, 0)
        XCTAssertEqual(metadata.codecs, [])
    }

    // MARK: - Types

    func testDescribesTypesFromLogicalOrConvertedAnnotations() {
        func describe(_ type: Int32?, length: Int32? = nil, converted: Int32? = nil, scale: Int32? = nil,
                      precision: Int32? = nil, logical: ParquetLogicalType? = nil) -> String {
            ParquetSchemaElement(name: "x", type: type.map(ParquetPhysicalType.init(rawValue:)), typeLength: length,
                                 convertedType: converted.map(ParquetConvertedType.init(rawValue:)),
                                 scale: scale, precision: precision, logicalType: logical).typeDescription
        }
        XCTAssertEqual(describe(PQ.int64, logical: .timestamp(.nanos, adjustedToUTC: false)),
                       "INT64 · TIMESTAMP(NANOS, local)")
        XCTAssertEqual(describe(PQ.int32, logical: .time(.millis, adjustedToUTC: true)), "INT32 · TIME(MILLIS, UTC)")
        XCTAssertEqual(describe(PQ.int32, logical: .integer(bitWidth: 8, signed: false)), "INT32 · INT(8, unsigned)")
        XCTAssertEqual(describe(PQ.int64, logical: .timestamp(nil, adjustedToUTC: true)), "INT64 · TIMESTAMP(UTC)")
        // Older files only have converted types.
        XCTAssertEqual(describe(PQ.int32, converted: 6), "INT32 · DATE")
        XCTAssertEqual(describe(PQ.byteArray, converted: PQ.utf8), "BYTE_ARRAY · UTF8")
        XCTAssertEqual(describe(PQ.int32, converted: PQ.decimal, scale: 2, precision: 9), "INT32 · DECIMAL(9,2)")
        XCTAssertEqual(describe(PQ.int64, converted: 9), "INT64 · TIMESTAMP_MILLIS")
        // A logical type newer than the reader falls back to the converted type.
        XCTAssertEqual(describe(PQ.int64, converted: 9, logical: .unrecognized(30)), "INT64 · TIMESTAMP_MILLIS")
        XCTAssertEqual(describe(PQ.byteArray, logical: .unrecognized(30)), "BYTE_ARRAY · LogicalType(30)")
        XCTAssertEqual(describe(nil), "group")
        XCTAssertEqual(describe(PQ.fixedLenByteArray), "FIXED_LEN_BYTE_ARRAY")
        XCTAssertEqual(describe(9), "Type(9)")
        XCTAssertEqual(describe(PQ.byteArray, converted: 40), "BYTE_ARRAY · ConvertedType(40)")
    }

    func testDecodesEveryLogicalType() throws {
        let cases: [(TC, String)] = [
            (.struct([(2, .struct([]))]), "MAP"),
            (.struct([(4, .struct([]))]), "ENUM"),
            (.struct([(6, .struct([]))]), "DATE"),
            (.struct([(7, .struct([(1, .bool(false)), (2, .struct([(1, .struct([]))]))]))]), "TIME(MILLIS, local)"),
            (Logical.timestamp(utc: true, unit: 3), "TIMESTAMP(NANOS, UTC)"),
            (.struct([(10, .struct([(1, .i8(16)), (2, .bool(true))]))]), "INT(16, signed)"),
            (.struct([(11, .struct([]))]), "UNKNOWN"),
            (.struct([(12, .struct([]))]), "JSON"),
            (.struct([(13, .struct([]))]), "BSON"),
            (.struct([(14, .struct([]))]), "UUID"),
            (.struct([(15, .struct([]))]), "FLOAT16"),
            (.struct([(16, .struct([(1, .i8(1))]))]), "VARIANT"),
            (.struct([(17, .struct([(1, .string("OGC:CRS84"))]))]), "GEOMETRY"),
            (.struct([(18, .struct([(2, .i32(1))]))]), "GEOGRAPHY"),
            (.struct([(19, .struct([]))]), "FILE"),
            (.struct([(25, .struct([]))]), "LogicalType(25)"),
        ]
        let schema = [schemaElement("schema", children: Int32(cases.count))]
            + cases.enumerated().map { schemaElement("c\($0.offset)", type: PQ.byteArray, logical: $0.element.0) }
        let metadata = try parse(fileMetaData(schema: schema))
        XCTAssertEqual(metadata.fields.map { $0.element.logicalType?.description }, cases.map(\.1))
        XCTAssertEqual(metadata.fields[5].element.logicalType, .integer(bitWidth: 16, signed: true))
    }

    // MARK: - Malformed footers

    func testMalformedSchemasThrow() {
        // No elements at all.
        assertMalformed(fileMetaData(schema: []))
        // The root promises three fields; two follow.
        assertMalformed(fileMetaData(schema: [schemaElement("schema", children: 3), leaf("a"), leaf("b")]))
        // An element left over after the root's one field.
        assertMalformed(fileMetaData(schema: [schemaElement("schema", children: 1), leaf("a"), leaf("b")]))
        // A negative child count.
        assertMalformed(fileMetaData(schema: [schemaElement("schema", children: 1),
                                              schemaElement("g", children: -1)]))
        // A schema element without its required name.
        assertMalformed(fileMetaData(schema: [schemaElement("schema", children: 1), schemaElement(nil, type: PQ.int64)]))
    }

    func testSchemaNestingDeeperThanTheLimitThrows() {
        let depth = 70
        let schema = [schemaElement("schema", children: 1)]
            + (0..<depth).map { schemaElement("g\($0)", repetition: PQ.optional, children: 1) }
            + [leaf("x")]
        assertMalformed(fileMetaData(schema: schema))
    }

    func testMissingRequiredFieldsThrow() {
        // FileMetaData without num_rows.
        assertMalformed(.struct([
            (1, .i32(1)),
            (2, .list(TC.structCode, [schemaElement("schema", children: 0)])),
            (4, .list(TC.structCode, [])),
        ]))
        // ColumnMetaData without its codec.
        let chunk = TC.struct([(3, .struct([
            (1, .i32(PQ.int64)), (2, .list(TC.i32Code, [.i32(0)])), (3, .list(TC.binaryCode, [.string("a")])),
            (5, .i64(1)), (6, .i64(1)), (7, .i64(1)),
        ]))])
        assertMalformed(fileMetaData(schema: [schemaElement("schema", children: 1), leaf("a")],
                                     rows: 1, rowGroups: [rowGroup(rows: 1, [chunk])]))
        // A decimal without its precision.
        assertMalformed(fileMetaData(schema: [
            schemaElement("schema", children: 1),
            schemaElement("d", type: PQ.int32, logical: .struct([(5, .struct([(1, .i32(2))]))])),
        ]))
    }

    func testTruncatedFootersThrow() {
        let footer = sampleFooter().encoded
        for cut in stride(from: 0, to: footer.count, by: 7) {
            XCTAssertThrowsError(try ParquetMetadata.parse(footer: Array(footer.prefix(cut))), "cut at \(cut)")
        }
    }

    func testRefusesMoreSchemaElementsOrColumnChunksThanTheLimits() throws {
        let footer = sampleFooter()
        XCTAssertNoThrow(try parse(footer, limits: .init(maxSchemaElements: 8, maxColumnChunks: 10)))
        for limits in [ParquetMetadata.Limits(maxSchemaElements: 7), ParquetMetadata.Limits(maxColumnChunks: 9)] {
            XCTAssertThrowsError(try parse(footer, limits: limits)) { error in
                XCTAssertEqual(error as? ParquetError, .tooLarge)
            }
        }
    }

    func testRefusesAChunkListingMoreEncodingsThanTheFormatHas() {
        let chunk = columnChunk(type: PQ.int64, path: ["a"], codec: PQ.snappy, values: 1, uncompressed: 1,
                                compressed: 1, nulls: nil, encodings: Array(repeating: PQ.plain, count: 17))
        let footer = fileMetaData(schema: [schemaElement("schema", children: 1), leaf("a")],
                                  rows: 1, rowGroups: [rowGroup(rows: 1, [chunk])])
        XCTAssertThrowsError(try parse(footer)) { error in
            XCTAssertEqual(error as? ParquetError, .tooLarge)
        }
    }

    // MARK: - Files

    private func temporaryFile(_ bytes: [UInt8]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ParquetMetadataTests-\(UUID().uuidString).parquet")
        try Data(bytes).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// `PAR1`, the data, the footer, its length and the trailing magic.
    private func parquetFile(footer: [UInt8], data: [UInt8] = [1, 2, 3], trailer: String = "PAR1") -> [UInt8] {
        Array("PAR1".utf8) + data + footer + le32(UInt32(footer.count)) + Array(trailer.utf8)
    }

    func testReadsTheFooterFromTheEndOfTheFile() throws {
        let footer = sampleFooter().encoded
        let url = try temporaryFile(parquetFile(footer: footer, data: Array(repeating: 0xEE, count: 100_000)))
        XCTAssertEqual(try ParquetMetadata.read(at: url), try ParquetMetadata.parse(footer: footer))
    }

    func testRejectsFilesThatAreNotParquet() throws {
        let file = parquetFile(footer: sampleFooter().encoded)
        let cases: [([UInt8], ParquetError)] = [
            (Array("just some text, not parquet at all".utf8), .notParquet),
            (Array("PAR1PAR1".utf8), .notParquet),
            (Array("XXXX".utf8) + file.dropFirst(4), .notParquet),
            (Array(file.dropLast(4)) + Array("PAR2".utf8), .notParquet),
            (Array("PARE".utf8) + parquetFile(footer: [1, 2, 3], trailer: "PARE").dropFirst(4), .encryptedFooter),
        ]
        for (bytes, expected) in cases {
            let url = try temporaryFile(bytes)
            XCTAssertThrowsError(try ParquetMetadata.read(at: url)) { error in
                XCTAssertEqual(error as? ParquetError, expected)
            }
        }
    }

    func testRejectsAFooterLengthLongerThanTheFile() throws {
        var bytes = parquetFile(footer: sampleFooter().encoded)
        bytes.replaceSubrange((bytes.count - 8)..<(bytes.count - 4), with: le32(UInt32(bytes.count - 11)))
        let url = try temporaryFile(bytes)
        XCTAssertThrowsError(try ParquetMetadata.read(at: url)) { error in
            guard case ParquetError.malformed = error else { return XCTFail("\(error)") }
        }
    }

    func testRefusesFootersOverTheSizeCap() throws {
        let footer = sampleFooter().encoded
        let url = try temporaryFile(parquetFile(footer: footer))
        XCTAssertThrowsError(try ParquetMetadata.read(at: url, limits: .init(maxFooterSize: footer.count - 1))) { error in
            XCTAssertEqual(error as? ParquetError, .tooLarge)
        }
        XCTAssertNoThrow(try ParquetMetadata.read(at: url, limits: .init(maxFooterSize: footer.count)))
    }

    func testUnreadableFileThrows() {
        let missing = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).parquet")
        XCTAssertThrowsError(try ParquetMetadata.read(at: missing)) { error in
            XCTAssertEqual(error as? ParquetError, .unreadable)
        }
    }

    func testReadsTheSampleFixture() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("samples/formats/sample.parquet")
        let metadata = try ParquetMetadata.read(at: url)
        XCTAssertEqual(metadata.version, 2)
        XCTAssertEqual(metadata.rowCount, 6)
        XCTAssertEqual(metadata.rowGroups.map(\.rowCount), [4, 2])
        XCTAssertEqual(metadata.columnCount, 5)
        XCTAssertEqual(metadata.createdBy, "spyglass-sample version 1.0.0")
        XCTAssertEqual(metadata.keyValueMetadata.map(\.key), ["origin", "schema.json"])
        XCTAssertEqual(metadata.fields.map(\.element.name), ["id", "name", "joined", "balance", "tags", "list", "element"])
        XCTAssertEqual(metadata.fields.map(\.element.typeDescription), [
            "INT64",
            "BYTE_ARRAY · STRING",
            "INT64 · TIMESTAMP(MICROS, UTC)",
            "FIXED_LEN_BYTE_ARRAY(16) · DECIMAL(38,4)",
            "group · LIST",
            "group",
            "BYTE_ARRAY · STRING",
        ])
        XCTAssertEqual(metadata.codecs.map(\.name), ["UNCOMPRESSED", "GZIP"])
        // The sizes pyarrow reports for the same file.
        let totals = metadata.columnTotals()
        XCTAssertEqual(totals.map(\.compressedSize), [82, 126, 84, 130, 154])
        XCTAssertEqual(totals.map(\.uncompressedSize), [82, 94, 84, 130, 129])
        // The second row group keeps no statistics for the tags.
        XCTAssertEqual(totals.map(\.nullCount), [0, 1, 2, 1, nil])
        XCTAssertEqual(totals.map { $0.encodings.map(\.name) }, [["PLAIN"]] + Array(repeating: ["PLAIN", "RLE"], count: 4))
        XCTAssertEqual(metadata.compressedSize, 576)
        XCTAssertEqual(metadata.uncompressedSize, 519)
    }
}
