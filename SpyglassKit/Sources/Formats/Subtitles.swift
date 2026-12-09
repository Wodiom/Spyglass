import Foundation

/// A parsed subtitle file: SubRip (`.srt`), WebVTT (`.vtt`) or Advanced
/// SubStation Alpha (`.ass`, `.ssa`). Text comes out plain, with markup
/// stripped; italics survive as a flag because that's the one styling
/// choice that changes meaning (songs, off-screen voices, signs).
public struct SubtitleDocument: Equatable, Sendable {
    public struct Cue: Equatable, Sendable {
        /// Seconds from the start of the video.
        public var start: Double
        public var end: Double
        public var text: String
        public var isItalic: Bool
        /// VTT `<v Name>` voice, or the ASS `Name` field.
        public var speaker: String?
        /// ASS style name.
        public var style: String?

        public init(start: Double, end: Double, text: String, isItalic: Bool = false,
                    speaker: String? = nil, style: String? = nil) {
            self.start = start
            self.end = end
            self.text = text
            self.isItalic = isItalic
            self.speaker = speaker
            self.style = style
        }

        public var duration: Double { max(0, end - start) }
    }

    public var format: SubtitleFormat
    /// ASS `Title:` from `[Script Info]`.
    public var title: String?
    /// ASS style names in file order.
    public var styles: [String]
    public var cues: [Cue]

    public init(format: SubtitleFormat, title: String? = nil, styles: [String] = [], cues: [Cue]) {
        self.format = format
        self.title = title
        self.styles = styles
        self.cues = cues
    }

    /// Distinct speakers in order of first appearance.
    public var speakers: [String] {
        var seen = Set<String>()
        return cues.compactMap(\.speaker).filter { seen.insert($0).inserted }
    }

    /// End of the last cue to finish.
    public var totalDuration: Double { cues.map(\.end).max() ?? 0 }

    /// Indexes of cues whose time range overlaps any other cue's.
    public var overlappingIndexes: Set<Int> {
        let order = cues.indices.sorted { cues[$0].start < cues[$1].start }
        var result = Set<Int>()
        var latest: (index: Int, end: Double)?
        for i in order {
            if let prev = latest, cues[i].start < prev.end {
                result.insert(i)
                result.insert(prev.index)
            }
            if latest == nil || cues[i].end > latest!.end { latest = (i, cues[i].end) }
        }
        return result
    }

    public static func read(at url: URL, format: SubtitleFormat) throws -> SubtitleDocument {
        try parse(decode(try Data(contentsOf: url)), format: format)
    }

    public static func parse(_ text: String, format: SubtitleFormat) throws -> SubtitleDocument {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let doc: SubtitleDocument
        switch format {
        case .srt: doc = parseSRT(normalized)
        case .webvtt: doc = try parseVTT(normalized)
        case .ass: doc = parseASS(normalized)
        }
        guard !doc.cues.isEmpty else { throw SubtitleError.noCues }
        return doc
    }

    /// UTF-8 or UTF-16 by BOM, then UTF-8, then Windows-1252, which decodes
    /// any byte sequence and is what most old non-Unicode subtitles are.
    public static func decode(_ data: Data) -> String {
        let bytes = [UInt8](data.prefix(3))
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(decoding: data.dropFirst(3), as: UTF8.self)
        }
        if bytes.starts(with: [0xFF, 0xFE]), let s = String(data: data.dropFirst(2), encoding: .utf16LittleEndian) {
            return s
        }
        if bytes.starts(with: [0xFE, 0xFF]), let s = String(data: data.dropFirst(2), encoding: .utf16BigEndian) {
            return s
        }
        if let s = String(data: data, encoding: .utf8) { return s }
        return String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }

    // MARK: - Timestamps

    /// `hh:mm:ss,ttt`, `hh:mm:ss.ttt`, `mm:ss.ttt` (VTT short form) and the
    /// ASS `h:mm:ss.cc`. The fraction is read as a decimal, so `.5`, `.50`
    /// and `.500` all mean half a second.
    static func timestamp(_ raw: Substring) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3,
              let seconds = Double(parts.last!), seconds >= 0 else { return nil }
        var total = seconds
        var multiplier = 60.0
        for part in parts.dropLast().reversed() {
            guard let value = Int(part), value >= 0 else { return nil }
            total += Double(value) * multiplier
            multiplier *= 60
        }
        return total
    }

    /// `start --> end [settings]`.
    static func timing(_ line: Substring) -> (Double, Double)? {
        guard let arrow = line.range(of: "-->") else { return nil }
        let endField = line[arrow.upperBound...].split(separator: " ", omittingEmptySubsequences: true).first ?? ""
        guard let start = timestamp(line[..<arrow.lowerBound]), let end = timestamp(endField) else { return nil }
        return (start, end)
    }

    // MARK: - SRT

    static func parseSRT(_ text: String) -> SubtitleDocument {
        var cues: [Cue] = []
        for block in blocks(text) {
            // The index line is optional in practice; find the timing line.
            guard let t = block.firstIndex(where: { $0.contains("-->") }),
                  let (start, end) = timing(block[t]) else { continue }
            let body = block[(t + 1)...].joined(separator: "\n")
            let (plain, italic, speaker) = stripHTMLTags(body)
            cues.append(Cue(start: start, end: end, text: plain, isItalic: italic, speaker: speaker))
        }
        return SubtitleDocument(format: .srt, cues: cues)
    }

    // MARK: - WebVTT

    static func parseVTT(_ text: String) throws -> SubtitleDocument {
        var all = blocks(text)
        guard let header = all.first?.first,
              header.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}")).hasPrefix("WEBVTT") else {
            throw SubtitleError.missingHeader
        }
        all.removeFirst()
        var cues: [Cue] = []
        for block in all {
            guard let first = block.first else { continue }
            if first.hasPrefix("NOTE") || first.hasPrefix("STYLE") || first.hasPrefix("REGION") { continue }
            guard let t = block.firstIndex(where: { $0.contains("-->") }), t <= 1,
                  let (start, end) = timing(block[t]) else { continue }
            let body = block[(t + 1)...].joined(separator: "\n")
            let (plain, italic, speaker) = stripHTMLTags(body)
            cues.append(Cue(start: start, end: end, text: plain, isItalic: italic, speaker: speaker))
        }
        return SubtitleDocument(format: .webvtt, cues: cues)
    }

    /// Splits on blank lines (whitespace-only lines count as blank).
    private static func blocks(_ text: String) -> [[Substring]] {
        var result: [[Substring]] = []
        var current: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.allSatisfy(\.isWhitespace) {
                if !current.isEmpty { result.append(current); current = [] }
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// Removes `<i>`, `<b>`, `<u>`, `<font …>`, `<c.class>`, `<v Name>`,
    /// `<ruby>`, VTT inline timestamps and similar. Italic if any `<i>`
    /// appears; speaker from the first `<v>`. SRT files often carry stray
    /// ASS-style `{\i1}` overrides too, so those are handled here as well.
    static func stripHTMLTags(_ text: String) -> (String, Bool, String?) {
        var out = ""
        var italic = false
        var speaker: String?
        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            if c == "<", let close = text[i...].firstIndex(of: ">") {
                let tag = text[text.index(after: i)..<close]
                let lower = tag.lowercased()
                if lower == "i" || lower.hasPrefix("i ") || lower.hasPrefix("i.") { italic = true }
                if lower.hasPrefix("v ") || lower.hasPrefix("v.") {
                    if let space = tag.firstIndex(of: " ") {
                        let name = tag[space...].trimmingCharacters(in: .whitespaces)
                        if speaker == nil, !name.isEmpty { speaker = name }
                    }
                }
                i = text.index(after: close)
                continue
            }
            if c == "{", text[text.index(after: i)...].first == "\\",
               let close = text[i...].firstIndex(of: "}") {
                if text[i..<close].contains("\\i1") { italic = true }
                i = text.index(after: close)
                continue
            }
            out.append(c)
            i = text.index(after: i)
        }
        return (decodeEntities(out).trimmingCharacters(in: .whitespacesAndNewlines), italic, speaker)
    }

    private static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        return s.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: "\u{00A0}")
            .replacingOccurrences(of: "&lrm;", with: "\u{200E}")
            .replacingOccurrences(of: "&rlm;", with: "\u{200F}")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    // MARK: - ASS / SSA

    static func parseASS(_ text: String) -> SubtitleDocument {
        var section = ""
        var title: String?
        var styles: [String] = []
        var styleFormat: [String] = []
        // Default field order if the Format line is missing (v4+).
        var eventFormat = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"]
        var cues: [Cue] = []

        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: CharacterSet.whitespaces.union(["\u{FEFF}"]))
            if line.hasPrefix("[") && line.hasSuffix("]") {
                section = line.lowercased()
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)

            switch section {
            case "[script info]":
                if key == "title", !value.isEmpty { title = value }
            case "[v4+ styles]", "[v4 styles]":
                if key == "format" {
                    styleFormat = fields(value)
                } else if key == "style" {
                    let nameIndex = styleFormat.firstIndex(of: "name") ?? 0
                    let parts = value.split(separator: ",", omittingEmptySubsequences: false)
                    if nameIndex < parts.count {
                        styles.append(parts[nameIndex].trimmingCharacters(in: .whitespaces))
                    }
                }
            case "[events]":
                if key == "format" {
                    eventFormat = fields(value)
                } else if key == "dialogue" {
                    // Text is the last field and may contain commas.
                    let parts = value.split(separator: ",", maxSplits: max(0, eventFormat.count - 1),
                                            omittingEmptySubsequences: false)
                    func field(_ name: String) -> String? {
                        guard let i = eventFormat.firstIndex(of: name), i < parts.count else { return nil }
                        return parts[i].trimmingCharacters(in: .whitespaces)
                    }
                    guard let s = field("start").flatMap({ timestamp(Substring($0)) }),
                          let e = field("end").flatMap({ timestamp(Substring($0)) }) else { continue }
                    let rawText = eventFormat.firstIndex(of: "text").flatMap { $0 < parts.count ? String(parts[$0]) : nil } ?? ""
                    let (plain, italic) = stripASSOverrides(rawText)
                    let name = field("name").flatMap { $0.isEmpty ? nil : $0 }
                    let style = field("style").flatMap { $0.isEmpty ? nil : $0 }
                    cues.append(Cue(start: s, end: e, text: plain, isItalic: italic, speaker: name, style: style))
                }
            default:
                continue
            }
        }
        return SubtitleDocument(format: .ass, title: title, styles: styles, cues: cues)
    }

    private static func fields(_ value: String) -> [String] {
        value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
    }

    /// Drops `{...}` override blocks and turns `\N`/`\n` into line breaks
    /// and `\h` into a non-breaking space. Italic when `\i1` turns it on.
    static func stripASSOverrides(_ text: String) -> (String, Bool) {
        var out = ""
        var italic = false
        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            if c == "{", let close = text[i...].firstIndex(of: "}") {
                if text[i..<close].contains("\\i1") { italic = true }
                i = text.index(after: close)
                continue
            }
            if c == "\\", let next = text[text.index(after: i)...].first {
                switch next {
                case "N", "n": out.append("\n"); i = text.index(i, offsetBy: 2); continue
                case "h": out.append("\u{00A0}"); i = text.index(i, offsetBy: 2); continue
                default: break
                }
            }
            out.append(c)
            i = text.index(after: i)
        }
        return (out.trimmingCharacters(in: .whitespacesAndNewlines), italic)
    }
}

public enum SubtitleError: Error, Equatable {
    case noCues
    case missingHeader
}
