import AppKit
import SwiftUI
import SpyglassKit

/// `.srt`, `.vtt`, `.ass`/`.ssa`: a summary of the file and every cue as a
/// searchable list of timings and text.
@MainActor
struct SubtitleRenderer: PreviewRenderer {

    func makeView(for url: URL, kind: PreviewKind, settings: PreviewSettings) async throws -> NSView {
        guard case .subtitles(let format) = kind else { throw RenderError.unsupported("not a subtitle file") }
        let model = try await Task.detached(priority: .userInitiated) {
            SubtitleListModel(try SubtitleDocument.read(at: url, format: format))
        }.value
        return NSHostingView(rootView: SubtitleView(model: model, fileName: url.lastPathComponent))
    }
}

/// Everything the view needs, worked out off the main thread so scrolling
/// and filtering never recompute it.
struct SubtitleListModel: Sendable {
    struct Row: Identifiable, Sendable {
        let id: Int
        let cue: SubtitleDocument.Cue
        let overlaps: Bool
        /// Lowercased text and speaker, for filtering.
        let haystack: String
    }

    let document: SubtitleDocument
    let rows: [Row]
    let overlapCount: Int

    init(_ document: SubtitleDocument) {
        self.document = document
        let overlapping = document.overlappingIndexes
        overlapCount = overlapping.count
        rows = document.cues.enumerated().map { i, cue in
            Row(id: i, cue: cue, overlaps: overlapping.contains(i),
                haystack: ((cue.speaker ?? "") + " " + cue.text).lowercased())
        }
    }
}

private struct SubtitleView: View {
    let model: SubtitleListModel
    let fileName: String
    @State private var query = ""

    private var filtered: [SubtitleListModel.Row] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? model.rows : model.rows.filter { $0.haystack.contains(q) }
    }

    var body: some View {
        let rows = filtered
        VStack(spacing: 0) {
            header
            Divider()
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search subtitles", text: $query)
                    .textFieldStyle(.plain)
                if !query.isEmpty {
                    Text("\(rows.count.formatted()) of \(model.rows.count.formatted())")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            Divider()
            if rows.isEmpty {
                Text("No matching cues")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(rows) { row in
                    CueRow(row: row, showsStyle: model.document.styles.count > 1)
                }
                .listStyle(.plain)
            }
        }
        .frame(minWidth: 360, minHeight: 240)
    }

    private var header: some View {
        let doc = model.document
        return VStack(alignment: .leading, spacing: 4) {
            Text(doc.title ?? fileName)
                .font(.title3.weight(.semibold))
                .lineLimit(1).truncationMode(.middle)
            Text(summary).font(.callout).foregroundStyle(.secondary)
            if let first = doc.cues.map(\.start).min() {
                Text("First cue at \(timecode(first)) · last ends at \(timecode(doc.totalDuration))")
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            if !doc.styles.isEmpty {
                Text("Styles: \(doc.styles.joined(separator: ", "))")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            let speakers = doc.speakers
            if !speakers.isEmpty {
                Text("Speakers: \(speakers.joined(separator: ", "))")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
    }

    private var summary: String {
        let doc = model.document
        let name: String
        switch doc.format {
        case .srt: name = "SubRip"
        case .webvtt: name = "WebVTT"
        case .ass: name = "Advanced SubStation Alpha"
        }
        let count = doc.cues.count
        var parts = [name, "\(count.formatted()) \(count == 1 ? "cue" : "cues")",
                     duration(doc.totalDuration)]
        if model.overlapCount > 0 { parts.append("\(model.overlapCount.formatted()) overlapping") }
        return parts.joined(separator: " · ")
    }
}

private struct CueRow: View {
    let row: SubtitleListModel.Row
    let showsStyle: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(timecode(row.cue.start)) → \(timecode(row.cue.end))")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(row.overlaps ? Color.orange : Color.secondary)
                Text(String(format: "%.2f s", row.cue.duration))
                    .font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
            }
            .help(row.overlaps ? "Overlaps another cue" : "")
            VStack(alignment: .leading, spacing: 2) {
                if let label = label {
                    Text(label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
                Text(row.cue.text.isEmpty ? " " : row.cue.text)
                    .italic(row.cue.isItalic)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 2)
        .overlay(alignment: .leading) {
            if row.overlaps {
                Capsule().fill(Color.orange.opacity(0.7)).frame(width: 2).offset(x: -6)
            }
        }
    }

    private var label: String? {
        let parts = [row.cue.speaker, showsStyle ? row.cue.style : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// `1:02:03.450`, or `02:03.450` under an hour.
private func timecode(_ seconds: Double) -> String {
    let ms = Int((seconds * 1000).rounded())
    let h = ms / 3_600_000, m = ms / 60_000 % 60, s = ms / 1000 % 60, f = ms % 1000
    return h > 0 ? String(format: "%d:%02d:%02d.%03d", h, m, s, f)
                 : String(format: "%02d:%02d.%03d", m, s, f)
}

private func duration(_ seconds: Double) -> String {
    Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
}
