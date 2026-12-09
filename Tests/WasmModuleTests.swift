import XCTest
@testable import SpyglassKit

/// Builds WebAssembly binaries byte by byte.
private enum W {
    static let header: [UInt8] = [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]

    static func leb(_ value: UInt64) -> [UInt8] {
        var value = value
        var out: [UInt8] = []
        repeat {
            var byte = UInt8(value & 0x7F)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            out.append(byte)
        } while value != 0
        return out
    }

    static func name(_ text: String) -> [UInt8] {
        leb(UInt64(text.utf8.count)) + Array(text.utf8)
    }

    static func vec(_ items: [[UInt8]]) -> [UInt8] {
        leb(UInt64(items.count)) + items.flatMap { $0 }
    }

    static func section(_ id: UInt8, _ body: [UInt8]) -> [UInt8] {
        [id] + leb(UInt64(body.count)) + body
    }

    static func custom(_ name: String, _ body: [UInt8]) -> [UInt8] {
        section(0, Self.name(name) + body)
    }

    static func funcType(_ params: [UInt8], _ results: [UInt8]) -> [UInt8] {
        [0x60] + vec(params.map { [$0] }) + vec(results.map { [$0] })
    }

    static func module(_ sections: [UInt8]...) -> Data {
        Data(header + sections.flatMap { $0 })
    }
}

private let i32: UInt8 = 0x7F
private let i64: UInt8 = 0x7E
private let f64: UInt8 = 0x7C

final class WasmModuleTests: XCTestCase {

    private func assertRejects(_ bytes: [UInt8], _ message: String = "",
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try WasmModule.parse(Data(bytes)), message, file: file, line: line)
    }

    /// Two imports (a function and a memory), two defined functions, a
    /// global and four exports.
    private func sampleModule() -> Data {
        W.module(
            W.section(1, W.vec([
                W.funcType([i32, i32], [i32]),
                W.funcType([i64], []),
                W.funcType([], [f64, f64]),
            ])),
            W.section(2, W.vec([
                W.name("env") + W.name("log") + [0x00] + W.leb(1),
                W.name("env") + W.name("memory") + [0x02, 0x01] + W.leb(1) + W.leb(16),
            ])),
            W.section(3, W.vec([W.leb(0), W.leb(2)])),
            W.section(6, W.vec([[i32, 0x01, 0x41, 0x00, 0x0B]])),
            W.section(7, W.vec([
                W.name("add") + [0x00] + W.leb(1),
                W.name("pair") + [0x00] + W.leb(2),
                W.name("log") + [0x00] + W.leb(0),
                W.name("mem") + [0x02] + W.leb(0),
            ])),
            W.section(10, W.vec([
                W.leb(7) + [0x00, 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B],
                W.leb(4) + [0x00, 0x00, 0x00, 0x0B],
            ])))
    }

    // MARK: - Core modules

    func testEmptyModule() throws {
        let module = try WasmModule.parse(W.module())
        XCTAssertEqual(module.kind, .module)
        XCTAssertEqual(module.version, 1)
        XCTAssertTrue(module.sections.isEmpty)
        XCTAssertTrue(module.imports.isEmpty)
        XCTAssertTrue(module.exports.isEmpty)
    }

    func testSectionsAndSizes() throws {
        let module = try WasmModule.parse(sampleModule())
        XCTAssertEqual(module.sections.map(\.name), ["Type", "Import", "Function", "Global", "Export", "Code"])
        XCTAssertEqual(module.sections.map(\.id), [1, 2, 3, 6, 7, 10])
        XCTAssertEqual(module.sections[0].offset, 10)
        XCTAssertEqual(module.sections[0].size, 16)
        XCTAssertEqual(module.sections.last?.size, 14)
    }

    func testTypesImportsAndExports() throws {
        let module = try WasmModule.parse(sampleModule())
        XCTAssertEqual(module.types, [
            .function(.init(params: ["i32", "i32"], results: ["i32"])),
            .function(.init(params: ["i64"], results: [])),
            .function(.init(params: [], results: ["f64", "f64"])),
        ])
        XCTAssertEqual(module.functionType(typeIndex: 0)?.description, "(i32, i32) -> i32")
        XCTAssertEqual(module.functionType(typeIndex: 1)?.description, "(i64) -> ()")
        XCTAssertEqual(module.functionType(typeIndex: 2)?.description, "() -> (f64, f64)")
        XCTAssertNil(module.functionType(typeIndex: 3))

        XCTAssertEqual(module.imports, [
            .init(module: "env", name: "log", type: .function(typeIndex: 1)),
            .init(module: "env", name: "memory", type: .memory(.init(
                limits: .init(min: 1, max: 16, is64: false, isShared: false), pageSize: 65_536))),
        ])
        XCTAssertEqual(module.functions, [0, 2])
        XCTAssertEqual(module.globalCount, 1)
        XCTAssertEqual(module.codeCount, 2)
        XCTAssertEqual(module.exports, [
            .init(name: "add", kind: .function, index: 1),
            .init(name: "pair", kind: .function, index: 2),
            .init(name: "log", kind: .function, index: 0),
            .init(name: "mem", kind: .memory, index: 0),
        ])
    }

    func testFunctionIndexSpaceCountsImportsFirst() throws {
        let module = try WasmModule.parse(sampleModule())
        XCTAssertEqual(module.importedFunctionCount, 1)
        XCTAssertEqual(module.functionTypeIndices, [1, 0, 2])
        XCTAssertEqual(module.allMemories.count, 1)
        XCTAssertEqual(module.allMemories.first?.maxBytes, 16 * 65_536)
    }

    func testMemoryLimitsAndFlags() throws {
        let module = try WasmModule.parse(W.module(W.section(5, W.vec([
            [0x00] + W.leb(2),
            [0x03] + W.leb(1) + W.leb(65_536),
            [0x05] + W.leb(1 << 40) + W.leb(1 << 41),
        ]))))
        XCTAssertEqual(module.memories.map(\.limits), [
            .init(min: 2, max: nil, is64: false, isShared: false),
            .init(min: 1, max: 65_536, is64: false, isShared: true),
            .init(min: 1 << 40, max: 1 << 41, is64: true, isShared: false),
        ])
        XCTAssertEqual(module.memories[0].minBytes, 131_072)
        XCTAssertNil(module.memories[0].maxBytes)
        XCTAssertEqual(module.memories[1].maxBytes, 4 << 30)
        // 2^41 pages of 64 KiB is 2^57 bytes: still fits.
        XCTAssertEqual(module.memories[2].maxBytes, 1 << 57)
    }

    func testImportKinds() throws {
        let module = try WasmModule.parse(W.module(
            W.section(1, W.vec([W.funcType([i32], [])])),
            W.section(2, W.vec([
                W.name("env") + W.name("table") + [0x01, 0x70, 0x00] + W.leb(4),
                W.name("env") + W.name("sp") + [0x03, i32, 0x01],
                W.name("env") + W.name("const") + [0x03, 0x6F, 0x00],
                W.name("env") + W.name("oops") + [0x04, 0x00] + W.leb(0),
            ]))))
        XCTAssertEqual(module.imports.map(\.type), [
            .table(.init(elementType: "funcref", limits: .init(min: 4, max: nil, is64: false, isShared: false))),
            .global(.init(valueType: "i32", isMutable: true)),
            .global(.init(valueType: "externref", isMutable: false)),
            .tag(typeIndex: 0),
        ])
        XCTAssertEqual(module.imports.map(\.type.kind.keyword), ["table", "global", "global", "tag"])
    }

    func testReferenceTypesInSignatures() throws {
        let module = try WasmModule.parse(W.module(W.section(1, W.vec([
            [0x60] + W.vec([[0x64, 0x00], [0x63, 0x70]]) + W.vec([[0x6F]]),
        ]))))
        XCTAssertEqual(module.functionType(typeIndex: 0)?.description, "((ref 0), (ref null func)) -> externref")
    }

    func testRecursiveTypeGroupsKeepTheirIndices() throws {
        let module = try WasmModule.parse(W.module(W.section(1, W.vec([
            [0x4E] + W.vec([
                [0x5F] + W.vec([[i32, 0x01], [0x78, 0x00]]),
                [0x50] + W.vec([]) + [0x5E, i64, 0x01],
            ]),
            W.funcType([i32], [i32]),
        ]))))
        XCTAssertEqual(module.types, [
            .structure(fieldCount: 2),
            .array,
            .function(.init(params: ["i32"], results: ["i32"])),
        ])
        XCTAssertNotNil(module.functionType(typeIndex: 2))
    }

    func testStartElementDataAndDataCount() throws {
        let module = try WasmModule.parse(W.module(
            W.section(1, W.vec([W.funcType([], [])])),
            W.section(3, W.vec([W.leb(0)])),
            W.section(8, W.leb(0)),
            W.section(12, W.leb(3)),
            W.section(10, W.vec([W.leb(2) + [0x00, 0x0B]]))))
        XCTAssertEqual(module.startFunction, 0)
        XCTAssertEqual(module.dataCount, 3)
        XCTAssertNil(module.elementCount)
        XCTAssertEqual(module.sections.map(\.name), ["Type", "Function", "Start", "Data count", "Code"])
    }

    // MARK: - Custom sections

    func testNameProducersAndTargetFeatures() throws {
        let moduleName = W.name("demo")
        let functionNames = W.vec([W.leb(0) + W.name("a"), W.leb(1) + W.name("b")])
        let module = try WasmModule.parse(W.module(
            W.custom("name", [0x00] + W.leb(UInt64(moduleName.count)) + moduleName
                + [0x01] + W.leb(UInt64(functionNames.count)) + functionNames),
            W.custom("producers", W.vec([
                W.name("language") + W.vec([W.name("C11") + W.name("")]),
                W.name("processed-by") + W.vec([W.name("clang") + W.name("18.1.0")]),
                W.name("sdk") + W.vec([W.name("wasi-sdk") + W.name("22.0")]),
            ])),
            W.custom("target_features", W.vec([[0x2B] + W.name("simd128"), [0x2D] + W.name("atomics")])),
            W.custom("sourceMappingURL", W.name("demo.wasm.map")),
            W.custom("external_debug_info", W.name("demo.debug.wasm")),
            W.custom(".debug_info", [0x01, 0x02]),
            W.custom(".debug_line", [])))
        XCTAssertEqual(module.moduleName, "demo")
        XCTAssertEqual(module.functionNameCount, 2)
        XCTAssertEqual(module.producerList("language"), ["C11"])
        XCTAssertEqual(module.producerList("processed-by"), ["clang 18.1.0"])
        XCTAssertEqual(module.producerList("sdk"), ["wasi-sdk 22.0"])
        XCTAssertEqual(module.targetFeatures, [.init(prefix: "+", name: "simd128"), .init(prefix: "-", name: "atomics")])
        XCTAssertEqual(module.sourceMappingURL, "demo.wasm.map")
        XCTAssertEqual(module.externalDebugInfo, "demo.debug.wasm")
        XCTAssertEqual(module.debugSections, [".debug_info", ".debug_line"])
        XCTAssertTrue(module.sections.allSatisfy(\.isCustom))
        XCTAssertEqual(module.sections.map(\.name).first, "name")
    }

    func testMalformedCustomSectionContentsAreSkipped() throws {
        let module = try WasmModule.parse(W.module(
            W.custom("producers", W.leb(5)),
            W.section(1, W.vec([W.funcType([], [])]))))
        XCTAssertTrue(module.producers.isEmpty)
        XCTAssertEqual(module.sections.map(\.name), ["producers", "Type"])
    }

    // MARK: - Components

    func testComponentListsTopLevelSections() throws {
        let module = try WasmModule.parse(Data([0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00]
            + W.section(1, W.header)
            + W.section(7, [0x00])
            + W.custom("producers", W.vec([]))
            + W.section(11, [0x00])))
        XCTAssertEqual(module.kind, .component)
        XCTAssertEqual(module.version, 0x0D)
        XCTAssertEqual(module.layer, 1)
        XCTAssertEqual(module.sections.map(\.name), ["Core module", "Type", "producers", "Export"])
        XCTAssertEqual(module.sections[0].size, 8)
        XCTAssertTrue(module.imports.isEmpty)
    }

    // MARK: - Malformed input

    func testRejectsNonWasm() {
        assertRejects([], "empty")
        assertRejects(Array("not wasm".utf8), "text")
        assertRejects([0x00, 0x61, 0x73, 0x6D, 0x01, 0x00], "short header")
        assertRejects([0x00, 0x61, 0x73, 0x6D, 0x02, 0x00, 0x00, 0x00], "unknown version")
        assertRejects([0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x02, 0x00], "unknown layer")
    }

    func testRejectsMalformedLEB128() {
        // A section size that never ends.
        assertRejects(W.header + [0x01, 0x80, 0x80], "unterminated")
        // Six bytes for a 32-bit value.
        assertRejects(W.header + [0x01, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00], "too long")
        // Five bytes whose last one sets bits above 32.
        assertRejects(W.header + [0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F], "overflow")
        // A type count that's too long inside an otherwise sized section.
        assertRejects(W.header + W.section(1, [0x80, 0x80, 0x80, 0x80, 0x80, 0x00]), "count")
        // A 32-bit memory limit that needs more than 32 bits.
        assertRejects(W.header + W.section(5, [0x01, 0x00, 0x80, 0x80, 0x80, 0x80, 0x10]), "limit")
    }

    func testRejectsTruncatedSections() {
        let full = [UInt8](sampleModule())
        // Cut at every point inside the last (code) section's contents.
        for cut in (full.count - 14)..<full.count {
            assertRejects(Array(full[..<cut]), "cut at \(cut)")
        }
        // A section whose declared size runs past the end of the file.
        assertRejects(W.header + [0x01, 0x10, 0x00])
        // A section header with no size.
        assertRejects(W.header + [0x01])
    }

    func testRejectsContentsThatOverrunTheirSection() {
        // Import section declaring two entries but holding one.
        assertRejects(W.header + W.section(2, [0x02] + W.name("a") + W.name("b") + [0x00, 0x00]))
        // Type section: a function type cut off before its results.
        assertRejects(W.header + W.section(1, [0x01, 0x60, 0x01, i32]))
        // Export name longer than the section.
        assertRejects(W.header + W.section(7, [0x01, 0x10, 0x61]))
    }

    func testRejectsStructuralErrors() {
        assertRejects(W.header + W.section(14, []), "unknown section id")
        assertRejects(W.header + W.section(1, W.vec([])) + W.section(1, W.vec([])), "duplicate section")
        assertRejects(W.header + W.section(1, W.vec([[0x55]])), "unknown type form")
        assertRejects(W.header + W.section(7, W.vec([W.name("x") + [0x09, 0x00]])), "unknown export kind")
        assertRejects(W.header + W.section(5, W.vec([[0x01, 0x05, 0x01]])), "max below min")
        assertRejects(W.header + W.section(2, W.vec([W.name("m") + [0x01, 0xFF, 0x00, 0x00]])), "bad name")
        assertRejects(W.header + W.section(0, [0x05, 0x61]), "custom name past section")
    }

    // MARK: - Fixture

    func testReadsTheSampleFixture() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("samples/formats/sample.wasm")
        let module = try WasmModule.read(at: url)
        XCTAssertEqual(module.kind, .module)
        XCTAssertEqual(module.moduleName, "sample")
        XCTAssertEqual(module.imports.map { "\($0.module).\($0.name)" },
                       ["env.log", "env.now", "wasi_snapshot_preview1.proc_exit", "env.__stack_pointer"])
        XCTAssertEqual(module.exports.map(\.name), ["add", "_start", "scale", "memory", "counter"])
        XCTAssertEqual(module.importedFunctionCount, 3)
        let add = try XCTUnwrap(module.exports.first)
        let typeIndex = module.functionTypeIndices[Int(add.index)]
        XCTAssertEqual(module.functionType(typeIndex: typeIndex)?.description, "(i32, i32) -> i32")
        XCTAssertEqual(module.memories.first?.limits, .init(min: 2, max: 256, is64: false, isShared: false))
        XCTAssertEqual(module.producerList("language"), ["Rust 1.82.0"])
        XCTAssertEqual(module.targetFeatures.map(\.name), ["bulk-memory", "mutable-globals", "sign-ext"])
        XCTAssertEqual(module.dataCount, 1)
        XCTAssertEqual(module.codeCount, 3)
    }
}
