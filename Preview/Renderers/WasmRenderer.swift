import AppKit
import SwiftUI
import SpyglassKit

/// WebAssembly modules and components, shown on the same card as Mach-O
/// binaries: General, Memory, Sections, Imports and Exports.
@MainActor
struct WasmRenderer: PreviewRenderer {

    func makeView(for url: URL, kind: PreviewKind, settings: PreviewSettings) async throws -> NSView {
        let card = try await Task.detached(priority: .userInitiated) {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64($0) }
            return BundleCard.wasm(try WasmModule.read(at: url), url: url, fileSize: size)
        }.value
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        return NSHostingView(rootView: BundleCardView(card: card, icon: icon, contents: nil))
    }
}

extension BundleCard {

    /// Imports and exports past this many are left out, with a note.
    static let wasmListLimit = 500

    static func wasm(_ module: WasmModule, url: URL, fileSize: UInt64?) -> BundleCard {
        let isComponent = module.kind == .component
        let language = list(module.producerList("language"), separator: ", ")
        var subtitle = isComponent ? "WebAssembly component" : "WebAssembly module"
        if let language { subtitle += " · " + language }
        var card = BundleCard(title: url.lastPathComponent, subtitle: subtitle)

        card.sections.append(Section(title: "General", rows: generalRows(module, language: language, fileSize: fileSize)))
        if let memory = memorySection(module) { card.sections.append(memory) }
        if !module.sections.isEmpty {
            card.sections.append(Section(
                title: "Sections (\(module.sections.count.formatted()))",
                rows: module.sections.map { section in
                    Row(label: section.isCustom ? "\(section.name) (custom)" : section.name, value: bytes(UInt64(section.size)))
                },
                style: .properties,
                startsCollapsed: module.sections.count > 12))
        }
        if !module.imports.isEmpty {
            card.sections.append(cappedList("Imports", module.imports.map { entry in
                Row(label: "\(entry.module).\(entry.name)", value: importDescription(entry.type, in: module))
            }))
        }
        if !module.exports.isEmpty {
            card.sections.append(cappedList("Exports", module.exports.map { entry in
                Row(label: entry.name, value: exportDescription(entry, in: module))
            }))
        }
        return card
    }

    private static func generalRows(_ module: WasmModule, language: String?, fileSize: UInt64?) -> [Row] {
        guard module.kind == .module else {
            return rows([
                ("Kind", "Component"),
                ("Version", "\(module.version) (layer \(module.layer))"),
                ("Language", language),
                ("Processed by", list(module.producerList("processed-by"), separator: ", ")),
                ("SDK", list(module.producerList("sdk"), separator: ", ")),
                ("Size", fileSize.map(bytes)),
            ])
        }
        let imported = module.importedFunctionCount
        let defined = module.functions.count
        var functions: String?
        if imported + defined > 0 {
            functions = "\(defined.formatted()) defined"
            if imported > 0 { functions! += " · \(imported.formatted()) imported" }
        }
        let features = module.targetFeatures.filter { $0.prefix != "-" }.map(\.name)
        let debug = module.debugSections.isEmpty ? nil
            : "DWARF (\(module.debugSections.count.formatted()) \(module.debugSections.count == 1 ? "section" : "sections"))"
        return rows([
            ("Kind", "Module"),
            ("Version", "\(module.version)"),
            ("Name", module.moduleName),
            ("Language", language),
            ("Processed by", list(module.producerList("processed-by"), separator: ", ")),
            ("SDK", list(module.producerList("sdk"), separator: ", ")),
            ("Types", module.types.isEmpty ? nil : module.types.count.formatted()),
            ("Functions", functions),
            ("Function names", module.functionNameCount.map { $0.formatted() }),
            ("Tables", module.tableCount > 0 ? module.tableCount.formatted() : nil),
            ("Globals", module.globalCount > 0 ? module.globalCount.formatted() : nil),
            ("Tags", module.tagCount.map { $0.formatted() }),
            ("Element segments", module.elementCount.map { $0.formatted() }),
            ("Data segments", module.dataCount.map { $0.formatted() }),
            ("Start function", module.startFunction.map { functionLabel($0, in: module) }),
            ("Features", list(features, separator: ", ")),
            ("Debug info", debug),
            ("Source map", module.sourceMappingURL),
            ("External debug info", module.externalDebugInfo),
            ("Size", fileSize.map(bytes)),
        ])
    }

    /// Every memory in index order, imported ones first.
    private static func memorySection(_ module: WasmModule) -> Section? {
        let memories = module.allMemories
        guard !memories.isEmpty else { return nil }
        let importedCount = memories.count - module.memories.count
        let rows = memories.enumerated().map { index, memory in
            var label = memories.count == 1 ? "Memory" : "Memory \(index)"
            if index < importedCount { label += " (imported)" }
            return Row(label: label, value: memoryDescription(memory))
        }
        return Section(title: "Memory", rows: rows)
    }

    /// "2 pages (128 KB) to 256 pages (16 MB) · shared".
    private static func memoryDescription(_ memory: WasmModule.MemoryType) -> String {
        func amount(_ pages: UInt64, _ size: UInt64?) -> String {
            let count = "\(pages.formatted()) \(pages == 1 ? "page" : "pages")"
            guard pages > 0, let size else { return count }
            return "\(count) (\(bytes(size)))"
        }
        var parts = [amount(memory.limits.min, memory.minBytes)]
        parts[0] += memory.limits.max.map { " to " + amount($0, memory.maxBytes) } ?? ", no maximum"
        if memory.pageSize != 65_536 { parts.append("\(bytes(memory.pageSize)) pages") }
        if memory.limits.is64 { parts.append("64-bit") }
        if memory.limits.isShared { parts.append("shared") }
        return parts.joined(separator: " · ")
    }

    private static func cappedList(_ title: String, _ all: [Row]) -> Section {
        var rows = Array(all.prefix(wasmListLimit))
        if all.count > rows.count {
            rows.append(Row(label: "Showing the first \(rows.count.formatted()) of \(all.count.formatted())", value: ""))
        }
        return Section(title: "\(title) (\(all.count.formatted()))", rows: rows,
                       style: .properties, startsCollapsed: all.count > 12)
    }

    private static func importDescription(_ type: WasmModule.ImportType, in module: WasmModule) -> String {
        switch type {
        case .function(let typeIndex):
            return "func " + signature(typeIndex: typeIndex, in: module)
        case .table(let table):
            return "table \(table.elementType) · \(limitsDescription(table.limits))"
        case .memory(let memory):
            return "memory · " + memoryDescription(memory)
        case .global(let global):
            return "global " + (global.isMutable ? "mut " : "") + global.valueType
        case .tag(let typeIndex):
            return "tag " + signature(typeIndex: typeIndex, in: module)
        }
    }

    private static func exportDescription(_ entry: WasmModule.Export, in module: WasmModule) -> String {
        switch entry.kind {
        case .function:
            let types = module.functionTypeIndices
            guard Int(entry.index) < types.count else { return "func \(entry.index)" }
            return "func " + signature(typeIndex: types[Int(entry.index)], in: module)
        case .memory:
            let memories = module.allMemories
            guard Int(entry.index) < memories.count else { return "memory \(entry.index)" }
            return "memory · " + memoryDescription(memories[Int(entry.index)])
        case .table, .global, .tag:
            return "\(entry.kind.keyword) \(entry.index)"
        }
    }

    private static func signature(typeIndex: UInt32, in module: WasmModule) -> String {
        module.functionType(typeIndex: typeIndex)?.description ?? "(type \(typeIndex))"
    }

    private static func limitsDescription(_ limits: WasmModule.Limits) -> String {
        let range = limits.max.map { "\(limits.min.formatted()) to \($0.formatted())" }
            ?? "\(limits.min.formatted()), no maximum"
        return range + (limits.is64 ? " · 64-bit" : "")
    }

    /// "add (i32, i32) -> i32" for an exported start function, else its index.
    private static func functionLabel(_ index: UInt32, in module: WasmModule) -> String {
        let types = module.functionTypeIndices
        let signature = Int(index) < types.count ? " " + signature(typeIndex: types[Int(index)], in: module) : ""
        if let export = module.exports.first(where: { $0.kind == .function && $0.index == index }) {
            return export.name + signature
        }
        return "Function \(index)" + signature
    }
}
