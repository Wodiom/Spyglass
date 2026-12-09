import XCTest
@testable import SpyglassKit

/// `.npy` bytes: magic, version, padded dict header, then `payload`.
private func npy(_ dict: String, version: UInt8 = 1, payload: [UInt8] = []) -> [UInt8] {
    let preamble = version == 1 ? 10 : 12
    var header = dict
    while (preamble + header.utf8.count + 1) % 64 != 0 { header += " " }
    header += "\n"
    var out: [UInt8] = [0x93] + Array("NUMPY".utf8) + [version, 0]
    if version == 1 { out.le16(UInt16(header.utf8.count)) } else { out.le32(UInt32(header.utf8.count)) }
    return out + Array(header.utf8) + payload
}

/// GGUF building blocks; strings and counts are 64-bit from version 2 on.
private struct GGUFWriter {
    var wide = true
    var bytes: [UInt8] = []

    mutating func string(_ text: String) {
        if wide { bytes.le64(UInt64(text.utf8.count)) } else { bytes.le32(UInt32(text.utf8.count)) }
        bytes += Array(text.utf8)
    }

    mutating func count(_ value: UInt64) {
        if wide { bytes.le64(value) } else { bytes.le32(UInt32(value)) }
    }

    static func file(version: UInt32, tensors: UInt64, kvs: UInt64, body: [UInt8]) -> Data {
        var out = Array("GGUF".utf8)
        out.le32(version)
        if version >= 2 { out.le64(tensors); out.le64(kvs) } else { out.le32(UInt32(tensors)); out.le32(UInt32(kvs)) }
        return Data(out + body)
    }
}

final class TensorFileTests: ArchiveTestCase {

    private func read(_ data: Data, as format: TensorFormat, name: String = "file") throws -> TensorFile {
        try TensorFile.read(at: try write(name, data), format: format)
    }

    private func safetensors(_ json: String, data: Int = 0) -> Data {
        var out: [UInt8] = []
        out.le64(UInt64(json.utf8.count))
        return Data(out + Array(json.utf8) + [UInt8](repeating: 0, count: data))
    }

    // MARK: - safetensors

    func testSafetensorsFixture() throws {
        let file = try TensorFile.read(at: fixture("model.safetensors"), format: .safetensors)
        XCTAssertEqual(file.formatName, "safetensors")
        XCTAssertEqual(file.declaredTensorCount, 4)
        // In data order, not JSON order.
        XCTAssertEqual(file.tensors.map(\.name), ["embed.weight", "layer.0.weight", "layer.0.bias", "head.weight"])
        XCTAssertEqual(file.tensors[0], TensorFile.Tensor(name: "embed.weight", dtype: "F16", shape: [8, 4], byteCount: 64))
        XCTAssertEqual(file.metadata, [TensorFile.Entry(key: "format", value: "pt"),
                                       TensorFile.Entry(key: "model", value: "tiny-demo")])
        XCTAssertEqual(file.totalParameters, 60)
        XCTAssertEqual(file.totalBytes, 128)
        XCTAssertEqual(file.dtypeShares.first?.dtype, "F16")
        XCTAssertEqual(file.dtypeShares.first?.fraction ?? 0, 0.75, accuracy: 0.0001)
        XCTAssertTrue(file.notes.isEmpty)
    }

    func testSafetensorsScalarAndEmptyMetadata() throws {
        let file = try read(safetensors(#"{"step":{"dtype":"I64","shape":[],"data_offsets":[0,8]}}"#, data: 8),
                            as: .safetensors)
        XCTAssertEqual(file.tensors, [TensorFile.Tensor(name: "step", dtype: "I64", shape: [], byteCount: 8)])
        XCTAssertEqual(file.tensors[0].parameterCount, 1)
        XCTAssertTrue(file.metadata.isEmpty)
    }

    func testSafetensorsDataPastEndOfFileIsNoted() throws {
        let file = try read(safetensors(#"{"w":{"dtype":"F32","shape":[1000],"data_offsets":[0,4000]}}"#, data: 10),
                            as: .safetensors)
        XCTAssertEqual(file.tensors.count, 1)
        XCTAssertEqual(file.notes.count, 1)
    }

    func testSafetensorsHeaderLengthPastFileIsTruncated() throws {
        var bytes: [UInt8] = []
        bytes.le64(1_000)
        bytes += Array(#"{"a":1}"#.utf8)
        XCTAssertThrowsError(try read(Data(bytes), as: .safetensors)) { error in
            guard case ArchiveError.truncated = error else { return XCTFail("\(error)") }
        }
    }

    func testSafetensorsHugeHeaderLengthIsRejected() throws {
        var bytes: [UInt8] = []
        bytes.le64(UInt64.max)
        bytes += Array("{}".utf8)
        XCTAssertThrowsError(try read(Data(bytes), as: .safetensors)) { error in
            guard case ArchiveError.corrupt = error else { return XCTFail("\(error)") }
        }
    }

    func testSafetensorsMalformedInput() throws {
        XCTAssertThrowsError(try read(Data([1, 2, 3]), as: .safetensors))
        XCTAssertThrowsError(try read(safetensors("[1, 2, 3]"), as: .safetensors))
        XCTAssertThrowsError(try read(safetensors(#"{"w":{"dtype":"F32""#), as: .safetensors))
        XCTAssertThrowsError(try read(safetensors(#"{"w":{"dtype":"F32","shape":[-1],"data_offsets":[0,4]}}"#),
                                      as: .safetensors))
        XCTAssertThrowsError(try read(safetensors(#"{"w":{"dtype":"F32","shape":[1.5],"data_offsets":[0,4]}}"#),
                                      as: .safetensors))
        XCTAssertThrowsError(try read(safetensors(#"{"w":{"dtype":"F32","shape":[1],"data_offsets":[8,4]}}"#),
                                      as: .safetensors))
    }

    // MARK: - GGUF

    func testGGUFFixture() throws {
        let file = try TensorFile.read(at: fixture("tiny.gguf"), format: .gguf)
        XCTAssertEqual(file.formatName, "GGUF v3")
        let highlights = Dictionary(file.highlights.map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(highlights["Name"], "Tiny Llama")
        XCTAssertEqual(highlights["Architecture"], "llama")
        XCTAssertEqual(highlights["Quantization"], "F16")
        XCTAssertEqual(highlights["Context length"], 2_048.formatted())
        XCTAssertEqual(highlights["Embedding length"], "64")
        XCTAssertEqual(highlights["Blocks"], "2")
        XCTAssertEqual(highlights["Attention heads"], "4")
        XCTAssertEqual(highlights["Tokenizer"], "llama")
        XCTAssertEqual(highlights["Vocabulary"], "32 tokens")

        let metadata = Dictionary(file.metadata.map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(metadata["tokenizer.ggml.tokens"], "[32 items]")
        XCTAssertEqual(metadata["tokenizer.ggml.scores"], "[32 items]")
        XCTAssertEqual(metadata["llama.rope.freq_base"], "10000.0")
        XCTAssertEqual(file.metadata.first?.key, "general.architecture")

        XCTAssertEqual(file.tensors, [
            TensorFile.Tensor(name: "token_embd.weight", dtype: "F16", shape: [64, 32], byteCount: 4_096),
            TensorFile.Tensor(name: "blk.0.attn_q.weight", dtype: "Q8_0", shape: [64, 64], byteCount: 4_352),
            TensorFile.Tensor(name: "output_norm.weight", dtype: "F32", shape: [64], byteCount: 256),
        ])
        XCTAssertEqual(file.totalParameters, 6_208)
    }

    func testGGUFVersion1ShortArrayAndUnknownType() throws {
        var w = GGUFWriter(wide: false)
        w.string("general.tags")
        w.bytes.le32(9); w.bytes.le32(8); w.count(2)          // array of 2 strings
        w.string("chat"); w.string("tiny")
        w.string("flag")
        w.bytes.le32(7); w.bytes.append(1)                    // bool
        w.string("t")
        w.bytes.le32(2); w.bytes.le32(3); w.bytes.le32(5)     // 2 dims: 3 × 5
        w.bytes.le32(99)                                      // a ggml type from the future
        w.bytes.le64(0)
        let file = try read(GGUFWriter.file(version: 1, tensors: 1, kvs: 2, body: w.bytes), as: .gguf)
        XCTAssertEqual(file.formatName, "GGUF v1")
        XCTAssertEqual(file.metadata, [TensorFile.Entry(key: "general.tags", value: #"["chat", "tiny"]"#),
                                       TensorFile.Entry(key: "flag", value: "true")])
        XCTAssertEqual(file.tensors, [TensorFile.Tensor(name: "t", dtype: "type 99", shape: [3, 5], byteCount: nil)])
    }

    func testGGUFLongStringIsCut() throws {
        var w = GGUFWriter()
        w.string("tokenizer.chat_template")
        w.bytes.le32(8)
        w.string(String(repeating: "x", count: 10_000))
        let file = try read(GGUFWriter.file(version: 3, tensors: 0, kvs: 1, body: w.bytes), as: .gguf)
        XCTAssertEqual(file.metadata.first?.value.count, GGUF.maxKeptString + 1)
        XCTAssertTrue(file.metadata.first?.value.hasSuffix("…") == true)
    }

    func testGGUFEveryTruncationThrows() throws {
        let whole = try Data(contentsOf: fixture("tiny.gguf"))
        // The header ends within 32 bytes (the alignment) of where the
        // tensor data begins.
        let dataStart = whole.count - (4_096 + 4_352 + 256)
        for length in stride(from: 0, to: dataStart - 32, by: 7) {
            XCTAssertThrowsError(try read(whole.prefix(length), as: .gguf, name: "cut-\(length).gguf"),
                                 "prefix \(length)")
        }
    }

    func testGGUFMaliciousLengths() throws {
        // A key length far past the end of the file.
        var w = GGUFWriter()
        w.bytes.le64(UInt64.max - 1)
        XCTAssertThrowsError(try read(GGUFWriter.file(version: 3, tensors: 0, kvs: 1, body: w.bytes), as: .gguf))

        // An array of uint32 that would take more bytes than exist.
        w = GGUFWriter()
        w.string("k")
        w.bytes.le32(9); w.bytes.le32(4); w.bytes.le64(1 << 60)
        XCTAssertThrowsError(try read(GGUFWriter.file(version: 3, tensors: 0, kvs: 1, body: w.bytes), as: .gguf))

        // An array of strings claiming billions of items.
        w = GGUFWriter()
        w.string("k")
        w.bytes.le32(9); w.bytes.le32(8); w.bytes.le64(5_000_000_000)
        XCTAssertThrowsError(try read(GGUFWriter.file(version: 3, tensors: 0, kvs: 1, body: w.bytes), as: .gguf))

        // Counts no file this size could hold.
        XCTAssertThrowsError(try read(GGUFWriter.file(version: 3, tensors: 0, kvs: UInt64.max, body: []), as: .gguf))
        XCTAssertThrowsError(try read(GGUFWriter.file(version: 3, tensors: 1 << 40, kvs: 0, body: []), as: .gguf))

        // Too many dimensions, an unknown value type, nested arrays without end.
        w = GGUFWriter()
        w.string("t"); w.bytes.le32(1_000_000)
        XCTAssertThrowsError(try read(GGUFWriter.file(version: 3, tensors: 1, kvs: 0,
                                                      body: w.bytes + [UInt8](repeating: 0, count: 64)), as: .gguf))
        w = GGUFWriter()
        w.string("k"); w.bytes.le32(42); w.bytes.le64(0)
        XCTAssertThrowsError(try read(GGUFWriter.file(version: 3, tensors: 0, kvs: 1, body: w.bytes), as: .gguf))
        w = GGUFWriter()
        w.string("k"); w.bytes.le32(9)
        for _ in 0..<10 { w.bytes.le32(9); w.bytes.le64(1) }
        XCTAssertThrowsError(try read(GGUFWriter.file(version: 3, tensors: 0, kvs: 1,
                                                      body: w.bytes + [UInt8](repeating: 0, count: 64)), as: .gguf))
    }

    func testGGUFUnsupportedVersion() throws {
        XCTAssertThrowsError(try read(GGUFWriter.file(version: 9, tensors: 0, kvs: 0, body: []), as: .gguf)) { error in
            guard case ArchiveError.unsupported = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: - NumPy

    func testNumPyFixture() throws {
        let file = try TensorFile.read(at: fixture("array.npy"), format: .npy)
        XCTAssertEqual(file.formatName, "NumPy 1.0")
        XCTAssertEqual(file.tensors, [TensorFile.Tensor(name: "array", dtype: "float32", shape: [3, 4], byteCount: 48)])
        XCTAssertTrue(file.notes.isEmpty)
    }

    func testNumPyHeaderVariants() throws {
        var header = try NumPyHeader(npy("{'descr': '>i4', 'fortran_order': True, 'shape': (5,), }", version: 2))
        XCTAssertEqual(header.majorVersion, 2)
        XCTAssertEqual(header.dtype.name, "int32, big-endian")
        XCTAssertTrue(header.fortranOrder)
        XCTAssertEqual(header.shape, [5])
        XCTAssertEqual(header.dataSize, 20)
        XCTAssertEqual(header.dataOffset % 64, 0)

        header = try NumPyHeader(npy(#"{"descr": "<U12", "fortran_order": False, "shape": ()}"#))
        XCTAssertEqual(header.dtype, NumPyDType(name: "U12", itemSize: 48))
        XCTAssertEqual(header.shape, [])
        XCTAssertEqual(header.elementCount, 1)

        header = try NumPyHeader(npy("{'descr': '|O', 'fortran_order': False, 'shape': (2, 2), }"))
        XCTAssertEqual(header.dtype.name, "object")
        XCTAssertNil(header.dataSize)

        header = try NumPyHeader(npy("{'descr': [('x', '<f4'), ('y', '<i8', (2,)), ('', '|V4')], "
                                     + "'fortran_order': False, 'shape': (10,), }"))
        XCTAssertEqual(header.dtype.name, "{x: float32, y: int64[2]}")
        XCTAssertEqual(header.dtype.itemSize, 4 + 16 + 4)
        XCTAssertEqual(header.dataSize, 240)

        header = try NumPyHeader(npy("{'descr': '<M8[ns]', 'fortran_order': False, 'shape': (3L, 0L), }"))
        XCTAssertEqual(header.dtype.name, "datetime64[ns]")
        XCTAssertEqual(header.dataSize, 0)
    }

    func testNumPyTruncatedAndMalicious() throws {
        let good = npy("{'descr': '<f8', 'fortran_order': False, 'shape': (2, 3), }")
        for length in 0..<good.count {
            XCTAssertThrowsError(try NumPyHeader(Array(good.prefix(length))), "prefix \(length)")
        }

        // A version 2 header length of 4 GB.
        var huge: [UInt8] = [0x93] + Array("NUMPY".utf8) + [2, 0]
        huge.le32(UInt32.max)
        XCTAssertThrowsError(try NumPyHeader(huge + Array("{}".utf8))) { error in
            guard case ArchiveError.tooLarge = error else { return XCTFail("\(error)") }
        }

        let bad = [
            "{'descr': '<f8', 'fortran_order': False}",                       // no shape
            "{'shape': (2,), 'fortran_order': False}",                        // no dtype
            "{'descr': '<f8', 'fortran_order': 1, 'shape': (2,)}",            // not a bool
            "{'descr': '<f8', 'fortran_order': False, 'shape': (-2,)}",       // negative
            "{'descr': '<f8', 'shape': (99999999999999999999999,)}",          // overflow
            "{'descr': '<f8', 'shape': (2,), '__import__': os.system('x')}",  // not a literal
            "{'descr': '<f8 , 'shape': (2,)}",                                // unterminated
            "{'descr': '<f8', 'shape': " + String(repeating: "(", count: 500) + "}",
            "['descr', '<f8']",
        ]
        for dict in bad {
            XCTAssertThrowsError(try NumPyHeader(npy(dict)), dict)
        }
        XCTAssertThrowsError(try NumPyHeader(Array("not numpy at all".utf8))) { error in
            guard case ArchiveError.unrecognized = error else { return XCTFail("\(error)") }
        }
    }

    func testNumPyShortDataIsNoted() throws {
        let data = Data(npy("{'descr': '<f8', 'fortran_order': False, 'shape': (1000,), }", payload: [1, 2, 3]))
        let file = try read(data, as: .npy)
        XCTAssertEqual(file.tensors.first?.byteCount, 8_000)
        XCTAssertEqual(file.notes.count, 1)
    }

    // MARK: - npz

    func testNPZFixture() throws {
        let file = try TensorFile.read(at: fixture("arrays.npz"), format: .npz)
        XCTAssertEqual(file.formatName, "NumPy archive, compressed")
        XCTAssertEqual(file.tensors, [
            TensorFile.Tensor(name: "weights", dtype: "float32", shape: [3, 4], byteCount: 48),
            TensorFile.Tensor(name: "labels", dtype: "int64", shape: [100], byteCount: 800),
            TensorFile.Tensor(name: "mask", dtype: "bool", shape: [5, 5], byteCount: 25),
        ])
        XCTAssertTrue(file.notes.isEmpty)
    }

    func testNPZLongHeaderAndUnreadableMember() throws {
        // A header past the first 4 KB read, as for a structured dtype with many fields.
        let fields = (0..<300).map { "('field\($0)', '<f4')" }.joined(separator: ", ")
        let wide = npy("{'descr': [\(fields)], 'fortran_order': False, 'shape': (2,), }", payload: [0])
        XCTAssertGreaterThan(wide.count, 4_096)
        var zip = ZipBuilder()
        zip.members = [
            ZipBuilder.Member(name: Array("records.npy".utf8), data: wide),
            ZipBuilder.Member(name: Array("readme.txt".utf8), data: Array("hello".utf8)),
        ]
        let file = try read(zip.build(), as: .npz, name: "mixed.npz")
        XCTAssertEqual(file.formatName, "NumPy archive")
        XCTAssertEqual(file.tensors.count, 2)
        XCTAssertEqual(file.tensors[0].name, "records")
        XCTAssertEqual(file.tensors[0].shape, [2])
        XCTAssertEqual(file.tensors[0].byteCount, 2 * 300 * 4)
        XCTAssertEqual(file.tensors[1], TensorFile.Tensor(name: "readme.txt", dtype: "?", shape: nil, byteCount: nil))
        XCTAssertEqual(file.notes.count, 1)
    }

    // MARK: - Detection

    func testLeadingBytesBeatTheExtension() throws {
        let url = try write("misnamed.safetensors", try Data(contentsOf: fixture("tiny.gguf")))
        XCTAssertEqual(try TensorFile.read(at: url, format: .safetensors).format, .gguf)
    }

    func testShapeText() {
        XCTAssertEqual(TensorFile.shapeText([]), "()")
        XCTAssertEqual(TensorFile.shapeText([5]), "(5,)")
        XCTAssertEqual(TensorFile.shapeText([3, 4]), "(3, 4)")
    }
}
