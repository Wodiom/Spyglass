import AppKit
import SwiftUI
import SpyglassKit

/// safetensors, GGUF, `.npy` and `.npz`: a summary of the model or arrays
/// (format, tensor and parameter counts, size, dtype mix), its metadata,
/// and every tensor in a sortable table. Only headers are read.
@MainActor
struct TensorRenderer: PreviewRenderer {
    /// Rows past this aren't worth a table that slow to sort.
    nonisolated static let rowLimit = 10_000

    func makeView(for url: URL, kind: PreviewKind, settings: PreviewSettings) async throws -> NSView {
        guard case .tensors(let format) = kind else { throw ArchiveError.unrecognized("Not a tensor file") }
        let (summary, grid, note) = try await Task.detached(priority: .userInitiated) {
            let file = try TensorFile.read(at: url, format: format)
            return (TensorSummary(file), Self.gridData(file), Self.note(for: file))
        }.value
        let header = NSHostingView(rootView: DataHeaderView(
            name: url.lastPathComponent, icon: NSWorkspace.shared.icon(forFile: url.path),
            subtitle: summary.subtitle, breakdown: summary.breakdown,
            highlights: summary.highlights, metadata: summary.metadata))
        return FallbackViews.withNote(HeaderTableView(header: header, table: DataGridView(data: grid)), note: note)
    }

    nonisolated static func gridData(_ file: TensorFile) -> GridData {
        let columns = [GridColumn(title: "Name"), GridColumn(title: "DType"), GridColumn(title: "Shape"),
                       GridColumn(title: "Parameters"), GridColumn(title: "Size")]
        let rows = file.tensors.prefix(rowLimit).map { tensor -> [GridCell] in
            let unknown = GridCell.marked("?", .muted, note: "This array's header couldn't be read")
            var shape = unknown
            if let dims = tensor.shape {
                shape = dims.isEmpty
                    ? .marked("scalar", .muted, note: "A single value with no dimensions")
                    : .text(dims.map(String.init).joined(separator: " × "))
            }
            let parameters = tensor.parameterCount.map { GridCell.number($0.formatted(), Double($0)) } ?? unknown
            let size = tensor.byteCount.map { GridCell.number(byteCountText($0), Double($0)) } ?? unknown
            return [.text(tensor.name), .text(tensor.dtype), shape, parameters, size]
        }
        return GridData(columns: columns, rows: Array(rows))
    }

    nonisolated static func note(for file: TensorFile) -> String? {
        var notes = file.notes
        if file.tensors.count > rowLimit {
            notes.insert("Showing the first \(rowLimit.formatted()) of \(file.tensors.count.formatted()) tensors", at: 0)
        }
        return notes.isEmpty ? nil : notes.joined(separator: ". ")
    }
}

/// The header's text, worked out off the main thread.
struct TensorSummary: Sendable {
    var subtitle: String
    var breakdown: String?
    var highlights: [TensorFile.Entry]
    var metadata: [TensorFile.Entry]

    init(_ file: TensorFile) {
        let count = file.declaredTensorCount
        let noun = file.format == .npz || file.format == .npy
            ? (count == 1 ? "array" : "arrays")
            : (count == 1 ? "tensor" : "tensors")
        var parts = [file.formatName, "\(count.formatted()) \(noun)"]
        let parameters = file.totalParameters
        if parameters > 0, file.format != .npy {
            parts.append("\(Self.compact(parameters)) \(parameters == 1 ? "parameter" : "parameters")")
        }
        let bytes = file.totalBytes
        if bytes > 0 { parts.append(byteCountText(bytes)) }
        subtitle = parts.joined(separator: " · ")

        let shares = file.dtypeShares
        if shares.count > 1 {
            var shown = shares.prefix(6).map { "\($0.dtype) \(Self.percent($0.fraction))" }
            if shares.count > 6 {
                shown.append("other \(Self.percent(shares.dropFirst(6).reduce(0) { $0 + $1.fraction }))")
            }
            breakdown = shown.joined(separator: " · ")
        } else if let only = shares.first, file.format != .npy {
            breakdown = "All \(only.dtype)"
        }
        highlights = file.highlights
        if parameters > 0, file.format != .npy {
            highlights.append(TensorFile.Entry(key: "Parameters", value: parameters.formatted()))
        }
        metadata = Array(file.metadata.prefix(Self.metadataLimit))
        if file.metadata.count > Self.metadataLimit {
            let more = file.metadata.count - Self.metadataLimit
            metadata.append(TensorFile.Entry(key: "…", value: "\(more.formatted()) more"))
        }
    }

    /// The metadata list isn't lazy; a pathological file shouldn't build
    /// thousands of rows.
    static let metadataLimit = 500

    /// "8.03B", "124M", "4.1K", "512".
    static func compact(_ value: UInt64) -> String {
        let units: [(Double, String)] = [(1e12, "T"), (1e9, "B"), (1e6, "M"), (1e3, "K")]
        let number = Double(value)
        for (scale, suffix) in units where number >= scale {
            return (number / scale).formatted(.number.precision(.significantDigits(1...3))) + suffix
        }
        return value.formatted()
    }

    static func percent(_ fraction: Double) -> String {
        if fraction > 0, fraction < 0.005 { return "<1%" }
        return "\(Int((fraction * 100).rounded()))%"
    }
}

/// A summary header above a table; shared by the tensor and Parquet previews.
@MainActor
final class HeaderTableView: NSView {
    init(header: NSView, table: NSView) {
        super.init(frame: .zero)
        for view in [header, table] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            table.topAnchor.constraint(equalTo: header.bottomAnchor),
            table.leadingAnchor.constraint(equalTo: leadingAnchor),
            table.trailingAnchor.constraint(equalTo: trailingAnchor),
            table.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// Icon, name and summary lines, a grid of labeled highlights, then the
/// file's metadata behind a disclosure: the header over a data table.
struct DataHeaderView: View {
    let name: String
    let icon: NSImage
    let subtitle: String
    let breakdown: String?
    let highlights: [TensorFile.Entry]
    let metadata: [TensorFile.Entry]
    @State private var showsMetadata: Bool

    /// Past this many rows the metadata list scrolls in a fixed height.
    private static let metadataRowsBeforeScrolling = 8

    init(name: String, icon: NSImage, subtitle: String, breakdown: String?,
         highlights: [TensorFile.Entry], metadata: [TensorFile.Entry]) {
        self.name = name
        self.icon = icon
        self.subtitle = subtitle
        self.breakdown = breakdown
        self.highlights = highlights
        self.metadata = metadata
        // Short metadata with nothing else to show opens; a GGUF model's
        // dozens of keys wait behind the highlights.
        _showsMetadata = State(initialValue: highlights.isEmpty
            && metadata.count <= Self.metadataRowsBeforeScrolling)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Group {
                        Text(subtitle)
                        if let breakdown { Text(breakdown) }
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            if !highlights.isEmpty {
                highlightGrid
            }
            if !metadata.isEmpty {
                DisclosureGroup(isExpanded: $showsMetadata) {
                    metadataList
                } label: {
                    Text("Metadata (\(metadata.count.formatted()))").font(.headline)
                }
            }
        }
        .textSelection(.enabled)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    /// Two label/value pairs per row.
    private var highlightGrid: some View {
        let pairs = stride(from: 0, to: highlights.count, by: 2).map {
            Array(highlights[$0..<min($0 + 2, highlights.count)])
        }
        return Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            ForEach(pairs.indices, id: \.self) { index in
                GridRow {
                    ForEach(pairs[index].indices, id: \.self) { column in
                        let entry = pairs[index][column]
                        Text(entry.key).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        Text(entry.value).lineLimit(1).truncationMode(.middle).help(entry.value)
                    }
                }
            }
        }
        .font(.callout)
    }

    @ViewBuilder private var metadataList: some View {
        let grid = Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
            ForEach(metadata.indices, id: \.self) { index in
                let entry = metadata[index]
                GridRow {
                    Text(entry.key).foregroundStyle(.secondary)
                    Text(entry.value).lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .font(.callout)
        .padding(.top, 4)
        if metadata.count > Self.metadataRowsBeforeScrolling {
            ScrollView { grid }.frame(height: 180)
        } else {
            grid
        }
    }
}
