import Foundation

public enum LogTextError: Error, Equatable {
    case notText
}

/// A log file split into entries, each with its level and leading timestamp
/// found. An entry is a line plus the lines that belong to it, such as a
/// stack trace under an error. Ranges are UTF-16, ready for NSString and
/// NSTextView.
public struct LogText: Sendable {

    public enum Level: Int, CaseIterable, Comparable, Sendable {
        case trace, debug, info, warning, error

        public static func < (lhs: Level, rhs: Level) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public struct Entry: Equatable, Sendable {
        /// The entry's lines, with the newline after the last one.
        public var range: NSRange
        /// The leading timestamp with its brackets and the space after it.
        public var timestamp: NSRange?
        public var level: Level?
        /// The word (or `<n>` syslog priority) the level was read from.
        public var levelRange: NSRange?
    }

    public let text: String
    public let entries: [Entry]
    /// Bytes at the start of the file that were left out; 0 when the
    /// whole file is shown.
    public let omittedBytes: Int
    public let fileSize: Int

    /// Entries per level. Entries with no level aren't counted.
    public let counts: [Level: Int]

    /// How much of the end of a large file is read.
    public static let tailLimit = 2 * 1024 * 1024

    public init(_ text: String, omittedBytes: Int = 0, fileSize: Int? = nil) {
        self.text = text
        self.omittedBytes = omittedBytes
        // Scanning works on a buffer pointer: with [UInt8] every helper call
        // retains the array, which makes debug builds too slow for the
        // preview's time budget.
        var utf8 = text
        entries = utf8.withUTF8 { buffer in
            var scanner = Scanner(buffer)
            return scanner.run()
        }
        self.fileSize = fileSize ?? text.utf8.count
        var counts: [Level: Int] = [:]
        for entry in entries {
            if let level = entry.level { counts[level, default: 0] += 1 }
        }
        self.counts = counts
    }

    /// Reads the last `limit` bytes of a larger file, starting at the first
    /// whole line. Terminal color codes are removed.
    public static func read(at url: URL, limit: Int = tailLimit) throws -> LogText {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = Int(try handle.seekToEnd())
        var omitted = 0
        if size > limit {
            omitted = size - limit
            try handle.seek(toOffset: UInt64(omitted))
        } else {
            try handle.seek(toOffset: 0)
        }
        var data = try handle.read(upToCount: limit) ?? Data()
        if omitted > 0, let newline = data.firstIndex(of: 0x0A) {
            omitted += newline + 1 - data.startIndex
            data = data[(newline + 1)...]
        }
        let text: String
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            guard let decoded = TextSniffer.decode(data) else { throw LogTextError.notText }
            text = decoded
        } else {
            guard !data.prefix(64 * 1024).contains(0) else { throw LogTextError.notText }
            text = String(decoding: cleaned(data), as: UTF8.self)
        }
        return LogText(text, omittedBytes: omitted, fileSize: size)
    }

    /// Drops ANSI escape sequences and the carriage return of CRLF line ends.
    static func cleaned(_ data: Data) -> [UInt8] {
        let bytes = [UInt8](data)
        guard bytes.contains(0x1B) || bytes.contains(0x0D) else { return bytes }
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x1B {
                index += 1
                if index < bytes.count, bytes[index] == UInt8(ascii: "[") {
                    // CSI: parameters, then a final byte in 0x40...0x7E.
                    index += 1
                    while index < bytes.count, !(0x40...0x7E).contains(bytes[index]) { index += 1 }
                }
                index += 1
                continue
            }
            if byte == 0x0D, index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                index += 1
                continue
            }
            output.append(byte)
            index += 1
        }
        return output
    }
}

// MARK: - Scanning

extension LogText {

    private struct Scanner {
        let bytes: UnsafeBufferPointer<UInt8>
        /// Once a timestamped line has been seen, lines without one are
        /// taken as part of the entry above (an exception message, say).
        var seenTimestamp = false

        init(_ bytes: UnsafeBufferPointer<UInt8>) { self.bytes = bytes }

        mutating func run() -> [Entry] {
            var entries: [Entry] = []
            var lineStart = 0
            var utf16Start = 0
            while lineStart < bytes.count {
                var lineEnd = lineStart
                var utf16Length = 0
                while lineEnd < bytes.count, bytes[lineEnd] != 0x0A {
                    let byte = bytes[lineEnd]
                    if byte & 0xC0 != 0x80 { utf16Length += 1 }
                    if byte >= 0xF0 { utf16Length += 1 }
                    lineEnd += 1
                }
                let hasNewline = lineEnd < bytes.count
                let fullLength = utf16Length + (hasNewline ? 1 : 0)
                let line = Line(bytes: bytes, start: lineStart, end: lineEnd)

                if let header = header(line, utf16Start: utf16Start, isFirst: entries.isEmpty) {
                    var entry = header
                    entry.range = NSRange(location: utf16Start, length: fullLength)
                    entries.append(entry)
                } else {
                    entries[entries.count - 1].range.length += fullLength
                }
                utf16Start += fullLength
                lineStart = lineEnd + 1
            }
            return entries
        }

        /// The entry this line starts, or nil when it continues the one
        /// above.
        mutating func header(_ line: Line, utf16Start: Int, isFirst: Bool) -> Entry? {
            var entry = Entry(range: NSRange(location: utf16Start, length: 0))
            var position = 0

            // Syslog priority, "<34>", optionally followed by RFC 5424's
            // version number.
            if let (severity, end) = line.syslogPriority() {
                entry.level = severity
                entry.levelRange = NSRange(location: utf16Start, length: line.utf16Offset(end))
                position = end
                if line.byte(position) == UInt8(ascii: "1"), line.byte(position + 1) == UInt8(ascii: " ") {
                    position += 2
                }
            }

            var timestampEnd: Int?
            var isLogcat = false
            if let (end, logcat) = Timestamps.match(line, at: position) {
                var stop = end
                while line.byte(stop) == UInt8(ascii: " ") || line.byte(stop) == UInt8(ascii: "\t") { stop += 1 }
                let start = line.utf16Offset(position)
                entry.timestamp = NSRange(location: utf16Start + start, length: line.utf16Offset(stop) - start)
                timestampEnd = stop
                isLogcat = logcat
                seenTimestamp = true
            } else if let (start, end) = Timestamps.accessLog(line) {
                // Access logs put the time after the client address.
                var stop = end
                while line.byte(stop) == UInt8(ascii: " ") { stop += 1 }
                let location = line.utf16Offset(start)
                entry.timestamp = NSRange(location: utf16Start + location, length: line.utf16Offset(stop) - location)
            }

            if entry.timestamp == nil, !isFirst {
                let first = line.byte(0)
                if line.isEmpty || first == UInt8(ascii: " ") || first == UInt8(ascii: "\t")
                    || line.hasAnyPrefix(at: 0, Self.continuationPrefixes) {
                    return nil
                }
            }

            if entry.level == nil {
                let start = timestampEnd ?? position
                let found = isLogcat ? Levels.logcat(line, from: start) : nil
                if let (level, range) = found ?? Levels.find(line, from: start) {
                    entry.level = level
                    let location = line.utf16Offset(range.lowerBound)
                    entry.levelRange = NSRange(location: utf16Start + location,
                                               length: line.utf16Offset(range.upperBound) - location)
                }
            }

            if entry.timestamp == nil, entry.level == nil, seenTimestamp, !isFirst { return nil }
            return entry
        }

        private static let continuationPrefixes: [[UInt8]] = [
            "Caused by", "Traceback (", "During handling of", "The above exception", "...", "}", "]", ")",
        ].map { Array($0.utf8) }
    }

    struct Line {
        let bytes: UnsafeBufferPointer<UInt8>
        let start: Int
        let end: Int

        var isEmpty: Bool { start == end }
        var count: Int { end - start }

        /// The byte at `offset` from the line's start, or nil past its end.
        func byte(_ offset: Int) -> UInt8? {
            offset >= 0 && start + offset < end ? bytes[start + offset] : nil
        }

        func hasPrefix(_ prefix: [UInt8]) -> Bool {
            hasPrefix(at: 0, prefix)
        }

        func hasAnyPrefix(at offset: Int, _ prefixes: [[UInt8]]) -> Bool {
            for prefix in prefixes where hasPrefix(at: offset, prefix) { return true }
            return false
        }

        func isDigit(_ offset: Int) -> Bool {
            guard let byte = byte(offset) else { return false }
            return byte >= 0x30 && byte <= 0x39
        }

        func isLetter(_ offset: Int) -> Bool {
            guard let byte = byte(offset) else { return false }
            return (byte | 0x20) >= 0x61 && (byte | 0x20) <= 0x7A
        }

        func digits(_ offset: Int, _ count: Int) -> Bool {
            var index = offset
            while index < offset + count {
                guard isDigit(index) else { return false }
                index += 1
            }
            return true
        }

        /// UTF-16 length of the line's first `offset` bytes.
        func utf16Offset(_ offset: Int) -> Int {
            var length = 0
            var index = start
            let stop = min(start + offset, end)
            while index < stop {
                let byte = bytes[index]
                if byte & 0xC0 != 0x80 { length += 1 }
                if byte >= 0xF0 { length += 1 }
                index += 1
            }
            return length
        }

        func syslogPriority() -> (LogText.Level, Int)? {
            guard byte(0) == UInt8(ascii: "<") else { return nil }
            var value = 0
            var offset = 1
            while isDigit(offset), offset <= 3 {
                value = value * 10 + Int(byte(offset)! - 0x30)
                offset += 1
            }
            guard offset > 1, byte(offset) == UInt8(ascii: ">"), value <= 191 else { return nil }
            let level: LogText.Level
            switch value & 7 {
            case 0...3: level = .error
            case 4: level = .warning
            case 5, 6: level = .info
            default: level = .debug
            }
            return (level, offset + 1)
        }
    }

    // MARK: Timestamps

    enum Timestamps {
        /// End offset of a timestamp starting at `offset`, and whether it's
        /// Android logcat's "MM-DD" form (which puts a one-letter level
        /// after the process IDs).
        static func match(_ line: Line, at offset: Int) -> (Int, Bool)? {
            if line.byte(offset) == UInt8(ascii: "[") {
                var inner = offset + 1
                while line.byte(inner) == UInt8(ascii: " ") { inner += 1 }
                if let (end, logcat) = bare(line, at: inner) ?? uptime(line, at: inner),
                   line.byte(end) == UInt8(ascii: "]") {
                    return (end + 1, logcat)
                }
                return nil
            }
            guard let (end, logcat) = bare(line, at: offset) else { return nil }
            return (end, logcat)
        }

        private static func bare(_ line: Line, at offset: Int) -> (Int, Bool)? {
            if let end = iso(line, at: offset) { return bounded(line, end).map { ($0, false) } }
            if let end = syslog(line, at: offset) { return bounded(line, end).map { ($0, false) } }
            if let end = commonLog(line, at: offset) { return bounded(line, end).map { ($0, false) } }
            if let end = logcat(line, at: offset) { return bounded(line, end).map { ($0, true) } }
            if let end = timeOfDay(line, at: offset) { return bounded(line, end).map { ($0, false) } }
            if let end = epoch(line, at: offset) { return bounded(line, end).map { ($0, false) } }
            return nil
        }

        /// A timestamp has to end at a word boundary, so "12:30:00abc"
        /// isn't one.
        private static func bounded(_ line: Line, _ end: Int) -> Int? {
            guard let next = line.byte(end) else { return end }
            return next == UInt8(ascii: " ") || next == UInt8(ascii: "\t") || next == UInt8(ascii: "]")
                || next == UInt8(ascii: "|") || next == UInt8(ascii: ":") || next == UInt8(ascii: ",")
                ? end : nil
        }

        /// "2026-11-30T18:07:01.123Z", "2026-11-30 18:07:01,123",
        /// "2026/11/30 18:07:01 +0100".
        static func iso(_ line: Line, at offset: Int) -> Int? {
            guard line.digits(offset, 4), let separator = line.byte(offset + 4),
                  separator == UInt8(ascii: "-") || separator == UInt8(ascii: "/"),
                  line.digits(offset + 5, 2), line.byte(offset + 7) == separator, line.digits(offset + 8, 2),
                  let t = line.byte(offset + 10), t == UInt8(ascii: "T") || t == UInt8(ascii: " "),
                  var end = time(line, at: offset + 11)
            else { return nil }
            end = zone(line, at: end)
            return end
        }

        /// "HH:MM:SS" plus an optional fraction (".123" or ",123"), or nil.
        static func time(_ line: Line, at offset: Int) -> Int? {
            guard line.digits(offset, 2), line.byte(offset + 2) == UInt8(ascii: ":"), line.digits(offset + 3, 2),
                  line.byte(offset + 5) == UInt8(ascii: ":"), line.digits(offset + 6, 2) else { return nil }
            var end = offset + 8
            if let mark = line.byte(end), mark == UInt8(ascii: ".") || mark == UInt8(ascii: ","), line.isDigit(end + 1) {
                end += 1
                while line.isDigit(end) { end += 1 }
            }
            return end
        }

        /// "Z", "+01:00", "-0800", or " UTC"; returns `offset` when there's
        /// none.
        static func zone(_ line: Line, at offset: Int) -> Int {
            if line.byte(offset) == UInt8(ascii: "Z") { return offset + 1 }
            var start = offset
            if line.byte(offset) == UInt8(ascii: " "),
               let sign = line.byte(offset + 1), sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") {
                start = offset + 1
            }
            if let sign = line.byte(start), sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-"), line.digits(start + 1, 2) {
                if line.byte(start + 3) == UInt8(ascii: ":"), line.digits(start + 4, 2) { return start + 6 }
                if line.digits(start + 3, 2) { return start + 5 }
            }
            if line.hasAnyPrefix(at: offset, zoneNames) { return offset + 4 }
            return offset
        }

        private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
                                     "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"].map { Array($0.utf8) }
        private static let weekdays = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"].map { Array($0.utf8) }
        private static let zoneNames = [" UTC", " GMT"].map { Array($0.utf8) }

        /// "Nov 30 18:07:01", "Sun Nov 30 18:07:01 2026", "Nov  3 08:00:00.123".
        static func syslog(_ line: Line, at offset: Int) -> Int? {
            var start = offset
            if line.hasAnyPrefix(at: offset, weekdays), line.byte(offset + 3) == UInt8(ascii: " ") {
                start = offset + 4
            }
            guard line.hasAnyPrefix(at: start, months), line.byte(start + 3) == UInt8(ascii: " ")
            else { return nil }
            var day = start + 4
            if line.byte(day) == UInt8(ascii: " ") { day += 1 }
            guard line.isDigit(day) else { return nil }
            let dayEnd = line.isDigit(day + 1) ? day + 2 : day + 1
            guard line.byte(dayEnd) == UInt8(ascii: " "), var end = time(line, at: dayEnd + 1) else { return nil }
            if line.byte(end) == UInt8(ascii: " "), line.digits(end + 1, 4), !line.isDigit(end + 5) { end += 5 }
            return end
        }

        /// Apache and nginx: "30/Nov/2026:18:07:01 +0000".
        static func commonLog(_ line: Line, at offset: Int) -> Int? {
            guard line.digits(offset, 2), line.byte(offset + 2) == UInt8(ascii: "/"),
                  line.hasAnyPrefix(at: offset + 3, months),
                  line.byte(offset + 6) == UInt8(ascii: "/"), line.digits(offset + 7, 4),
                  line.byte(offset + 11) == UInt8(ascii: ":"), let end = time(line, at: offset + 12)
            else { return nil }
            return zone(line, at: end)
        }

        /// Android logcat: "11-30 18:07:01.123".
        static func logcat(_ line: Line, at offset: Int) -> Int? {
            guard line.digits(offset, 2), line.byte(offset + 2) == UInt8(ascii: "-"), line.digits(offset + 3, 2),
                  line.byte(offset + 5) == UInt8(ascii: " ") else { return nil }
            return time(line, at: offset + 6)
        }

        /// "18:07:01.123" on its own.
        static func timeOfDay(_ line: Line, at offset: Int) -> Int? {
            time(line, at: offset)
        }

        /// Unix time in seconds or milliseconds: "1764525421",
        /// "1764525421.123", "1764525421123".
        static func epoch(_ line: Line, at offset: Int) -> Int? {
            var end = offset
            while line.isDigit(end) { end += 1 }
            guard end - offset == 10 || end - offset == 13 else { return nil }
            if line.byte(end) == UInt8(ascii: "."), line.isDigit(end + 1) {
                end += 1
                while line.isDigit(end) { end += 1 }
            }
            return end
        }

        /// dmesg's seconds since boot, "[   12.345678]" (inside brackets only).
        static func uptime(_ line: Line, at offset: Int) -> (Int, Bool)? {
            var end = offset
            while line.isDigit(end) { end += 1 }
            guard end > offset, line.byte(end) == UInt8(ascii: "."), line.isDigit(end + 1) else { return nil }
            end += 1
            while line.isDigit(end) { end += 1 }
            return (end, false)
        }

        /// The bracketed time of an Apache or nginx access log line,
        /// "127.0.0.1 - - [30/Nov/2026:18:07:01 +0000] …": its start and end.
        static func accessLog(_ line: Line) -> (Int, Int)? {
            var index = 0
            while index < min(line.count, 120), line.byte(index) != UInt8(ascii: "[") { index += 1 }
            guard line.byte(index) == UInt8(ascii: "["), let end = commonLog(line, at: index + 1),
                  line.byte(end) == UInt8(ascii: "]") else { return nil }
            return (index, end + 1)
        }
    }

    // MARK: Levels

    enum Levels {
        static let levelWords: [String: LogText.Level] = [
            "ERROR": .error, "ERR": .error, "FATAL": .error, "FTL": .error, "CRITICAL": .error, "CRIT": .error,
            "CRT": .error, "ALERT": .error, "EMERG": .error, "EMERGENCY": .error, "PANIC": .error, "SEVERE": .error,
            "WARN": .warning, "WARNING": .warning, "WRN": .warning,
            "INFO": .info, "INF": .info, "NOTICE": .info,
            "DEBUG": .debug, "DBG": .debug, "FINE": .debug,
            "TRACE": .trace, "TRC": .trace, "FINER": .trace, "FINEST": .trace, "VERBOSE": .trace,
        ]

        /// Keys structured logs keep the level under: `"level":"warn"`,
        /// `level=warn`.
        private static let keys = ["level", "severity", "lvl", "levelname", "loglevel", "log.level"].map { Array($0.utf8) }

        /// How many words after the timestamp are checked; a level word
        /// further into the message is just part of the message.
        private static let wordLimit = 8

        static func find(_ line: Line, from offset: Int) -> (LogText.Level, Range<Int>)? {
            if let found = structured(line) { return found }
            var index = offset
            var wordCount = 0
            var previous: UInt8 = 0x20
            while index < line.count, wordCount < wordLimit {
                guard line.isLetter(index) else {
                    previous = line.byte(index)!
                    index += 1
                    continue
                }
                let start = index
                while line.isLetter(index) { index += 1 }
                let length = index - start
                // A letter glued to a digit ("E1130") or a lone letter
                // doesn't count as a word.
                if length < 2 || (previous >= 0x30 && previous <= 0x39) || line.isDigit(index) {
                    previous = line.byte(index - 1)!
                    continue
                }
                wordCount += 1
                guard length <= 9 else {
                    previous = line.byte(index - 1)!
                    continue
                }
                let word = line.bytes[line.start + start..<line.start + index]
                let upper = String(decoding: word.map { $0 & ~0x20 }, as: UTF8.self)
                if let level = levelWords[upper] {
                    let next = line.byte(index) ?? 0x20
                    var allCaps = true
                    for byte in word where byte < 0x41 || byte > 0x5A { allCaps = false }
                    let bracketed = (previous == UInt8(ascii: "[") || previous == UInt8(ascii: "(")
                                     || previous == UInt8(ascii: "<") || previous == UInt8(ascii: "|"))
                        && (next == UInt8(ascii: "]") || next == UInt8(ascii: ")")
                            || next == UInt8(ascii: ">") || next == UInt8(ascii: "|"))
                    let leadingLabel = wordCount == 1 && next == UInt8(ascii: ":")
                    if allCaps || bracketed || leadingLabel { return (level, start..<index) }
                }
                previous = line.byte(index - 1)!
            }
            return nil
        }

        /// `"level":"warn"`, `"level": 40` (pino), `level=warn`, anywhere in
        /// the first few hundred bytes.
        static func structured(_ line: Line) -> (LogText.Level, Range<Int>)? {
            let limit = min(line.count, 400)
            // Only JSON objects and logfmt's key=value pairs carry a level
            // key; skip the search on every other line.
            var structured = line.byte(0) == UInt8(ascii: "{")
            var scan = 0
            while !structured, scan < limit {
                structured = line.bytes[line.start + scan] == UInt8(ascii: "=")
                scan += 1
            }
            guard structured else { return nil }
            for index in 0..<limit {
                let lower = line.bytes[line.start + index] | 0x20
                guard lower == UInt8(ascii: "l") || lower == UInt8(ascii: "s") else { continue }
                let before = index > 0 ? line.byte(index - 1)! : 0x20
                guard !line.isLetter(index - 1), before != UInt8(ascii: "_") else { continue }
                for key in keys where line.hasPrefix(at: index, key, caseInsensitive: true) {
                    if let found = value(line, after: index + key.count, quotedKey: before == UInt8(ascii: "\"")) {
                        return found
                    }
                }
            }
            return nil
        }

        /// The level a key's value names, reading from just past the key.
        private static func value(_ line: Line, after keyEnd: Int, quotedKey: Bool) -> (LogText.Level, Range<Int>)? {
            var cursor = keyEnd
            let quoted = quotedKey && line.byte(cursor) == UInt8(ascii: "\"")
            if quoted { cursor += 1 }
            while line.byte(cursor) == UInt8(ascii: " ") { cursor += 1 }
            guard line.byte(cursor) == (quoted ? UInt8(ascii: ":") : UInt8(ascii: "=")) else { return nil }
            cursor += 1
            while line.byte(cursor) == UInt8(ascii: " ") { cursor += 1 }
            if line.byte(cursor) == UInt8(ascii: "\"") { cursor += 1 }
            let start = cursor
            if line.isDigit(cursor) {
                var number = 0
                while line.isDigit(cursor) { number = number * 10 + Int(line.byte(cursor)! - 0x30); cursor += 1 }
                return pino(number).map { ($0, start..<cursor) }
            }
            while line.isLetter(cursor) { cursor += 1 }
            guard cursor > start, cursor - start <= 9 else { return nil }
            let word = line.bytes[line.start + start..<line.start + cursor]
            return levelWords[String(decoding: word.map { $0 & ~0x20 }, as: UTF8.self)].map { ($0, start..<cursor) }
        }

        /// pino and bunyan's numeric levels.
        private static func pino(_ value: Int) -> LogText.Level? {
            switch value {
            case 10: return .trace
            case 20: return .debug
            case 30: return .info
            case 40: return .warning
            case 50, 60: return .error
            default: return nil
            }
        }

        /// logcat's threadtime format: "  1234  5678 W Tag: message".
        static func logcat(_ line: Line, from offset: Int) -> (LogText.Level, Range<Int>)? {
            var index = offset
            while let byte = line.byte(index), byte == 0x20 || (byte >= 0x30 && byte <= 0x39) { index += 1 }
            guard let letter = line.byte(index), line.byte(index + 1) == 0x20 else { return nil }
            let level: LogText.Level
            switch letter {
            case UInt8(ascii: "V"): level = .trace
            case UInt8(ascii: "D"): level = .debug
            case UInt8(ascii: "I"): level = .info
            case UInt8(ascii: "W"): level = .warning
            case UInt8(ascii: "E"), UInt8(ascii: "F"): level = .error
            default: return nil
            }
            return (level, index..<index + 1)
        }
    }
}

extension LogText.Line {
    func hasPrefix(at offset: Int, _ prefix: [UInt8], caseInsensitive: Bool = false) -> Bool {
        guard offset >= 0, offset + prefix.count <= count else { return false }
        var index = 0
        while index < prefix.count {
            let actual = bytes[start + offset + index]
            let byte = prefix[index]
            if caseInsensitive ? (actual | 0x20) != (byte | 0x20) : actual != byte { return false }
            index += 1
        }
        return true
    }
}
