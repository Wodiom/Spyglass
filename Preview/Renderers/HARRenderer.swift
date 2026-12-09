import AppKit
import SpyglassKit

/// `.har`: the recorded requests as a sortable table under a summary of the
/// whole session. A file that isn't an HTTP archive shows as JSON.
struct HARRenderer: PreviewRenderer {

    func makeView(for url: URL, kind: PreviewKind, settings: PreviewSettings) async throws -> NSView {
        let parsed = await Task.detached(priority: .userInitiated) { () -> Result<(GridData, String, String?), Error> in
            Result {
                let archive = try HTTPArchive.read(at: url)
                return (Self.gridData(archive), Self.summary(archive), Self.note(for: archive))
            }
        }.value
        switch parsed {
        case .success(let (data, summary, note)):
            return FallbackViews.withNote(DataGridView.withSummary(summary, data: data), note: note)
        case .failure(is HTTPArchiveError):
            return try await StructuredRenderer().makeView(for: url, kind: .structured(.json), settings: settings)
        case .failure(let error):
            throw error
        }
    }

    nonisolated static func gridData(_ archive: HTTPArchive) -> GridData {
        let columns = [
            GridColumn(title: "#", toolTip: "Order in the file"),
            GridColumn(title: "Method", toolTip: nil),
            GridColumn(title: "Status", toolTip: nil),
            GridColumn(title: "URL", toolTip: nil),
            GridColumn(title: "Type", toolTip: "Response MIME type"),
            GridColumn(title: "Size", toolTip: "Bytes transferred, or the response body's size when the file doesn't say"),
            GridColumn(title: "Time (ms)", toolTip: "Total time of the request"),
        ]
        let rows = archive.entries.enumerated().map { index, entry -> [GridCell] in
            [
                .number(String(index + 1), Double(index + 1)),
                .text(entry.method),
                statusCell(entry),
                .text(entry.url),
                .text(entry.mimeType ?? ""),
                entry.size.map { .number(byteCountText(UInt64($0)), Double($0)) } ?? .text(""),
                entry.time.map { .number(milliseconds($0), $0) } ?? .text(""),
            ]
        }
        return GridData(columns: columns, rows: rows)
    }

    /// Status 0 is a request that never got a response: blocked, cancelled
    /// or failed.
    private nonisolated static func statusCell(_ entry: HTTPArchive.Entry) -> GridCell {
        switch entry.status {
        case nil:
            return .text("")
        case 0?:
            return .marked("failed", .warning, note: "No response")
        case let status?:
            return .number(String(status), Double(status))
        }
    }

    private nonisolated static func milliseconds(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(value < 10 ? 0...1 : 0...0)))
    }

    /// "42 requests · 1.2 MB transferred · 3.4 s · WebInspector 537.36 · 1 page"
    nonisolated static func summary(_ archive: HTTPArchive) -> String {
        var parts = [count(archive.entryCount, "request", "requests")]
        if let bytes = archive.totalTransferred { parts.append("\(byteCountText(UInt64(bytes))) transferred") }
        if let span = archive.timeSpan { parts.append(duration(span)) }
        if let creator = archive.creator { parts.append(creator) }
        if let browser = archive.browser, browser != archive.creator { parts.append(browser) }
        parts.append(count(archive.pageCount, "page", "pages"))
        return parts.joined(separator: " · ")
    }

    /// "659 ms", "3.4 s", "2 min 5 s".
    nonisolated static func duration(_ milliseconds: Double) -> String {
        if milliseconds < 1_000 { return "\(Int(milliseconds.rounded())) ms" }
        let seconds = milliseconds / 1_000
        if seconds < 60 { return seconds.formatted(.number.precision(.fractionLength(0...1))) + " s" }
        let whole = Int(min(seconds.rounded(), Double(Int.max / 2)))
        if whole < 3_600 { return "\(whole / 60) min \(whole % 60) s" }
        return "\(whole / 3_600) h \(whole % 3_600 / 60) min"
    }

    nonisolated static func note(for archive: HTTPArchive) -> String? {
        guard archive.entriesTruncated else { return nil }
        return "Showing the first \(archive.entries.count.formatted()) of \(archive.entryCount.formatted()) requests"
    }

    private nonisolated static func count(_ value: Int, _ one: String, _ many: String) -> String {
        "\(value.formatted()) \(value == 1 ? one : many)"
    }
}
