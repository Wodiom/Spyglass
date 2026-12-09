import AppKit
import SpyglassKit

/// A Mermaid file drawn as one diagram, fit to the window, by the same
/// Mermaid that draws diagrams in Markdown. `.mmd` is also MultiMarkdown's
/// extension, so a `.mmd` file that doesn't open like a diagram renders as
/// Markdown, its metadata block shown like front matter.
struct MermaidRenderer: PreviewRenderer {

    func makeView(for url: URL, kind: PreviewKind, settings: PreviewSettings) async throws -> NSView {
        let (payload, note) = try await Task.detached(priority: .userInitiated) {
            try Self.prepare(url, settings: settings)
        }.value
        let view = try await WebRenderer.makeView(payload, settings: settings,
                                                  servesLocalImages: payload.mode == .markdown)
        return FallbackViews.withNote(view, note: note)
    }

    nonisolated static func prepare(_ url: URL, settings: PreviewSettings) throws -> (WebPayload, String?) {
        let file = try FilePrefix.read(url, limit: MarkdownRenderer.limit)
        let isMermaidFile = url.pathExtension.lowercased() == "mermaid"
        guard isMermaidFile || MermaidSniffer.isDiagram(file.text) else {
            var (payload, note) = MarkdownRenderer.prepare(file, at: url, settings: settings)
            if let split = MultiMarkdown.splitMetadata(file.text) {
                payload.frontMatter = split.metadata
                payload.text = String(split.body)
            }
            return (payload, note)
        }
        var payload = WebPayload(mode: .mermaid, settings: settings)
        payload.text = file.text
        payload.truncated = file.truncated
        return (payload, PreviewNote.joined([file.shownPart(limit: MarkdownRenderer.limit)]))
    }
}
