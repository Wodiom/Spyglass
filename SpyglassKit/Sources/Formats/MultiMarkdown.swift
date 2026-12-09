import Foundation

/// MultiMarkdown's metadata block: `Key: value` lines at the very top of a
/// document, ended by a blank line and optionally set between `---` lines
/// (or `---` and `...`). Other Markdown runs those lines into one
/// paragraph, so the Markdown preview shows them apart, like front matter.
public enum MultiMarkdown {

    /// Longer blocks aren't taken for metadata, the same cap the Markdown
    /// preview puts on YAML front matter.
    static let metadataLimit = 64 * 1024

    /// `text` split into its metadata lines (each ending in a line break)
    /// and the document after them; nil when `text` doesn't open with
    /// metadata.
    public static func splitMetadata(_ text: String) -> (metadata: String, body: Substring)? {
        var (line, rest) = splitLine(Substring(text).drop { $0 == "\u{FEFF}" })
        let fenced = trimmed(line) == "---"
        if fenced { (line, rest) = splitLine(rest) }
        guard startsWithKey(line) else { return nil }

        var lines = [line]
        var size = line.utf8.count
        while !rest.isEmpty {
            let (next, after) = splitLine(rest)
            let content = trimmed(next)
            let isFence = content == "---" || content == "..."
            if isFence || content.isEmpty {
                // Only a fence closes a block that a fence opened.
                if fenced && !isFence { return nil }
                return (lines.joined(separator: "\n") + "\n", after)
            }
            // A line that isn't `Key: value` continues the value above it.
            lines.append(next)
            size += next.utf8.count + 1
            guard size <= metadataLimit else { return nil }
            rest = after
        }
        return fenced ? nil : (lines.joined(separator: "\n") + "\n", rest)
    }

    /// The key must start the line: an ASCII letter or digit, then letters,
    /// digits, spaces, hyphens or underscores, then a colon.
    static func startsWithKey(_ line: Substring) -> Bool {
        let scalars = line.unicodeScalars
        guard let first = scalars.first, isASCIIAlphanumeric(first) else { return false }
        for scalar in scalars.dropFirst() {
            if scalar == ":" { return true }
            guard isASCIIAlphanumeric(scalar) || scalar == " " || scalar == "-" || scalar == "_" else { return false }
        }
        return false
    }

    private static func isASCIIAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
    }

    private static func trimmed(_ line: Substring) -> Substring {
        var line = line
        while let last = line.last, last.isWhitespace { line = line.dropLast() }
        return line
    }

    /// `text`'s first line, without its line break, and what follows it.
    private static func splitLine(_ text: Substring) -> (line: Substring, rest: Substring) {
        guard let end = text.firstIndex(where: \.isNewline) else { return (text, text[text.endIndex...]) }
        return (text[..<end], text[text.index(after: end)...])
    }
}
