import Foundation

public enum EnvFileError: Error, Equatable {
    case notText
    case tooLarge
}

/// A dotenv file, line by line: variables with their values worked out the
/// way dotenv loaders read them, plus the comments and blank lines between,
/// so the preview keeps the file's grouping.
public struct EnvFile: Equatable, Sendable {

    public struct Variable: Equatable, Sendable {
        public var key: String
        public var value: String
        /// Written as `export KEY=…`.
        public var isExported: Bool
        /// A `# comment` after the value.
        public var comment: String?
        /// 1-based line the variable starts on.
        public var line: Int

        public init(key: String, value: String, isExported: Bool = false, comment: String? = nil, line: Int) {
            self.key = key
            self.value = value
            self.isExported = isExported
            self.comment = comment
            self.line = line
        }
    }

    public enum Line: Equatable, Sendable {
        case blank
        /// The text after `#`.
        case comment(String)
        case variable(Variable)
        /// A line that isn't `KEY=value`. Kept whole: a stray line in a
        /// secrets file may be a secret itself.
        case invalid(line: Int, text: String)
    }

    public var lines: [Line]

    public var variables: [Variable] {
        lines.compactMap { if case .variable(let variable) = $0 { return variable } else { return nil } }
    }

    /// Bigger than any real dotenv file.
    public static let sizeLimit = 1024 * 1024

    public static func read(at url: URL) throws -> EnvFile {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: sizeLimit + 1) ?? Data()
        guard data.count <= sizeLimit else { throw EnvFileError.tooLarge }
        guard let text = TextSniffer.decode(data) else { throw EnvFileError.notText }
        return parse(text)
    }

    public static func parse(_ text: String) -> EnvFile {
        var parser = Parser(text)
        return EnvFile(lines: parser.run())
    }

    private struct Parser {
        let chars: [Character]
        var index = 0
        var line = 1

        init(_ text: String) {
            // Swift treats "\r\n" as one Character, so line endings are
            // normalized before splitting into characters.
            chars = Array(text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n"))
            if chars.first == "\u{FEFF}" { index = 1 }
        }

        var atEnd: Bool { index >= chars.count }
        var current: Character? { atEnd ? nil : chars[index] }

        mutating func run() -> [Line] {
            var lines: [Line] = []
            while !atEnd {
                lines.append(parseLine())
            }
            return lines
        }

        /// Reads one logical line, a multi-line quoted value included, and
        /// leaves `index` after its newline.
        mutating func parseLine() -> Line {
            let start = index
            let startLine = line
            skipBlanks()
            guard let first = current, first != "\n" else {
                finishLine()
                return .blank
            }
            if first == "#" {
                index += 1
                let text = restOfLine()
                finishLine()
                return .comment(text.trimmingCharacters(in: .whitespaces))
            }

            var exported = false
            if matches("export"), index + 6 < chars.count, chars[index + 6] == " " || chars[index + 6] == "\t" {
                index += 6
                skipBlanks()
                exported = true
            }

            let keyStart = index
            while let c = current, isKeyCharacter(c) { index += 1 }
            let key = String(chars[keyStart..<index])
            skipBlanks()
            guard !key.isEmpty, let first = key.first, !first.isNumber, current == "=" else {
                index = start
                let text = restOfLine()
                finishLine()
                return .invalid(line: startLine, text: text)
            }
            index += 1

            let afterEquals = index
            skipBlanks()
            var value = ""
            var comment: String?
            switch current {
            case "\"", "'", "`":
                let quote = current!
                if let quoted = readQuoted(quote) {
                    value = quoted
                    skipBlanks()
                    if current == "#" {
                        index += 1
                        comment = restOfLine().trimmingCharacters(in: .whitespaces)
                    }
                } else {
                    // No closing quote: the rest of the line, quote and all.
                    value = restOfLine().trimmingCharacters(in: .whitespaces)
                }
            case "#" where index > afterEquals:
                index += 1
                comment = restOfLine().trimmingCharacters(in: .whitespaces)
            default:
                (value, comment) = readUnquoted()
            }
            finishLine()
            return .variable(Variable(key: key, value: value, isExported: exported, comment: comment, line: startLine))
        }

        /// A quoted value, which may run over several lines. Returns nil,
        /// with `index` unchanged, when the quote is never closed.
        mutating func readQuoted(_ quote: Character) -> String? {
            let start = index
            let startLine = line
            index += 1
            var value = ""
            while let c = current {
                index += 1
                if c == quote { return value }
                if c == "\n" { line += 1 }
                if c == "\\", quote == "\"", let next = current {
                    index += 1
                    switch next {
                    case "n": value.append("\n")
                    case "r": value.append("\r")
                    case "t": value.append("\t")
                    case "\\", "\"", "$", "`": value.append(next)
                    case "\n":
                        // A backslash before a line break joins the lines.
                        line += 1
                    default: value.append("\\"); value.append(next)
                    }
                    continue
                }
                if c == "\\", quote != "\"", current == quote {
                    // dotenv lets a single-quoted value escape its quote.
                    index += 1
                    value.append(quote)
                    continue
                }
                value.append(c)
            }
            index = start
            line = startLine
            return nil
        }

        /// The value runs to the end of the line; a `#` after whitespace
        /// starts a comment, so `#` inside a value (`pa#ss`) stays.
        mutating func readUnquoted() -> (String, String?) {
            let text = restOfLine()
            var previous: Character = "\0"
            for (offset, c) in text.enumerated() {
                if c == "#", previous == " " || previous == "\t" {
                    let cut = text.index(text.startIndex, offsetBy: offset)
                    let comment = text[text.index(after: cut)...].trimmingCharacters(in: .whitespaces)
                    return (text[..<cut].trimmingCharacters(in: .whitespaces), comment)
                }
                previous = c
            }
            return (text.trimmingCharacters(in: .whitespaces), nil)
        }

        func isKeyCharacter(_ c: Character) -> Bool {
            c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "." || c == "-")
        }

        func matches(_ word: String) -> Bool {
            let word = Array(word)
            return index + word.count <= chars.count && Array(chars[index..<index + word.count]) == word
        }

        mutating func skipBlanks() {
            while let c = current, c == " " || c == "\t" { index += 1 }
        }

        /// Text up to, not including, the newline.
        mutating func restOfLine() -> String {
            let start = index
            while let c = current, c != "\n" { index += 1 }
            return String(chars[start..<index])
        }

        /// Skips whatever is left on the line and its newline.
        mutating func finishLine() {
            while let c = current {
                index += 1
                if c == "\n" { line += 1; return }
            }
        }
    }
}
