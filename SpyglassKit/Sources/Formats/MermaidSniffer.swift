import Foundation

/// Tells a Mermaid diagram from other text by how it starts, the way Mermaid
/// itself does: after optional `---` front matter, `%%` comments and
/// `%%{init: …}%%` directives, the first statement names the diagram type.
/// `.mmd` is both Mermaid's extension and MultiMarkdown's; this decides
/// which one a file is.
public enum MermaidSniffer {

    /// How much of the text is looked at. Mermaid refuses to draw anything
    /// longer than 50,000 characters anyway.
    static let scanLimit = 64 * 1024

    /// True when `text` starts the way a Mermaid diagram does.
    public static func isDiagram(_ text: String) -> Bool {
        diagramType(in: text) != nil
    }

    /// The keyword that opens the diagram, such as "flowchart" or
    /// "sequenceDiagram"; nil when `text` doesn't open with one.
    static func diagramType(in text: String) -> String? {
        guard let statement = firstStatement(in: text.prefix(scanLimit)) else { return nil }
        return keywords.first { keyword in
            guard statement.hasPrefix(keyword) else { return false }
            guard let next = statement.dropFirst(keyword.count).first else { return true }
            // "graph TD", "pie title Pets", "graph LR;A-->B", and gitGraph's
            // older "gitGraph:". A colon after anything else is more likely
            // a MultiMarkdown metadata key ("Timeline: Q3").
            return next.isWhitespace || next == ";" || (next == ":" && keyword == "gitGraph")
        }
    }

    /// Diagram types as Mermaid spells them; case matters, as it does to
    /// Mermaid. Covers every type the bundled Mermaid draws, plus ZenUML,
    /// which is a separate plug-in and so gets Mermaid's error instead.
    static let keywords = [
        "graph", "flowchart", "flowchart-elk",
        "sequenceDiagram", "classDiagram", "classDiagram-v2", "stateDiagram", "stateDiagram-v2",
        "erDiagram", "journey", "gantt", "pie", "quadrantChart", "requirementDiagram", "gitGraph",
        "C4Context", "C4Container", "C4Component", "C4Dynamic", "C4Deployment",
        "mindmap", "timeline", "zenuml", "sankey", "sankey-beta", "xychart", "xychart-beta",
        "block", "block-beta", "packet", "packet-beta", "kanban", "architecture", "architecture-beta",
        "radar-beta", "treemap", "treemap-beta", "venn-beta", "ishikawa", "ishikawa-beta",
        "treeView-beta", "usecase-beta", "swimlane-beta", "agentflow-beta", "eventmodeling",
        "wardley-beta", "cynefin-beta", "railroad-beta", "railroad-ebnf-beta", "railroad-abnf-beta",
        "railroad-peg-beta",
    ]

    /// The first line that isn't blank, a `%%` comment or a directive, with
    /// any comment after it cut off. nil when there's no such line, or when
    /// the front matter or a directive never closes.
    static func firstStatement(in text: Substring) -> Substring? {
        var rest = text.drop { $0 == "\u{FEFF}" }

        // Front matter: `---` alone on the first line, closed by the next
        // `---` line at the same indent.
        let (opening, afterOpening) = splitLine(rest)
        let indent = opening.prefix { $0 == " " || $0 == "\t" }
        if trimmingTrailingWhitespace(opening.dropFirst(indent.count)) == "---" {
            rest = afterOpening
            while true {
                guard !rest.isEmpty else { return nil }
                let (line, next) = splitLine(rest)
                rest = next
                if line.hasPrefix(indent), trimmingTrailingWhitespace(line.dropFirst(indent.count)) == "---" { break }
            }
        }

        while true {
            rest = rest.drop(while: \.isWhitespace)
            guard !rest.isEmpty else { return nil }
            if rest.hasPrefix("%%{") {
                // A directive can span several lines.
                guard let end = rest.range(of: "}%%") else { return nil }
                rest = rest[end.upperBound...]
                continue
            }
            let (line, next) = splitLine(rest)
            if line.hasPrefix("%%") {
                rest = next
                continue
            }
            let statement = line.range(of: "%%").map { line[..<$0.lowerBound] } ?? line
            return trimmingTrailingWhitespace(statement)
        }
    }

    /// `text`'s first line, without its line break, and what follows it.
    private static func splitLine(_ text: Substring) -> (line: Substring, rest: Substring) {
        guard let end = text.firstIndex(where: \.isNewline) else { return (text, text[text.endIndex...]) }
        return (text[..<end], text[text.index(after: end)...])
    }

    private static func trimmingTrailingWhitespace(_ text: Substring) -> Substring {
        var text = text
        while let last = text.last, last.isWhitespace { text = text.dropLast() }
        return text
    }
}
