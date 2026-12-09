import Foundation

/// Reads the header of a GGUF model file (llama.cpp's format, versions 1
/// to 3): its metadata and the list of tensors. The header is streamed in
/// chunks and the tensor data after it is never touched, so a 40 GB model
/// reads as fast as a small one. Vocabulary arrays, which can run to tens
/// of megabytes, are stepped over rather than kept.
enum GGUF {
    static let magic: [UInt8] = Array("GGUF".utf8)
    /// Strings kept for display; longer ones are cut.
    static let maxKeptString = 4_096
    static let maxKeyLength = 65_536
    /// Arrays this short are written out; longer ones read "[N items]".
    static let maxShownArrayItems = 8
    static let maxTensors = 200_000
    /// GGML_MAX_DIMS is 4; allow some headroom before calling it corrupt.
    static let maxDims = 16

    static func read(_ file: FileBytes) throws -> TensorFile {
        var stream = HeaderStream(file: file)
        guard try stream.bytes(4, "GGUF magic").elementsEqual(magic) else {
            throw ArchiveError.unrecognized("Not a GGUF file")
        }
        let version = try stream.u32()
        guard (1...3).contains(version) else { throw ArchiveError.unsupported("GGUF version \(version) isn't supported") }
        let wide = version >= 2
        let tensorCount = wide ? try stream.u64() : UInt64(try stream.u32())
        let kvCount = wide ? try stream.u64() : UInt64(try stream.u32())
        // Every key/value pair takes at least 9 bytes and every tensor
        // record at least 20, so counts past the file size are lies.
        guard kvCount <= file.size / 9 else { throw ArchiveError.corrupt("The GGUF header claims impossibly many keys") }
        guard tensorCount <= file.size / 20 else {
            throw ArchiveError.corrupt("The GGUF header claims impossibly many tensors")
        }

        var values: [(key: String, value: Value)] = []
        values.reserveCapacity(Int(min(kvCount, 1_024)))
        for _ in 0..<kvCount {
            let key = try stream.string(wide: wide, keep: maxKeyLength, what: "metadata key")
            guard !key.truncated else { throw ArchiveError.corrupt("A GGUF metadata key is impossibly long") }
            let type = try stream.u32()
            values.append((key.text, try readValue(type: type, &stream, wide: wide, depth: 0)))
        }

        var tensors: [TensorFile.Tensor] = []
        tensors.reserveCapacity(Int(min(tensorCount, UInt64(maxTensors))))
        var notes: [String] = []
        for index in 0..<tensorCount {
            if index == maxTensors {
                notes.append("Only the first \(maxTensors.formatted()) tensors are listed")
                break
            }
            let name = try stream.string(wide: wide, keep: maxKeptString, what: "tensor name").text
            let dimCount = try stream.u32()
            guard dimCount <= maxDims else { throw ArchiveError.corrupt("Tensor \(name) has \(dimCount) dimensions") }
            var shape: [UInt64] = []
            for _ in 0..<dimCount { shape.append(wide ? try stream.u64() : UInt64(try stream.u32())) }
            let type = try stream.u32()
            _ = try stream.u64()                                // data offset
            let ggml = GGMLType.types[type]
            var bytes: UInt64?
            if let ggml, let count = TensorFile.product(shape) {
                let blocks = count / ggml.blockSize + (count % ggml.blockSize == 0 ? 0 : 1)
                let (size, overflow) = blocks.multipliedReportingOverflow(by: ggml.typeSize)
                bytes = overflow ? nil : size
            }
            tensors.append(TensorFile.Tensor(name: name, dtype: ggml?.name ?? "type \(type)",
                                             shape: shape, byteCount: bytes))
        }

        let byKey = Dictionary(values.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
        return TensorFile(format: .gguf, formatName: "GGUF v\(version)",
                          highlights: highlights(byKey),
                          metadata: values.map { TensorFile.Entry(key: $0.key, value: $0.value.text) },
                          tensors: tensors, declaredTensorCount: tensorCount, notes: notes)
    }

    // MARK: - Metadata values

    enum Value {
        case uint(UInt64)
        case int(Int64)
        case float(Double)
        case bool(Bool)
        case string(String)
        /// Only short arrays keep their items.
        case array(count: UInt64, items: [Value]?)

        var text: String {
            switch self {
            case .uint(let value): return String(value)
            case .int(let value): return String(value)
            case .float(let value):
                // Float32 values print as written ("1e-05", not 9.99999974737875e-06).
                let single = Float(value)
                return Double(single) == value ? String(describing: single) : String(describing: value)
            case .bool(let value): return value ? "true" : "false"
            case .string(let text): return text
            case .array(_, let items?):
                return "[" + items.map { item in
                    if case .string(let text) = item { return "\"\(text)\"" }
                    return item.text
                }.joined(separator: ", ") + "]"
            case .array(let count, nil):
                return "[\(count.formatted()) \(count == 1 ? "item" : "items")]"
            }
        }

        var integer: UInt64? {
            switch self {
            case .uint(let value): return value
            case .int(let value): return value >= 0 ? UInt64(value) : nil
            default: return nil
            }
        }
    }

    /// Fixed sizes of the scalar value types, by GGUF type id.
    private static func scalarSize(_ type: UInt32) -> Int? {
        switch type {
        case 0, 1, 7: return 1          // uint8, int8, bool
        case 2, 3: return 2             // uint16, int16
        case 4, 5, 6: return 4          // uint32, int32, float32
        case 10, 11, 12: return 8       // uint64, int64, float64
        default: return nil
        }
    }

    private static func readValue(type: UInt32, _ stream: inout HeaderStream, wide: Bool, depth: Int) throws -> Value {
        switch type {
        case 0: return .uint(UInt64(try stream.u8()))
        case 1: return .int(Int64(Int8(bitPattern: try stream.u8())))
        case 2: return .uint(UInt64(try stream.u16()))
        case 3: return .int(Int64(Int16(bitPattern: try stream.u16())))
        case 4: return .uint(UInt64(try stream.u32()))
        case 5: return .int(Int64(Int32(bitPattern: try stream.u32())))
        case 6: return .float(Double(Float(bitPattern: try stream.u32())))
        case 7: return .bool(try stream.u8() != 0)
        case 8: return .string(try stream.string(wide: wide, keep: maxKeptString, what: "metadata value").text)
        case 9:
            guard depth < 4 else { throw ArchiveError.corrupt("GGUF arrays are nested too deeply") }
            let elementType = try stream.u32()
            let count = wide ? try stream.u64() : UInt64(try stream.u32())
            if let size = scalarSize(elementType) {
                let (total, overflow) = count.multipliedReportingOverflow(by: UInt64(size))
                guard !overflow, total <= stream.remaining else {
                    throw ArchiveError.truncated("The file ends inside a GGUF array")
                }
                guard count <= maxShownArrayItems else {
                    try stream.skip(total)
                    return .array(count: count, items: nil)
                }
            } else {
                // Strings and nested arrays take at least 8 bytes apiece.
                guard elementType == 8 || elementType == 9 else {
                    throw ArchiveError.corrupt("A GGUF array has unknown element type \(elementType)")
                }
                guard count <= stream.remaining / (wide ? 8 : 4) else {
                    throw ArchiveError.truncated("The file ends inside a GGUF array")
                }
            }
            if count <= maxShownArrayItems {
                var items: [Value] = []
                for _ in 0..<count {
                    items.append(try readValue(type: elementType, &stream, wide: wide, depth: depth + 1))
                }
                return .array(count: count, items: items)
            }
            if elementType == 8 {
                for _ in 0..<count { try stream.skipString(wide: wide) }
            } else {
                for _ in 0..<count { _ = try readValue(type: elementType, &stream, wide: wide, depth: depth + 1) }
            }
            return .array(count: count, items: nil)
        case 10: return .uint(try stream.u64())
        case 11: return .int(Int64(bitPattern: try stream.u64()))
        case 12: return .float(Double(bitPattern: try stream.u64()))
        default:
            throw ArchiveError.corrupt("A GGUF value has unknown type \(type)")
        }
    }

    // MARK: - Highlights

    /// The facts worth seeing first, labeled for people.
    static func highlights(_ values: [String: Value]) -> [TensorFile.Entry] {
        var rows: [TensorFile.Entry] = []
        func add(_ label: String, _ key: String, _ format: (Value) -> String = { number($0) }) {
            if let value = values[key] { rows.append(TensorFile.Entry(key: label, value: format(value))) }
        }
        add("Name", "general.name") { $0.text }
        add("Architecture", "general.architecture") { $0.text }
        add("Size", "general.size_label") { $0.text }
        add("Quantization", "general.file_type") { value in
            guard let type = value.integer else { return value.text }
            return fileTypeName(type) ?? "type \(type)"
        }
        if case .string(let arch)? = values["general.architecture"] {
            add("Context length", "\(arch).context_length")
            add("Embedding length", "\(arch).embedding_length")
            add("Blocks", "\(arch).block_count")
            add("Attention heads", "\(arch).attention.head_count")
            add("KV heads", "\(arch).attention.head_count_kv")
            add("Experts", "\(arch).expert_count")
        }
        add("Tokenizer", "tokenizer.ggml.model") { $0.text }
        if case .array(let count, _)? = values["tokenizer.ggml.tokens"] {
            rows.append(TensorFile.Entry(key: "Vocabulary", value: "\(count.formatted()) tokens"))
        }
        return rows
    }

    /// Counts with grouping; arrays (per-layer head counts) as their text.
    private static func number(_ value: Value) -> String {
        value.integer.map { $0.formatted() } ?? value.text
    }

    /// llama.cpp's `llama_ftype`: what the bulk of the weights were quantized to.
    static func fileTypeName(_ type: UInt64) -> String? {
        let names: [UInt64: String] = [
            0: "F32", 1: "F16", 2: "Q4_0", 3: "Q4_1", 4: "Q4_1 (some F16)", 7: "Q8_0", 8: "Q5_0", 9: "Q5_1",
            10: "Q2_K", 11: "Q3_K_S", 12: "Q3_K_M", 13: "Q3_K_L", 14: "Q4_K_S", 15: "Q4_K_M",
            16: "Q5_K_S", 17: "Q5_K_M", 18: "Q6_K", 19: "IQ2_XXS", 20: "IQ2_XS", 21: "Q2_K_S",
            22: "IQ3_XS", 23: "IQ3_XXS", 24: "IQ1_S", 25: "IQ4_NL", 26: "IQ3_S", 27: "IQ3_M",
            28: "IQ2_S", 29: "IQ2_M", 30: "IQ4_XS", 31: "IQ1_M", 32: "BF16", 33: "Q4_0_4_4",
            34: "Q4_0_4_8", 35: "Q4_0_8_8", 36: "TQ1_0", 37: "TQ2_0", 38: "MXFP4_MOE",
        ]
        return names[type]
    }
}

/// A ggml tensor type: its name, how many elements share a block and how
/// many bytes a block takes.
struct GGMLType {
    let name: String
    let blockSize: UInt64
    let typeSize: UInt64

    /// By ggml type id. Ids 4 and 5 (Q4_2, Q4_3) were removed long ago.
    static let types: [UInt32: GGMLType] = {
        let table: [(UInt32, String, UInt64, UInt64)] = [
            (0, "F32", 1, 4), (1, "F16", 1, 2), (2, "Q4_0", 32, 18), (3, "Q4_1", 32, 20),
            (6, "Q5_0", 32, 22), (7, "Q5_1", 32, 24), (8, "Q8_0", 32, 34), (9, "Q8_1", 32, 36),
            (10, "Q2_K", 256, 84), (11, "Q3_K", 256, 110), (12, "Q4_K", 256, 144), (13, "Q5_K", 256, 176),
            (14, "Q6_K", 256, 210), (15, "Q8_K", 256, 292),
            (16, "IQ2_XXS", 256, 66), (17, "IQ2_XS", 256, 74), (18, "IQ3_XXS", 256, 98), (19, "IQ1_S", 256, 50),
            (20, "IQ4_NL", 32, 18), (21, "IQ3_S", 256, 110), (22, "IQ2_S", 256, 82), (23, "IQ4_XS", 256, 136),
            (24, "I8", 1, 1), (25, "I16", 1, 2), (26, "I32", 1, 4), (27, "I64", 1, 8), (28, "F64", 1, 8),
            (29, "IQ1_M", 256, 56), (30, "BF16", 1, 2),
            (31, "Q4_0_4_4", 32, 18), (32, "Q4_0_4_8", 32, 18), (33, "Q4_0_8_8", 32, 18),
            (34, "TQ1_0", 256, 54), (35, "TQ2_0", 256, 66),
            (36, "IQ4_NL_4_4", 32, 18), (37, "IQ4_NL_4_8", 32, 18), (38, "IQ4_NL_8_8", 32, 18),
            (39, "MXFP4", 32, 17),
        ]
        return Dictionary(uniqueKeysWithValues: table.map { ($0.0, GGMLType(name: $0.1, blockSize: $0.2, typeSize: $0.3)) })
    }()
}

/// Forward-only reads through a file in 1 MB chunks, for headers whose
/// length is only known by walking them.
private struct HeaderStream {
    static let chunkSize = 1 << 20
    /// Real headers, vocabulary included, stay well under this.
    static let maxHeaderBytes: UInt64 = 128 << 20

    let file: FileBytes
    private(set) var position: UInt64 = 0
    private var buffer: [UInt8] = []
    private var bufferStart: UInt64 = 0

    init(file: FileBytes) {
        self.file = file
    }

    var remaining: UInt64 { file.size > position ? file.size - position : 0 }

    private func check(_ count: UInt64, _ what: String) throws {
        guard count <= remaining else { throw ArchiveError.truncated("The file ends inside a \(what)") }
        guard position + count <= Self.maxHeaderBytes else {
            throw ArchiveError.tooLarge("The GGUF header is too large to read")
        }
    }

    /// Makes sure `count` bytes at `position` are in the buffer; returns
    /// where they start in it.
    private mutating func fill(_ count: Int, _ what: String) throws -> Int {
        let offset = Int(position - bufferStart)
        if offset + count <= buffer.count { return offset }
        try check(UInt64(count), what)
        buffer = try file.readExactly(at: position, count: max(count, min(Self.chunkSize, Int(remaining))), what)
        bufferStart = position
        return 0
    }

    mutating func bytes(_ count: Int, _ what: String) throws -> ArraySlice<UInt8> {
        let offset = try fill(count, what)
        position += UInt64(count)
        return buffer[offset..<(offset + count)]
    }

    mutating func skip(_ count: UInt64) throws {
        try check(count, "GGUF header")
        position += count
    }

    private mutating func little(_ count: Int) throws -> UInt64 {
        let slice = try bytes(count, "GGUF header")
        var value: UInt64 = 0
        for (shift, byte) in slice.enumerated() { value |= UInt64(byte) << (8 * shift) }
        return value
    }

    mutating func u8() throws -> UInt8 { UInt8(try little(1)) }
    mutating func u16() throws -> UInt16 { UInt16(try little(2)) }
    mutating func u32() throws -> UInt32 { UInt32(try little(4)) }
    mutating func u64() throws -> UInt64 { try little(8) }

    /// A length-prefixed string, keeping at most `keep` bytes of it.
    mutating func string(wide: Bool, keep: Int, what: String) throws -> (text: String, truncated: Bool) {
        let length = wide ? try u64() : UInt64(try u32())
        guard length <= remaining else { throw ArchiveError.truncated("The file ends inside a GGUF \(what)") }
        if length <= UInt64(keep) {
            return (String(decoding: try bytes(Int(length), "GGUF \(what)"), as: UTF8.self), false)
        }
        let kept = String(decoding: try bytes(keep, "GGUF \(what)"), as: UTF8.self)
        try skip(length - UInt64(keep))
        return (kept + "…", true)
    }

    mutating func skipString(wide: Bool) throws {
        try skip(wide ? try u64() : UInt64(try u32()))
    }
}
