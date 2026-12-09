import AppKit
import SwiftUI
import SpyglassKit

/// `.parquet`: rows, row groups, compression and the writer above the
/// schema as a sortable table, with each column's size, null count and
/// encodings taken over every row group. Only the footer is read, so a file
/// of any size opens as fast as a small one.
@MainActor
struct ParquetRenderer: PreviewRenderer {
    /// Fields past this aren't worth a table that slow to sort.
    nonisolated static let rowLimit = 10_000

    func makeView(for url: URL, kind: PreviewKind, settings: PreviewSettings) async throws -> NSView {
        let (summary, grid, note) = try await Task.detached(priority: .userInitiated) {
            let metadata = try ParquetMetadata.read(at: url)
            let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            return (ParquetSummary(metadata, fileSize: fileSize), Self.gridData(metadata), Self.note(for: metadata))
        }.value
        let header = NSHostingView(rootView: DataHeaderView(
            name: url.lastPathComponent, icon: NSWorkspace.shared.icon(forFile: url.path),
            subtitle: summary.subtitle, breakdown: nil,
            highlights: summary.highlights, metadata: summary.metadata))
        return FallbackViews.withNote(HeaderTableView(header: header, table: DataGridView(data: grid)), note: note)
    }

    /// One row per schema field, groups included. Nested fields go by their
    /// path ("tags.list.element"), so a row still says where it belongs once
    /// the table is sorted.
    nonisolated static func gridData(_ metadata: ParquetMetadata) -> GridData {
        let columns = [
            GridColumn(title: "Name"),
            GridColumn(title: "Type", toolTip: "Physical type · what the values mean"),
            GridColumn(title: "Repetition"),
            GridColumn(title: "Size", toolTip: "Compressed size, added up over every row group"),
            GridColumn(title: "Nulls", toolTip: "Null values, added up over every row group"),
            GridColumn(title: "Encodings", toolTip: "Encodings of the values and their levels"),
        ]
        let totals = metadata.columnTotals()
        var paths: [String] = []
        var rows: [[GridCell]] = []
        for field in metadata.fields.prefix(rowLimit) {
            // A parent always comes before its children.
            let path = field.parent.map { paths[$0] + "." + field.element.name } ?? field.element.name
            paths.append(path)
            // A group's size is its leaves'.
            var size: Int64? = field.columns.isEmpty ? nil : 0
            for total in totals[field.columns] {
                size = size.flatMap { sum in total.compressedSize.map { adding(sum, $0) } }
            }
            let leaf = field.isLeaf ? totals[field.columns.lowerBound] : nil
            rows.append([
                .text(path),
                .text(field.element.typeDescription),
                .text(field.element.repetition?.name ?? ""),
                size.map { GridCell.number(byteCountText(UInt64(clamping: $0)), Double($0)) } ?? .text(""),
                leaf?.nullCount.map { GridCell.number($0.formatted(), Double($0)) } ?? .text(""),
                .text(leaf?.encodings.map(\.name).joined(separator: ", ") ?? ""),
            ])
        }
        return GridData(columns: columns, rows: rows)
    }

    nonisolated static func note(for metadata: ParquetMetadata) -> String? {
        guard metadata.fields.count > rowLimit else { return nil }
        return "Showing the first \(rowLimit.formatted()) of \(metadata.fields.count.formatted()) fields"
    }

    private nonisolated static func adding(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : sum
    }
}

/// The header's text, worked out off the main thread.
struct ParquetSummary: Sendable {
    var subtitle: String
    var highlights: [TensorFile.Entry]
    var metadata: [TensorFile.Entry]

    /// The metadata list isn't lazy; a pathological file shouldn't build
    /// thousands of rows.
    static let metadataLimit = 500
    /// Characters of a metadata value shown. pandas' and Arrow's schemas run
    /// to kilobytes.
    static let valueLimit = 120

    init(_ file: ParquetMetadata, fileSize: Int?) {
        var parts = ["Parquet", Self.count(file.rowCount, "row", "rows"),
                     Self.count(file.columnCount, "column", "columns")]
        if let fileSize { parts.append(byteCountText(UInt64(max(0, fileSize)))) }
        subtitle = parts.joined(separator: " · ")

        var highlights = [TensorFile.Entry(key: "Row groups", value: file.rowGroups.count.formatted())]
        let codecs = file.codecs
        if !codecs.isEmpty {
            highlights.append(TensorFile.Entry(key: "Compression", value: codecs.map(\.name).joined(separator: ", ")))
            let compressed = UInt64(clamping: file.compressedSize)
            let uncompressed = UInt64(clamping: file.uncompressedSize)
            if compressed == uncompressed {
                highlights.append(TensorFile.Entry(key: "Data size", value: byteCountText(compressed)))
            } else {
                highlights.append(TensorFile.Entry(key: "Compressed", value: byteCountText(compressed)))
                highlights.append(TensorFile.Entry(key: "Uncompressed", value: byteCountText(uncompressed)))
            }
        }
        if let writer = file.createdBy, !writer.isEmpty {
            highlights.append(TensorFile.Entry(key: "Created by", value: writer))
        }
        self.highlights = highlights

        metadata = file.keyValueMetadata.prefix(Self.metadataLimit).map {
            TensorFile.Entry(key: $0.key, value: $0.value.map(Self.preview) ?? "")
        }
        if file.keyValueMetadata.count > Self.metadataLimit {
            let more = file.keyValueMetadata.count - Self.metadataLimit
            metadata.append(TensorFile.Entry(key: "…", value: "\(more.formatted()) more"))
        }
    }

    /// The start of a value with its whitespace runs closed up, and the
    /// whole value's size when it's cut short.
    static func preview(_ value: String) -> String {
        var text = ""
        var length = 0
        var pendingSpace = false
        for character in value {
            if character.isWhitespace {
                pendingSpace = length > 0
                continue
            }
            if length >= valueLimit {
                return text + "… (\(byteCountText(UInt64(value.utf8.count))))"
            }
            if pendingSpace {
                text.append(" ")
                length += 1
                pendingSpace = false
            }
            text.append(character)
            length += 1
        }
        return text
    }

    private static func count<Value: BinaryInteger>(_ value: Value, _ one: String, _ many: String) -> String {
        "\(value.formatted()) \(value == 1 ? one : many)"
    }
}
