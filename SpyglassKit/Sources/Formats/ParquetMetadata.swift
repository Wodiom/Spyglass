import Foundation

/// What a Parquet file's footer says: the schema, the row groups and their
/// column chunks, and key-value metadata. Only the footer is read, never the
/// row data, so a file of any size reads as fast as its footer.
public struct ParquetMetadata: Equatable, Sendable {
    /// The format version the writer followed, 1 or 2.
    public var version: Int32
    /// The schema's fields depth first, without its root.
    public var fields: [ParquetField]
    /// Leaf fields: the columns that hold values.
    public var columnCount: Int
    public var rowCount: Int64
    public var rowGroups: [ParquetRowGroup]
    public var keyValueMetadata: [ParquetKeyValue]
    /// The library that wrote the file, such as "parquet-cpp-arrow version 15.0.0".
    public var createdBy: String?
}

/// One node of the schema tree.
public struct ParquetField: Equatable, Sendable {
    public var element: ParquetSchemaElement
    /// 0 for a top-level field.
    public var depth: Int
    /// The index in `ParquetMetadata.fields` of the group this field is in;
    /// nil at the top level. Parents come before their children.
    public var parent: Int?
    /// The leaf columns under this field, or its own column for a leaf.
    /// Leaves are numbered in schema order, which is the order every row
    /// group lists its column chunks in.
    public var columns: Range<Int>
    public var isLeaf: Bool
}

/// `SchemaElement` in parquet.thrift.
public struct ParquetSchemaElement: Equatable, Sendable {
    public var name: String
    /// nil for a group.
    public var type: ParquetPhysicalType?
    /// The size of a `FIXED_LEN_BYTE_ARRAY` value.
    public var typeLength: Int32?
    /// nil for the root.
    public var repetition: ParquetRepetition?
    /// Set for groups.
    public var childCount: Int32?
    /// The annotation older writers use instead of `logicalType`.
    public var convertedType: ParquetConvertedType?
    /// A converted `DECIMAL`'s scale and precision.
    public var scale: Int32?
    public var precision: Int32?
    public var fieldID: Int32?
    public var logicalType: ParquetLogicalType?

    public init(name: String, type: ParquetPhysicalType? = nil, typeLength: Int32? = nil,
                repetition: ParquetRepetition? = nil, childCount: Int32? = nil,
                convertedType: ParquetConvertedType? = nil, scale: Int32? = nil, precision: Int32? = nil,
                fieldID: Int32? = nil, logicalType: ParquetLogicalType? = nil) {
        self.name = name
        self.type = type
        self.typeLength = typeLength
        self.repetition = repetition
        self.childCount = childCount
        self.convertedType = convertedType
        self.scale = scale
        self.precision = precision
        self.fieldID = fieldID
        self.logicalType = logicalType
    }
}

public struct ParquetRowGroup: Equatable, Sendable {
    /// One chunk per leaf column, in schema order.
    public var columns: [ParquetColumnChunk]
    /// The uncompressed size of the row group's column data.
    public var totalByteSize: Int64
    public var rowCount: Int64
}

public struct ParquetColumnChunk: Equatable, Sendable {
    /// nil when the chunk is encrypted with its own key.
    public var metadata: ParquetColumnMetadata?
}

/// `ColumnMetaData` in parquet.thrift, with the null count from its
/// statistics.
public struct ParquetColumnMetadata: Equatable, Sendable {
    public var type: ParquetPhysicalType
    public var encodings: [ParquetEncoding]
    /// Names from the top-level field down to the leaf.
    public var path: [String]
    public var codec: ParquetCodec
    /// Values in the chunk, nulls and repeated values included.
    public var valueCount: Int64
    /// Both sizes include the page headers.
    public var uncompressedSize: Int64
    public var compressedSize: Int64
    /// nil when the writer kept no statistics, or left this one out.
    public var nullCount: Int64?
}

public struct ParquetKeyValue: Equatable, Sendable {
    public var key: String
    public var value: String?

    public init(key: String, value: String?) {
        self.key = key
        self.value = value
    }
}

// MARK: - Enums

/// parquet.thrift's enums are kept as their numbers, so a value newer than
/// this reader still shows (as "Type(9)") instead of failing the file.
private func enumName(_ value: Int32, _ names: [String], thriftEnum: String) -> String {
    names.indices.contains(Int(value)) && !names[Int(value)].isEmpty ? names[Int(value)] : "\(thriftEnum)(\(value))"
}

/// `Type`: how values are stored.
public struct ParquetPhysicalType: Hashable, Sendable {
    public var rawValue: Int32
    public init(rawValue: Int32) { self.rawValue = rawValue }

    public static let fixedLenByteArray = ParquetPhysicalType(rawValue: 7)

    private static let names = ["BOOLEAN", "INT32", "INT64", "INT96", "FLOAT", "DOUBLE", "BYTE_ARRAY",
                                "FIXED_LEN_BYTE_ARRAY"]
    public var name: String { enumName(rawValue, Self.names, thriftEnum: "Type") }
}

/// `FieldRepetitionType`.
public struct ParquetRepetition: Hashable, Sendable {
    public var rawValue: Int32
    public init(rawValue: Int32) { self.rawValue = rawValue }

    private static let names = ["REQUIRED", "OPTIONAL", "REPEATED"]
    public var name: String { enumName(rawValue, Self.names, thriftEnum: "FieldRepetitionType") }
}

/// `ConvertedType`, the annotations that came before logical types.
public struct ParquetConvertedType: Hashable, Sendable {
    public var rawValue: Int32
    public init(rawValue: Int32) { self.rawValue = rawValue }

    public static let decimal = ParquetConvertedType(rawValue: 5)

    private static let names = ["UTF8", "MAP", "MAP_KEY_VALUE", "LIST", "ENUM", "DECIMAL", "DATE", "TIME_MILLIS",
                                "TIME_MICROS", "TIMESTAMP_MILLIS", "TIMESTAMP_MICROS", "UINT_8", "UINT_16", "UINT_32",
                                "UINT_64", "INT_8", "INT_16", "INT_32", "INT_64", "JSON", "BSON", "INTERVAL"]
    public var name: String { enumName(rawValue, Self.names, thriftEnum: "ConvertedType") }
}

/// `CompressionCodec`.
public struct ParquetCodec: Hashable, Sendable {
    public var rawValue: Int32
    public init(rawValue: Int32) { self.rawValue = rawValue }

    private static let names = ["UNCOMPRESSED", "SNAPPY", "GZIP", "LZO", "BROTLI", "LZ4", "ZSTD", "LZ4_RAW"]
    public var name: String { enumName(rawValue, Self.names, thriftEnum: "CompressionCodec") }
}

/// `Encoding`. Value 1 was never used.
public struct ParquetEncoding: Hashable, Sendable {
    public var rawValue: Int32
    public init(rawValue: Int32) { self.rawValue = rawValue }

    private static let names = ["PLAIN", "", "PLAIN_DICTIONARY", "RLE", "BIT_PACKED", "DELTA_BINARY_PACKED",
                                "DELTA_LENGTH_BYTE_ARRAY", "DELTA_BYTE_ARRAY", "RLE_DICTIONARY",
                                "BYTE_STREAM_SPLIT", "ALP"]
    public var name: String { enumName(rawValue, Self.names, thriftEnum: "Encoding") }
}

public enum ParquetTimeUnit: String, Sendable {
    case millis = "MILLIS", micros = "MICROS", nanos = "NANOS"
}

/// The `LogicalType` union: what the stored values mean.
public enum ParquetLogicalType: Equatable, Sendable, CustomStringConvertible {
    case string, map, list, enumeration, date, json, bson, uuid, float16, variant, geometry, geography, file
    /// `UNKNOWN`: a column that is always null.
    case unknown
    case decimal(precision: Int32, scale: Int32)
    /// The unit is nil when it's one this reader doesn't know.
    case time(ParquetTimeUnit?, adjustedToUTC: Bool)
    case timestamp(ParquetTimeUnit?, adjustedToUTC: Bool)
    case integer(bitWidth: Int32, signed: Bool)
    /// A union member newer than this reader, by its field id.
    case unrecognized(Int16)

    public var description: String {
        switch self {
        case .string: return "STRING"
        case .map: return "MAP"
        case .list: return "LIST"
        case .enumeration: return "ENUM"
        case .date: return "DATE"
        case .json: return "JSON"
        case .bson: return "BSON"
        case .uuid: return "UUID"
        case .float16: return "FLOAT16"
        case .variant: return "VARIANT"
        case .geometry: return "GEOMETRY"
        case .geography: return "GEOGRAPHY"
        case .file: return "FILE"
        case .unknown: return "UNKNOWN"
        case .decimal(let precision, let scale): return "DECIMAL(\(precision),\(scale))"
        case .time(let unit, let utc): return "TIME(\(Self.parameters(unit, utc)))"
        case .timestamp(let unit, let utc): return "TIMESTAMP(\(Self.parameters(unit, utc)))"
        case .integer(let bitWidth, let signed): return "INT(\(bitWidth), \(signed ? "signed" : "unsigned"))"
        case .unrecognized(let id): return "LogicalType(\(id))"
        }
    }

    /// "MICROS, UTC"; a time that isn't adjusted to UTC is local time.
    private static func parameters(_ unit: ParquetTimeUnit?, _ utc: Bool) -> String {
        [unit?.rawValue, utc ? "UTC" : "local"].compactMap { $0 }.joined(separator: ", ")
    }
}

extension ParquetSchemaElement {
    /// The physical type and what it means, as in "INT64 · TIMESTAMP(MICROS, UTC)",
    /// "FIXED_LEN_BYTE_ARRAY(16) · DECIMAL(38,4)" or "group · LIST".
    public var typeDescription: String {
        var physical = type?.name ?? "group"
        if type == .fixedLenByteArray, let typeLength { physical += "(\(typeLength))" }
        guard let annotation else { return physical }
        return "\(physical) · \(annotation)"
    }

    /// The logical type, or the converted type when there's none or it's
    /// one this reader doesn't know.
    private var annotation: String? {
        switch logicalType {
        case .unrecognized?: return convertedAnnotation ?? logicalType?.description
        case let logical?: return logical.description
        case nil: return convertedAnnotation
        }
    }

    private var convertedAnnotation: String? {
        guard let convertedType else { return nil }
        if convertedType == .decimal, let precision, let scale { return "DECIMAL(\(precision),\(scale))" }
        return convertedType.name
    }
}

// MARK: - Totals

extension ParquetMetadata {

    /// One leaf column's chunks added up over every row group.
    public struct ColumnTotals: Equatable, Sendable {
        /// nil when a row group has no metadata for the column.
        public var compressedSize: Int64?
        public var uncompressedSize: Int64?
        /// nil unless every row group counts the column's nulls.
        public var nullCount: Int64?
        /// Every encoding the chunks use, values' and levels' alike, in
        /// order of first use.
        public var encodings: [ParquetEncoding]

        public init(compressedSize: Int64? = nil, uncompressedSize: Int64? = nil, nullCount: Int64? = nil,
                    encodings: [ParquetEncoding] = []) {
            self.compressedSize = compressedSize
            self.uncompressedSize = uncompressedSize
            self.nullCount = nullCount
            self.encodings = encodings
        }
    }

    /// Indexed like `ParquetField.columns`.
    public func columnTotals() -> [ColumnTotals] {
        (0..<columnCount).map { column in
            var totals = ColumnTotals(compressedSize: 0, uncompressedSize: 0, nullCount: 0)
            var compressed: Int64 = 0
            var uncompressed: Int64 = 0
            for group in rowGroups {
                guard column < group.columns.count, let chunk = group.columns[column].metadata else {
                    return ColumnTotals()
                }
                compressed = adding(compressed, chunk.compressedSize)
                uncompressed = adding(uncompressed, chunk.uncompressedSize)
                totals.nullCount = totals.nullCount.flatMap { sum in chunk.nullCount.map { adding(sum, $0) } }
                // The decoder caps each chunk's list, so this stays a short
                // linear search.
                for encoding in chunk.encodings where !totals.encodings.contains(encoding) {
                    guard totals.encodings.count < Self.maxEncodings else { break }
                    totals.encodings.append(encoding)
                }
            }
            totals.compressedSize = compressed
            totals.uncompressedSize = uncompressed
            return totals
        }
    }

    /// The column data as stored, page headers included.
    public var compressedSize: Int64 {
        chunks.reduce(0) { adding($0, $1.compressedSize) }
    }

    public var uncompressedSize: Int64 {
        chunks.reduce(0) { adding($0, $1.uncompressedSize) }
    }

    /// Every codec the column chunks use, in order of first use.
    public var codecs: [ParquetCodec] {
        var seen = Set<ParquetCodec>()
        return chunks.compactMap { seen.insert($0.codec).inserted ? $0.codec : nil }
    }

    private var chunks: some Sequence<ParquetColumnMetadata> {
        rowGroups.lazy.flatMap(\.columns).compactMap(\.metadata)
    }
}

/// Sizes from a corrupt file can be anything; adding them saturates
/// instead of trapping.
private func adding(_ a: Int64, _ b: Int64) -> Int64 {
    let (sum, overflow) = a.addingReportingOverflow(b)
    return overflow ? (b < 0 ? .min : .max) : sum
}

// MARK: - Reading

public enum ParquetError: Error, Equatable, CustomStringConvertible {
    case unreadable
    /// No "PAR1" at the start or the end.
    case notParquet
    /// The footer is encrypted ("PARE"), so nothing is readable without its key.
    case encryptedFooter
    /// The footer, its schema or its column chunks are past the limits.
    case tooLarge
    /// The footer's length or contents don't hold together.
    case malformed(String)

    public var description: String {
        switch self {
        case .unreadable: return "the file can't be read"
        case .notParquet: return "the file isn't a Parquet file"
        case .encryptedFooter: return "the footer is encrypted"
        case .tooLarge: return "the footer is too large to preview"
        case .malformed(let why): return why
        }
    }
}

extension ParquetMetadata {

    public struct Limits: Sendable {
        /// Larger footers are refused before they're read.
        public var maxFooterSize: Int
        public var maxSchemaElements: Int
        /// Over every row group. A chunk can take a few bytes of footer and
        /// a hundred or more decoded, so this bounds memory.
        public var maxColumnChunks: Int

        public init(maxFooterSize: Int = 16 * 1024 * 1024, maxSchemaElements: Int = 200_000,
                    maxColumnChunks: Int = 500_000) {
            self.maxFooterSize = maxFooterSize
            self.maxSchemaElements = maxSchemaElements
            self.maxColumnChunks = maxColumnChunks
        }

        public static let standard = Limits()
    }

    /// Group nesting deeper than this is refused.
    private static let maxSchemaDepth = 64
    /// The format defines about ten encodings; a chunk listing more than
    /// this is refused.
    private static let maxEncodings = 16

    private static let magic = Array("PAR1".utf8)
    private static let encryptedMagic = Array("PARE".utf8)

    /// Reads only the end of the file: "PAR1", the data, the footer, the
    /// footer's length (4 bytes, little-endian) and "PAR1" again.
    public static func read(at url: URL, limits: Limits = .standard) throws -> ParquetMetadata {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw ParquetError.unreadable }
        defer { try? handle.close() }
        let size: UInt64
        do {
            size = try handle.seekToEnd()
        } catch {
            throw ParquetError.unreadable
        }
        // The two magics and the length, with at least a byte to spare.
        guard size > 12 else { throw ParquetError.notParquet }
        let tail = try bytes(of: handle, at: size - 8, count: 8)
        switch Array(tail[4...]) {
        case magic: break
        case encryptedMagic: throw ParquetError.encryptedFooter
        default: throw ParquetError.notParquet
        }
        guard try bytes(of: handle, at: 0, count: 4) == magic else { throw ParquetError.notParquet }
        let length = UInt64(tail[0]) | UInt64(tail[1]) << 8 | UInt64(tail[2]) << 16 | UInt64(tail[3]) << 24
        guard length > 0, length <= size - 12 else {
            throw ParquetError.malformed("the footer length doesn't fit the file")
        }
        guard length <= UInt64(limits.maxFooterSize) else { throw ParquetError.tooLarge }
        let footer = try bytes(of: handle, at: size - 8 - length, count: Int(length))
        return try parse(footer: footer, limits: limits)
    }

    /// Decodes a footer: the Thrift compact encoding of `FileMetaData`.
    public static func parse(footer: [UInt8], limits: Limits = .standard) throws -> ParquetMetadata {
        do {
            var reader = try ThriftCompactReader(footer, limits: .init(maxSize: limits.maxFooterSize))
            return try fileMetaData(&reader, limits: limits)
        } catch ThriftError.tooLarge {
            throw ParquetError.tooLarge
        }
    }

    private static func bytes(of handle: FileHandle, at offset: UInt64, count: Int) throws -> [UInt8] {
        let data: Data?
        do {
            try handle.seek(toOffset: offset)
            data = try handle.read(upToCount: count)
        } catch {
            throw ParquetError.unreadable
        }
        guard let data, data.count == count else { throw ParquetError.unreadable }
        return [UInt8](data)
    }
}

// MARK: - Decoding

/// Field ids are parquet.thrift's.
private extension ParquetMetadata {

    static func fileMetaData(_ r: inout ThriftCompactReader, limits: Limits) throws -> ParquetMetadata {
        var version: Int32?
        var schema: [ParquetSchemaElement]?
        var rowCount: Int64?
        var rowGroups: [ParquetRowGroup]?
        var keyValues: [ParquetKeyValue] = []
        var createdBy: String?
        var chunks = 0
        try r.readStruct { r, field in
            switch field.id {
            case 1: version = try r.readI32(field.type)
            case 2: schema = try r.readList(field.type, maxCount: limits.maxSchemaElements) { try schemaElement(&$0, $1) }
            case 3: rowCount = try r.readI64(field.type)
            case 4:
                rowGroups = try r.readList(field.type) { r, type in
                    let group = try rowGroup(&r, type, maxColumns: limits.maxColumnChunks - chunks)
                    chunks += group.columns.count
                    return group
                }
            case 5: keyValues = try r.readList(field.type) { try keyValue(&$0, $1) }
            case 6: createdBy = try r.readString(field.type)
            default: break
            }
        }
        let tree = try flatten(try required(schema, "the schema"))
        return ParquetMetadata(version: try required(version, "the format version"),
                               fields: tree.fields, columnCount: tree.columnCount,
                               rowCount: try required(rowCount, "the row count"),
                               rowGroups: try required(rowGroups, "the row groups"),
                               keyValueMetadata: keyValues, createdBy: createdBy)
    }

    static func schemaElement(_ r: inout ThriftCompactReader, _ type: ThriftType) throws -> ParquetSchemaElement {
        var element = ParquetSchemaElement(name: "")
        var name: String?
        try r.readStruct(type) { r, field in
            switch field.id {
            case 1: element.type = ParquetPhysicalType(rawValue: try r.readI32(field.type))
            case 2: element.typeLength = try r.readI32(field.type)
            case 3: element.repetition = ParquetRepetition(rawValue: try r.readI32(field.type))
            case 4: name = try r.readString(field.type)
            case 5: element.childCount = try r.readI32(field.type)
            case 6: element.convertedType = ParquetConvertedType(rawValue: try r.readI32(field.type))
            case 7: element.scale = try r.readI32(field.type)
            case 8: element.precision = try r.readI32(field.type)
            case 9: element.fieldID = try r.readI32(field.type)
            case 10: element.logicalType = try logicalType(&r, field.type)
            default: break
            }
        }
        element.name = try required(name, "a schema element's name")
        return element
    }

    /// A union: the one field that's set says which type it is. Most
    /// members are empty structs, left for `readStruct` to skip.
    static func logicalType(_ r: inout ThriftCompactReader, _ type: ThriftType) throws -> ParquetLogicalType? {
        var logical: ParquetLogicalType?
        try r.readStruct(type) { r, field in
            switch field.id {
            case 1: logical = .string
            case 2: logical = .map
            case 3: logical = .list
            case 4: logical = .enumeration
            case 5: logical = try decimal(&r, field.type)
            case 6: logical = .date
            case 7:
                let (unit, utc) = try timeType(&r, field.type)
                logical = .time(unit, adjustedToUTC: utc)
            case 8:
                let (unit, utc) = try timeType(&r, field.type)
                logical = .timestamp(unit, adjustedToUTC: utc)
            case 10: logical = try integer(&r, field.type)
            case 11: logical = .unknown
            case 12: logical = .json
            case 13: logical = .bson
            case 14: logical = .uuid
            case 15: logical = .float16
            case 16: logical = .variant
            case 17: logical = .geometry
            case 18: logical = .geography
            case 19: logical = .file
            default: logical = .unrecognized(field.id)
            }
        }
        return logical
    }

    static func decimal(_ r: inout ThriftCompactReader, _ type: ThriftType) throws -> ParquetLogicalType {
        var scale: Int32?
        var precision: Int32?
        try r.readStruct(type) { r, field in
            switch field.id {
            case 1: scale = try r.readI32(field.type)
            case 2: precision = try r.readI32(field.type)
            default: break
            }
        }
        return .decimal(precision: try required(precision, "a decimal's precision"),
                        scale: try required(scale, "a decimal's scale"))
    }

    /// `TimeType` and `TimestampType`, which share their fields.
    static func timeType(_ r: inout ThriftCompactReader, _ type: ThriftType) throws -> (ParquetTimeUnit?, Bool) {
        var utc: Bool?
        var unit: ParquetTimeUnit??
        try r.readStruct(type) { r, field in
            switch field.id {
            case 1: utc = try r.readBool(field)
            case 2: unit = try timeUnit(&r, field.type)
            default: break
            }
        }
        return (try required(unit, "a time's unit"), try required(utc, "a time's isAdjustedToUTC"))
    }

    /// The `TimeUnit` union; nil for a unit this reader doesn't know.
    static func timeUnit(_ r: inout ThriftCompactReader, _ type: ThriftType) throws -> ParquetTimeUnit? {
        var unit: ParquetTimeUnit?
        try r.readStruct(type) { _, field in
            switch field.id {
            case 1: unit = .millis
            case 2: unit = .micros
            case 3: unit = .nanos
            default: unit = nil
            }
        }
        return unit
    }

    static func integer(_ r: inout ThriftCompactReader, _ type: ThriftType) throws -> ParquetLogicalType {
        var bitWidth: Int32?
        var signed: Bool?
        try r.readStruct(type) { r, field in
            switch field.id {
            case 1: bitWidth = try r.readI32(field.type)
            case 2: signed = try r.readBool(field)
            default: break
            }
        }
        return .integer(bitWidth: try required(bitWidth, "an integer's bit width"),
                        signed: try required(signed, "an integer's signedness"))
    }

    static func rowGroup(_ r: inout ThriftCompactReader, _ type: ThriftType, maxColumns: Int) throws -> ParquetRowGroup {
        var columns: [ParquetColumnChunk]?
        var totalByteSize: Int64?
        var rowCount: Int64?
        try r.readStruct(type) { r, field in
            switch field.id {
            case 1: columns = try r.readList(field.type, maxCount: maxColumns) { try columnChunk(&$0, $1) }
            case 2: totalByteSize = try r.readI64(field.type)
            case 3: rowCount = try r.readI64(field.type)
            default: break
            }
        }
        return ParquetRowGroup(columns: try required(columns, "a row group's columns"),
                               totalByteSize: try required(totalByteSize, "a row group's size"),
                               rowCount: try required(rowCount, "a row group's row count"))
    }

    static func columnChunk(_ r: inout ThriftCompactReader, _ type: ThriftType) throws -> ParquetColumnChunk {
        var metadata: ParquetColumnMetadata?
        try r.readStruct(type) { r, field in
            if field.id == 3 { metadata = try columnMetadata(&r, field.type) }
        }
        return ParquetColumnChunk(metadata: metadata)
    }

    static func columnMetadata(_ r: inout ThriftCompactReader, _ type: ThriftType) throws -> ParquetColumnMetadata {
        var physical: Int32?
        var encodings: [ParquetEncoding]?
        var path: [String]?
        var codec: Int32?
        var valueCount: Int64?
        var uncompressed: Int64?
        var compressed: Int64?
        var nullCount: Int64?
        try r.readStruct(type) { r, field in
            switch field.id {
            case 1: physical = try r.readI32(field.type)
            case 2:
                encodings = try r.readList(field.type, maxCount: maxEncodings) {
                    ParquetEncoding(rawValue: try $0.readI32($1))
                }
            case 3: path = try r.readList(field.type) { try $0.readString($1) }
            case 4: codec = try r.readI32(field.type)
            case 5: valueCount = try r.readI64(field.type)
            case 6: uncompressed = try r.readI64(field.type)
            case 7: compressed = try r.readI64(field.type)
            case 12: nullCount = try statisticsNullCount(&r, field.type)
            default: break
            }
        }
        return ParquetColumnMetadata(
            type: ParquetPhysicalType(rawValue: try required(physical, "a column's type")),
            encodings: try required(encodings, "a column's encodings"),
            path: try required(path, "a column's path"),
            codec: ParquetCodec(rawValue: try required(codec, "a column's codec")),
            valueCount: try required(valueCount, "a column's value count"),
            uncompressedSize: try required(uncompressed, "a column's uncompressed size"),
            compressedSize: try required(compressed, "a column's compressed size"),
            nullCount: nullCount)
    }

    /// `Statistics.null_count`; the min and max values are skipped.
    static func statisticsNullCount(_ r: inout ThriftCompactReader, _ type: ThriftType) throws -> Int64? {
        var nullCount: Int64?
        try r.readStruct(type) { r, field in
            if field.id == 3 { nullCount = try r.readI64(field.type) }
        }
        return nullCount
    }

    static func keyValue(_ r: inout ThriftCompactReader, _ type: ThriftType) throws -> ParquetKeyValue {
        var key: String?
        var value: String?
        try r.readStruct(type) { r, field in
            switch field.id {
            case 1: key = try r.readString(field.type)
            case 2: value = try r.readString(field.type)
            default: break
            }
        }
        return ParquetKeyValue(key: try required(key, "a metadata key"), value: value)
    }

    /// The schema is a tree stored depth first: each group gives its number
    /// of children, which follow it. A leaf has a type and no children.
    static func flatten(_ elements: [ParquetSchemaElement]) throws -> (fields: [ParquetField], columnCount: Int) {
        guard let root = elements.first else { throw ParquetError.malformed("the schema is empty") }
        var fields: [ParquetField] = []
        fields.reserveCapacity(elements.count - 1)
        var column = 0
        var next = 1
        // Groups still taking children: how many are left, and the group's
        // index in `fields` (nil for the root).
        var open: [(remaining: Int, field: Int?)] = [(try childCount(root), nil)]
        while let group = open.last {
            if group.remaining == 0 {
                open.removeLast()
                if let index = group.field { fields[index].columns = fields[index].columns.lowerBound..<column }
                continue
            }
            open[open.count - 1].remaining -= 1
            guard next < elements.count else { throw ParquetError.malformed("the schema ends inside a group") }
            let element = elements[next]
            next += 1
            let children = try childCount(element)
            let isLeaf = children == 0 && element.type != nil
            fields.append(ParquetField(element: element, depth: open.count - 1, parent: group.field,
                                       columns: column..<(isLeaf ? column + 1 : column), isLeaf: isLeaf))
            if isLeaf {
                column += 1
            } else {
                guard open.count < maxSchemaDepth else { throw ParquetError.malformed("the schema nests too deeply") }
                open.append((children, fields.count - 1))
            }
        }
        guard next == elements.count else { throw ParquetError.malformed("the schema has elements outside its tree") }
        return (fields, column)
    }

    static func childCount(_ element: ParquetSchemaElement) throws -> Int {
        let count = Int(element.childCount ?? 0)
        guard count >= 0 else { throw ParquetError.malformed("a schema group has a negative number of children") }
        return count
    }
}

private func required<T>(_ value: T?, _ what: String) throws -> T {
    guard let value else { throw ParquetError.malformed("the footer is missing \(what)") }
    return value
}
