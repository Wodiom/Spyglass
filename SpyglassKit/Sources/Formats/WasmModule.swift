import Foundation

/// The structure of a WebAssembly binary: its sections, the signatures in
/// its type section, what it imports and exports, its memories, and the
/// toolchain metadata in its custom sections. Function bodies and data
/// aren't decoded. A component-model binary only has its top-level
/// sections listed.
public struct WasmModule: Equatable, Sendable {

    public enum Kind: Equatable, Sendable {
        case module, component
    }

    public struct Section: Equatable, Sendable {
        public var id: UInt8
        /// "Type", "Import", …; a custom section's own name.
        public var name: String
        public var isCustom: Bool
        /// Where the section's contents start in the file.
        public var offset: Int
        public var size: Int
    }

    /// Parameter and result types, as written in the text format
    /// ("i32", "funcref", "(ref null 3)").
    public struct FunctionType: Equatable, Sendable, CustomStringConvertible {
        public var params: [String]
        public var results: [String]

        /// "(i32, i32) -> i64"; "() -> ()" for no parameters or results.
        public var description: String {
            let params = "(" + self.params.joined(separator: ", ") + ")"
            switch results.count {
            case 0: return params + " -> ()"
            case 1: return params + " -> " + results[0]
            default: return params + " -> (" + results.joined(separator: ", ") + ")"
            }
        }
    }

    /// An entry of the type section. Garbage-collection proposal structs
    /// and arrays take up type indices too, so they're kept in place.
    public enum CompositeType: Equatable, Sendable {
        case function(FunctionType)
        case structure(fieldCount: Int)
        case array
    }

    public struct Limits: Equatable, Sendable {
        public var min: UInt64
        public var max: UInt64?
        /// memory64 / table64: limits are 64-bit.
        public var is64: Bool
        public var isShared: Bool
    }

    public struct MemoryType: Equatable, Sendable {
        public var limits: Limits
        /// 64 KiB unless the module uses the custom-page-sizes proposal.
        public var pageSize: UInt64

        /// nil when the product doesn't fit in 64 bits.
        public var minBytes: UInt64? { Self.bytes(limits.min, pageSize) }
        public var maxBytes: UInt64? { limits.max.flatMap { Self.bytes($0, pageSize) } }

        private static func bytes(_ pages: UInt64, _ pageSize: UInt64) -> UInt64? {
            let (product, overflow) = pages.multipliedReportingOverflow(by: pageSize)
            return overflow ? nil : product
        }
    }

    public struct TableType: Equatable, Sendable {
        public var elementType: String
        public var limits: Limits
    }

    public struct GlobalType: Equatable, Sendable {
        public var valueType: String
        public var isMutable: Bool
    }

    public enum ExternalKind: Equatable, Sendable {
        case function, table, memory, global, tag

        /// The text-format keyword: "func", "table", "memory", "global", "tag".
        public var keyword: String {
            switch self {
            case .function: return "func"
            case .table: return "table"
            case .memory: return "memory"
            case .global: return "global"
            case .tag: return "tag"
            }
        }
    }

    public enum ImportType: Equatable, Sendable {
        case function(typeIndex: UInt32)
        case table(TableType)
        case memory(MemoryType)
        case global(GlobalType)
        case tag(typeIndex: UInt32)

        public var kind: ExternalKind {
            switch self {
            case .function: return .function
            case .table: return .table
            case .memory: return .memory
            case .global: return .global
            case .tag: return .tag
            }
        }
    }

    public struct Import: Equatable, Sendable {
        public var module: String
        public var name: String
        public var type: ImportType
    }

    public struct Export: Equatable, Sendable {
        public var name: String
        public var kind: ExternalKind
        public var index: UInt32
    }

    /// One field of the `producers` section ("language", "processed-by",
    /// "sdk") and the tools it names.
    public struct ProducerField: Equatable, Sendable {
        public struct Tool: Equatable, Sendable {
            public var name: String
            public var version: String
        }

        public var name: String
        public var tools: [Tool]
    }

    /// An entry of `target_features`: prefix "+" (used), "-" (must not be
    /// used) or "=" (required), and the feature name.
    public struct TargetFeature: Equatable, Sendable {
        public var prefix: String
        public var name: String
    }

    public var kind: Kind
    /// The header's version field: 1 for core modules.
    public var version: UInt16
    /// The component-model layer; 0 for core modules.
    public var layer: UInt16
    public var sections: [Section] = []

    public var types: [CompositeType] = []
    public var imports: [Import] = []
    /// The type index of each function the module defines (not imports).
    public var functions: [UInt32] = []
    /// Declared table count; `tables` can be shorter when an entry has an
    /// initializer expression, which isn't decoded.
    public var tableCount = 0
    public var tables: [TableType] = []
    public var memories: [MemoryType] = []
    public var globalCount = 0
    public var exports: [Export] = []
    public var startFunction: UInt32?
    public var elementCount: Int?
    /// From the data count section, or the data section that follows it.
    public var dataCount: Int?
    public var codeCount: Int?
    public var tagCount: Int?

    // Custom sections
    public var moduleName: String?
    public var functionNameCount: Int?
    public var producers: [ProducerField] = []
    public var targetFeatures: [TargetFeature] = []
    public var sourceMappingURL: String?
    public var externalDebugInfo: String?
    /// Names of the DWARF `.debug_*` sections present.
    public var debugSections: [String] = []

    static let magic: [UInt8] = [0x00, 0x61, 0x73, 0x6D]

    // MARK: - Index spaces

    public var importedFunctionCount: Int {
        imports.reduce(0) { $0 + ($1.type.kind == .function ? 1 : 0) }
    }

    /// The type index of every function in the function index space:
    /// imported functions first, then the module's own.
    public var functionTypeIndices: [UInt32] {
        imports.compactMap { entry -> UInt32? in
            if case .function(let index) = entry.type { return index }
            return nil
        } + functions
    }

    /// Imported memories first, then the module's own: the memory index space.
    public var allMemories: [MemoryType] {
        imports.compactMap { entry -> MemoryType? in
            if case .memory(let memory) = entry.type { return memory }
            return nil
        } + memories
    }

    public func functionType(typeIndex: UInt32) -> FunctionType? {
        guard Int(typeIndex) < types.count, case .function(let type) = types[Int(typeIndex)] else { return nil }
        return type
    }

    /// The `producers` tools of one field, "Rust 1.76.0, C 17".
    public func producerList(_ field: String) -> [String] {
        producers.filter { $0.name == field }.flatMap(\.tools).map { tool in
            tool.version.isEmpty ? tool.name : "\(tool.name) \(tool.version)"
        }
    }

    // MARK: - Reading

    public static func read(at url: URL) throws -> WasmModule {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .alwaysMapped)
        } catch {
            throw ArchiveError.unrecognized("Can't open \(url.lastPathComponent)")
        }
        return try parse(data)
    }

    public static func parse(_ data: Data) throws -> WasmModule {
        try data.withUnsafeBytes { try parse($0) }
    }

    static func parse(_ buffer: UnsafeRawBufferPointer) throws -> WasmModule {
        guard buffer.starts(with: magic) else { throw ArchiveError.unrecognized("Not a WebAssembly file") }
        guard buffer.count >= 8 else { throw ArchiveError.truncated("The file ends inside the WebAssembly header") }
        var cursor = ByteCursor(buffer, offset: 4)
        let version = try cursor.u16le()
        let layer = try cursor.u16le()
        var module: WasmModule
        switch layer {
        case 0:
            guard version == 1 else {
                throw ArchiveError.unsupported("WebAssembly version \(version) isn't supported")
            }
            module = WasmModule(kind: .module, version: version, layer: layer)
        case 1:
            module = WasmModule(kind: .component, version: version, layer: layer)
        default:
            throw ArchiveError.unsupported("WebAssembly layer \(layer) isn't supported")
        }

        var seen = Set<UInt8>()
        while cursor.remaining > 0 {
            let id = try cursor.u8()
            let size: Int
            do {
                size = Int(try cursor.wasmLEB(bits: 32))
            } catch ArchiveError.truncated {
                throw ArchiveError.truncated("The file ends inside a section header")
            }
            let offset = cursor.offset
            let name = module.kind == .module ? Self.coreSectionName(id) : Self.componentSectionName(id)
            guard size <= cursor.remaining else {
                throw ArchiveError.truncated("The \(name ?? (id == 0 ? "custom" : "id \(id)")) section runs past the end of the file")
            }
            var body = ByteCursor(UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + size)]))
            try cursor.skip(size)

            if id == 0 {
                let customName: String
                do {
                    customName = try body.wasmName()
                } catch ArchiveError.truncated {
                    throw ArchiveError.corrupt("A custom section's name runs past the section")
                }
                module.readCustom(customName, &body)
                module.sections.append(Section(id: id, name: customName, isCustom: true, offset: offset, size: size))
                continue
            }

            if module.kind == .component {
                module.sections.append(Section(id: id, name: name ?? "Unknown (id \(id))", isCustom: false,
                                               offset: offset, size: size))
                continue
            }
            guard let known = name else {
                throw ArchiveError.corrupt("Unknown WebAssembly section id \(id)")
            }
            guard seen.insert(id).inserted else {
                throw ArchiveError.corrupt("The module has more than one \(known) section")
            }
            do {
                try module.readSection(id, &body)
            } catch ArchiveError.truncated {
                throw ArchiveError.corrupt("The \(known) section runs past its declared size")
            }
            module.sections.append(Section(id: id, name: known, isCustom: false, offset: offset, size: size))
        }
        return module
    }

    static func coreSectionName(_ id: UInt8) -> String? {
        switch id {
        case 1: return "Type"
        case 2: return "Import"
        case 3: return "Function"
        case 4: return "Table"
        case 5: return "Memory"
        case 6: return "Global"
        case 7: return "Export"
        case 8: return "Start"
        case 9: return "Element"
        case 10: return "Code"
        case 11: return "Data"
        case 12: return "Data count"
        case 13: return "Tag"
        default: return nil
        }
    }

    static func componentSectionName(_ id: UInt8) -> String? {
        switch id {
        case 1: return "Core module"
        case 2: return "Core instance"
        case 3: return "Core type"
        case 4: return "Component"
        case 5: return "Instance"
        case 6: return "Alias"
        case 7: return "Type"
        case 8: return "Canonical function"
        case 9: return "Start"
        case 10: return "Import"
        case 11: return "Export"
        case 12: return "Value"
        default: return nil
        }
    }

    // MARK: - Known sections

    private mutating func readSection(_ id: UInt8, _ body: inout ByteCursor) throws {
        switch id {
        case 1:
            for _ in 0..<(try body.wasmCount()) {
                try Self.readRecursiveType(&body, into: &types)
            }
        case 2:
            for _ in 0..<(try body.wasmCount()) {
                let module = try body.wasmName()
                let name = try body.wasmName()
                imports.append(Import(module: module, name: name, type: try Self.readImportType(&body)))
            }
        case 3:
            let count = try body.wasmCount()
            functions.reserveCapacity(count)
            for _ in 0..<count { functions.append(try body.wasmU32()) }
        case 4:
            tableCount = try body.wasmCount()
            for _ in 0..<tableCount {
                // A table with an initializer expression (0x40 0x00 prefix)
                // would need the expression decoded to find the next entry.
                if body.remaining > 0, body.base[body.offset] == 0x40 { break }
                tables.append(try Self.readTableType(&body))
            }
        case 5:
            for _ in 0..<(try body.wasmCount()) { memories.append(try Self.readMemoryType(&body)) }
        case 6:
            globalCount = try body.wasmCount()
        case 7:
            for _ in 0..<(try body.wasmCount()) {
                let name = try body.wasmName()
                let kind = try Self.readExternalKind(&body)
                exports.append(Export(name: name, kind: kind, index: try body.wasmU32()))
            }
        case 8:
            startFunction = try body.wasmU32()
        case 9:
            elementCount = try body.wasmCount()
        case 10:
            codeCount = try body.wasmCount()
        case 11:
            dataCount = try body.wasmCount()
        case 12:
            dataCount = Int(try body.wasmU32())
        case 13:
            tagCount = try body.wasmCount()
        default:
            break
        }
    }

    /// A type section entry: a function, struct or array type, possibly
    /// wrapped in a subtype declaration or a recursive group.
    private static func readRecursiveType(_ body: inout ByteCursor, into types: inout [CompositeType]) throws {
        let form = try body.u8()
        if form == 0x4E {
            for _ in 0..<(try body.wasmCount()) {
                types.append(try readSubType(try body.u8(), &body))
            }
        } else {
            types.append(try readSubType(form, &body))
        }
    }

    private static func readSubType(_ form: UInt8, _ body: inout ByteCursor) throws -> CompositeType {
        guard form == 0x50 || form == 0x4F else { return try readCompositeType(form, &body) }
        for _ in 0..<(try body.wasmCount()) { _ = try body.wasmU32() }
        return try readCompositeType(try body.u8(), &body)
    }

    private static func readCompositeType(_ form: UInt8, _ body: inout ByteCursor) throws -> CompositeType {
        switch form {
        case 0x60:
            var params: [String] = []
            for _ in 0..<(try body.wasmCount()) { params.append(try readValueType(&body)) }
            var results: [String] = []
            for _ in 0..<(try body.wasmCount()) { results.append(try readValueType(&body)) }
            return .function(FunctionType(params: params, results: results))
        case 0x5F:
            let count = try body.wasmCount()
            for _ in 0..<count { try readFieldType(&body) }
            return .structure(fieldCount: count)
        case 0x5E:
            try readFieldType(&body)
            return .array
        default:
            throw ArchiveError.corrupt(String(format: "Unknown type form 0x%02X in the type section", form))
        }
    }

    private static func readFieldType(_ body: inout ByteCursor) throws {
        let storage = try body.u8()
        if storage != 0x78 && storage != 0x77 {  // i8, i16
            body.offset -= 1
            _ = try readValueType(&body)
        }
        guard try body.u8() <= 1 else { throw ArchiveError.corrupt("A struct field's mutability is invalid") }
    }

    private static func readValueType(_ body: inout ByteCursor) throws -> String {
        let code = try body.u8()
        switch code {
        case 0x7F: return "i32"
        case 0x7E: return "i64"
        case 0x7D: return "f32"
        case 0x7C: return "f64"
        case 0x7B: return "v128"
        case 0x64: return "(ref \(try readHeapType(&body)))"
        case 0x63: return "(ref null \(try readHeapType(&body)))"
        default:
            if let heap = abstractHeapType(code) { return heap + "ref" }
            throw ArchiveError.corrupt(String(format: "Unknown value type 0x%02X", code))
        }
    }

    private static func readHeapType(_ body: inout ByteCursor) throws -> String {
        let value = try body.wasmSLEB33()
        if value >= 0 { return String(value) }
        let code = UInt8(truncatingIfNeeded: value & 0x7F)
        guard let name = abstractHeapType(code) else {
            throw ArchiveError.corrupt(String(format: "Unknown heap type 0x%02X", code))
        }
        return name
    }

    private static func abstractHeapType(_ code: UInt8) -> String? {
        switch code {
        case 0x70: return "func"
        case 0x6F: return "extern"
        case 0x6E: return "any"
        case 0x6D: return "eq"
        case 0x6C: return "i31"
        case 0x6B: return "struct"
        case 0x6A: return "array"
        case 0x69: return "exn"
        case 0x73: return "nofunc"
        case 0x72: return "noextern"
        case 0x71: return "none"
        case 0x74: return "noexn"
        default: return nil
        }
    }

    private static func readLimits(_ body: inout ByteCursor) throws -> (Limits, pageSizeLog2: UInt32?) {
        let flags = try body.u8()
        guard flags & ~0x0F == 0 else {
            throw ArchiveError.corrupt(String(format: "Invalid limits flags 0x%02X", flags))
        }
        let is64 = flags & 0x04 != 0
        let bits = is64 ? 64 : 32
        let min = try body.wasmLEB(bits: bits)
        let max = flags & 0x01 != 0 ? try body.wasmLEB(bits: bits) : nil
        if let max, max < min { throw ArchiveError.corrupt("A maximum size is below its minimum") }
        let pageSizeLog2 = flags & 0x08 != 0 ? try body.wasmU32() : nil
        return (Limits(min: min, max: max, is64: is64, isShared: flags & 0x02 != 0), pageSizeLog2)
    }

    private static func readMemoryType(_ body: inout ByteCursor) throws -> MemoryType {
        let (limits, log2) = try readLimits(&body)
        let shift = log2 ?? 16
        guard shift < 64 else { throw ArchiveError.corrupt("A memory's page size is invalid") }
        return MemoryType(limits: limits, pageSize: 1 << UInt64(shift))
    }

    private static func readTableType(_ body: inout ByteCursor) throws -> TableType {
        let element = try readValueType(&body)
        return TableType(elementType: element, limits: try readLimits(&body).0)
    }

    private static func readExternalKind(_ body: inout ByteCursor) throws -> ExternalKind {
        let code = try body.u8()
        switch code {
        case 0: return .function
        case 1: return .table
        case 2: return .memory
        case 3: return .global
        case 4: return .tag
        default: throw ArchiveError.corrupt(String(format: "Unknown external kind 0x%02X", code))
        }
    }

    private static func readImportType(_ body: inout ByteCursor) throws -> ImportType {
        switch try readExternalKind(&body) {
        case .function:
            return .function(typeIndex: try body.wasmU32())
        case .table:
            return .table(try readTableType(&body))
        case .memory:
            return .memory(try readMemoryType(&body))
        case .global:
            let type = try readValueType(&body)
            let mutability = try body.u8()
            guard mutability <= 1 else { throw ArchiveError.corrupt("A global's mutability is invalid") }
            return .global(GlobalType(valueType: type, isMutable: mutability == 1))
        case .tag:
            guard try body.u8() == 0 else { throw ArchiveError.corrupt("A tag's attribute is invalid") }
            return .tag(typeIndex: try body.wasmU32())
        }
    }

    // MARK: - Custom sections

    /// Custom sections are informational, so a malformed one is skipped
    /// rather than failing the whole file.
    private mutating func readCustom(_ name: String, _ body: inout ByteCursor) {
        switch name {
        case "name":
            readNames(&body)
        case "producers":
            if let fields = try? Self.readProducers(&body) { producers += fields }
        case "target_features":
            if let features = try? Self.readTargetFeatures(&body) { targetFeatures = features }
        case "sourceMappingURL":
            sourceMappingURL = try? body.wasmName()
        case "external_debug_info":
            externalDebugInfo = try? body.wasmName()
        default:
            if name.hasPrefix(".debug_") { debugSections.append(name) }
        }
    }

    /// The module name, and how many functions have names. Local and
    /// other names aren't counted.
    private mutating func readNames(_ body: inout ByteCursor) {
        while body.remaining > 0 {
            guard let id = try? body.u8(), let size = try? Int(body.wasmU32()), size <= body.remaining,
                  let contents = try? body.bytes(size) else { return }
            var sub = ByteCursor(contents)
            switch id {
            case 0: moduleName = try? sub.wasmName()
            case 1: functionNameCount = try? sub.wasmCount()
            default: break
            }
        }
    }

    private static func readProducers(_ body: inout ByteCursor) throws -> [ProducerField] {
        var fields: [ProducerField] = []
        for _ in 0..<(try body.wasmCount()) {
            let name = try body.wasmName()
            var tools: [ProducerField.Tool] = []
            for _ in 0..<(try body.wasmCount()) {
                tools.append(ProducerField.Tool(name: try body.wasmName(), version: try body.wasmName()))
            }
            fields.append(ProducerField(name: name, tools: tools))
        }
        return fields
    }

    private static func readTargetFeatures(_ body: inout ByteCursor) throws -> [TargetFeature] {
        var features: [TargetFeature] = []
        for _ in 0..<(try body.wasmCount()) {
            let prefix = String(UnicodeScalar(try body.u8()))
            features.append(TargetFeature(prefix: prefix, name: try body.wasmName()))
        }
        return features
    }
}

private extension ByteCursor {

    /// An unsigned LEB128 integer of at most `bits` bits. Too many bytes,
    /// or set bits past the limit in the last byte, are malformed.
    mutating func wasmLEB(bits: Int) throws -> UInt64 {
        var result: UInt64 = 0
        var shift = 0
        while true {
            let byte = try u8()
            let payload = UInt64(byte & 0x7F)
            if shift + 7 > bits {
                guard byte & 0x80 == 0, payload >> (bits - shift) == 0 else {
                    throw ArchiveError.corrupt("An integer is encoded with too many bytes")
                }
                return result | payload << shift
            }
            result |= payload << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
    }

    mutating func wasmU32() throws -> UInt32 {
        UInt32(try wasmLEB(bits: 32))
    }

    /// A vector length. Every element here takes at least a byte, so a
    /// count above the bytes left can't be right and would only make the
    /// caller loop or allocate for nothing.
    mutating func wasmCount() throws -> Int {
        let count = Int(try wasmU32())
        guard count <= remaining else { throw ArchiveError.truncated("A vector runs past the end of its section") }
        return count
    }

    /// A signed 33-bit LEB128 integer: the encoding of heap types.
    mutating func wasmSLEB33() throws -> Int64 {
        var result: Int64 = 0
        var shift: Int64 = 0
        while true {
            let byte = try u8()
            result |= Int64(byte & 0x7F) << shift
            shift += 7
            if byte & 0x80 == 0 {
                if byte & 0x40 != 0 { result |= -1 << shift }
                return result
            }
            guard shift < 35 else { throw ArchiveError.corrupt("An integer is encoded with too many bytes") }
        }
    }

    /// A length-prefixed UTF-8 name.
    mutating func wasmName() throws -> String {
        let length = Int(try wasmU32())
        guard let name = String(bytes: try bytes(length), encoding: .utf8) else {
            throw ArchiveError.corrupt("A name isn't valid UTF-8")
        }
        return name
    }
}
