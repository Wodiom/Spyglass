import AppKit
import SpyglassKit

/// GitHub-flavored Markdown with math, Mermaid diagrams and a table of
/// contents, rendered by markdown-it in the web shell. R Markdown and Quarto
/// files are Markdown too, and a TextBundle shows its text document.
struct MarkdownRenderer: PreviewRenderer {

    /// Longer files show their first 5 MB.
    nonisolated static let limit = 5_000_000

    func makeView(for url: URL, kind: PreviewKind, settings: PreviewSettings) async throws -> NSView {
        let (payload, note) = try await Task.detached(priority: .userInitiated) {
            let textURL = try Self.textURL(for: url)
            return Self.prepare(try FilePrefix.read(textURL, limit: Self.limit), at: textURL, settings: settings)
        }.value
        let view = try await WebRenderer.makeView(payload, settings: settings, servesLocalImages: true)
        return FallbackViews.withNote(view, note: note)
    }

    /// The page for `file`, the start of the Markdown file at `url`. Relative
    /// image paths resolve against the file's folder.
    nonisolated static func prepare(_ file: FilePrefix, at url: URL,
                                    settings: PreviewSettings) -> (WebPayload, String?) {
        var payload = WebPayload(mode: .markdown, settings: settings)
        payload.text = file.text
        payload.truncated = file.truncated
        payload.baseURL = url.deletingLastPathComponent().absoluteString
        return (payload, PreviewNote.joined([file.shownPart(limit: limit)]))
    }

    /// The file the text is in: `url` itself, or for a TextBundle its
    /// `text.*` file, beside which the bundle's `assets/` folder lies.
    nonisolated static func textURL(for url: URL) throws -> URL {
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return url }
        guard let text = TextBundle.textFile(in: url) else {
            throw RenderError.unsupported("\(url.lastPathComponent) has no text file")
        }
        return text
    }
}
