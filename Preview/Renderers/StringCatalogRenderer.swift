import AppKit
import SpyglassKit

/// `.xcstrings`: one row per key, one column per language, under a summary
/// of how far each language is translated. Values that aren't translated
/// yet are tinted, with their state in the tooltip. A file that isn't a
/// catalog shows as JSON.
struct StringCatalogRenderer: PreviewRenderer {

    func makeView(for url: URL, kind: PreviewKind, settings: PreviewSettings) async throws -> NSView {
        let parsed = await Task.detached(priority: .userInitiated) { () -> Result<(GridData, String, String?), Error> in
            Result {
                let catalog = try StringCatalog.read(at: url)
                return (Self.gridData(catalog), Self.summary(catalog), Self.note(for: catalog))
            }
        }.value
        switch parsed {
        case .success(let (data, summary, note)):
            return FallbackViews.withNote(DataGridView.withSummary(summary, data: data), note: note)
        case .failure(is StringCatalogError):
            return try await StructuredRenderer().makeView(for: url, kind: .structured(.json), settings: settings)
        case .failure(let error):
            throw error
        }
    }

    nonisolated static func gridData(_ catalog: StringCatalog) -> GridData {
        let columns = [
            GridColumn(title: "Key", toolTip: nil),
            GridColumn(title: "Comment", toolTip: nil),
        ] + catalog.languages.map { language in
            GridColumn(title: language, toolTip: languageToolTip(language, in: catalog))
        }
        let rows = catalog.entries.map { entry -> [GridCell] in
            [keyCell(entry), .text(entry.comment ?? "")] + catalog.languages.map { language in
                valueCell(entry.localizations[language])
            }
        }
        return GridData(columns: columns, rows: rows)
    }

    private nonisolated static func keyCell(_ entry: StringCatalog.Entry) -> GridCell {
        if entry.isStale {
            return .marked(entry.key, .warning, note: "Stale: no longer found in the source code")
        }
        if !entry.shouldTranslate {
            return .marked(entry.key, .muted, note: "Not for translation")
        }
        return .text(entry.key)
    }

    /// A localization with no string units has no state to show.
    private nonisolated static func valueCell(_ localization: StringCatalog.Localization?) -> GridCell {
        guard let localization else { return .text("") }
        switch localization.state ?? StringCatalog.translated {
        case StringCatalog.translated:
            return .text(localization.text)
        case "stale":
            return .marked(localization.text, .warning, note: "Stale")
        case "needs_review":
            return .marked(localization.text, .warning, note: "Needs review")
        case "new":
            return .marked(localization.text, .muted, note: "New")
        case let state:
            return .marked(localization.text, .muted, note: state)
        }
    }

    /// "French: 40 of 42 translated", or "English: source language".
    private nonisolated static func languageToolTip(_ language: String, in catalog: StringCatalog) -> String {
        let name = Locale.current.localizedString(forIdentifier: language) ?? language
        if language == catalog.sourceLanguage { return "\(name): source language" }
        guard let progress = catalog.progress[language] else { return name }
        return "\(name): \(progress.translated.formatted()) of \(progress.total.formatted()) translated"
    }

    /// "Source: en · 3 languages · 42 keys · de 40/42 (95%), fr 38/42 (90%)"
    nonisolated static func summary(_ catalog: StringCatalog) -> String {
        var parts: [String] = []
        if let source = catalog.sourceLanguage { parts.append("Source: \(source)") }
        parts.append(count(catalog.languages.count, "language", "languages"))
        parts.append(count(catalog.keyCount, "key", "keys"))
        let progress = catalog.languages.compactMap { language -> String? in
            guard let progress = catalog.progress[language] else { return nil }
            let percent = progress.total == 0 ? 100 : progress.translated * 100 / progress.total
            return "\(language) \(progress.translated.formatted())/\(progress.total.formatted()) (\(percent)%)"
        }
        if !progress.isEmpty { parts.append("Translated: " + progress.joined(separator: ", ")) }
        if catalog.entries.contains(where: hasWarning) {
            parts.append("Orange: stale or needs review")
        }
        return parts.joined(separator: " · ")
    }

    private nonisolated static func hasWarning(_ entry: StringCatalog.Entry) -> Bool {
        entry.isStale || entry.localizations.values.contains { $0.state == "stale" || $0.state == "needs_review" }
    }

    nonisolated static func note(for catalog: StringCatalog) -> String? {
        guard catalog.entriesTruncated else { return nil }
        return "Showing the first \(catalog.entries.count.formatted()) of \(catalog.keyCount.formatted()) keys"
    }

    private nonisolated static func count(_ value: Int, _ one: String, _ many: String) -> String {
        "\(value.formatted()) \(value == 1 ? one : many)"
    }
}
