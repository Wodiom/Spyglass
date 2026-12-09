import Foundation

public enum HTTPArchiveError: Error, Equatable {
    case malformed(String)
    /// Longer than the read limit; a HAR file can only be read whole.
    case tooLarge(Int)
}

/// An HTTP Archive (`.har`) as a request log: one entry per request, plus
/// totals over the whole file.
public struct HTTPArchive: Equatable, Sendable {

    public struct Entry: Equatable, Sendable {
        public var startedDateTime: String?
        public var started: Date?
        /// Total time of the request in milliseconds.
        public var time: Double?
        public var method: String
        public var url: String
        /// 0 for a request that got no response (blocked or failed).
        public var status: Int?
        public var statusText: String?
        /// Without parameters: `text/html`, not `text/html; charset=utf-8`.
        public var mimeType: String?
        /// Decoded size of the response body.
        public var contentSize: Int?
        /// Bytes of response body on the wire.
        public var bodySize: Int?
        /// Bytes on the wire for the whole response, headers included, as
        /// Chrome records it.
        public var transferSize: Int?
        public var serverIPAddress: String?

        /// What this response cost to download, when the file says.
        public var transferred: Int? { transferSize ?? bodySize }
        /// The size worth showing: transferred bytes, else the body's size.
        public var size: Int? { transferred ?? contentSize }
    }

    public var version: String?
    /// "WebInspector 537.36"
    public var creator: String?
    public var browser: String?
    public var pageCount: Int
    /// The first entries, up to the entry limit.
    public var entries: [Entry]
    /// Entries in the file, counting those past the limit.
    public var entryCount: Int
    /// Sum of `Entry.transferred` over every entry that has it; nil when
    /// none does.
    public var totalTransferred: Int?
    /// Milliseconds from the first request's start to the last one's end;
    /// nil without readable start times.
    public var timeSpan: Double?

    public var entriesTruncated: Bool { entries.count < entryCount }
}

// MARK: - Reading

extension HTTPArchive {

    public static let entryLimit = 10_000
    public static let byteLimit = 64 * 1024 * 1024

    public static func read(at url: URL, entryLimit: Int = entryLimit,
                            byteLimit: Int = byteLimit) throws -> HTTPArchive {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: byteLimit + 1) ?? Data()
        guard data.count <= byteLimit else { throw HTTPArchiveError.tooLarge(byteLimit) }
        return try decode(data, entryLimit: entryLimit)
    }

    /// Throws for anything that isn't a JSON object with `log.entries`.
    /// Entry fields that are missing or of the wrong type are read as
    /// unknown; sizes and times of -1 (HAR's "not available") too.
    public static func decode(_ data: Data, entryLimit: Int = entryLimit) throws -> HTTPArchive {
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw HTTPArchiveError.malformed("The file isn't valid JSON")
        }
        guard let object = root as? [String: Any], let log = object["log"] as? [String: Any] else {
            throw HTTPArchiveError.malformed("The file has no HAR log")
        }
        guard let rawEntries = log["entries"] as? [Any] else {
            throw HTTPArchiveError.malformed("The HAR log has no entries")
        }

        let dates = DateReader()
        var entries: [Entry] = []
        entries.reserveCapacity(min(rawEntries.count, max(0, entryLimit)))
        var transferred: Int?
        var firstStart: Date?
        var lastEnd: Date?
        var count = 0
        for case let raw as [String: Any] in rawEntries {
            let entry = Self.entry(raw, dates: dates)
            count += 1
            if let bytes = entry.transferred {
                transferred = (transferred ?? 0).addingReportingOverflow(bytes).partialValue
            }
            if let start = entry.started {
                firstStart = min(firstStart ?? start, start)
                let end = start.addingTimeInterval((entry.time ?? 0) / 1_000)
                lastEnd = max(lastEnd ?? end, end)
            }
            if entries.count < entryLimit { entries.append(entry) }
        }

        var span: Double?
        if let firstStart, let lastEnd { span = lastEnd.timeIntervalSince(firstStart) * 1_000 }
        return HTTPArchive(version: text(log["version"]),
                           creator: product(log["creator"]),
                           browser: product(log["browser"]),
                           pageCount: (log["pages"] as? [Any])?.count ?? 0,
                           entries: entries,
                           entryCount: count,
                           totalTransferred: transferred,
                           timeSpan: span)
    }

    static func entry(_ object: [String: Any], dates: DateReader) -> Entry {
        let request = object["request"] as? [String: Any] ?? [:]
        let response = object["response"] as? [String: Any] ?? [:]
        let content = response["content"] as? [String: Any] ?? [:]
        let started = text(object["startedDateTime"])
        return Entry(startedDateTime: started,
                     started: started.flatMap(dates.date(from:)),
                     time: number(object["time"]).flatMap { $0 >= 0 ? $0 : nil },
                     method: text(request["method"]) ?? "",
                     url: text(request["url"]) ?? "",
                     status: number(response["status"]).flatMap(integer),
                     statusText: text(response["statusText"]),
                     mimeType: text(content["mimeType"]).flatMap(mediaType),
                     contentSize: size(content["size"]),
                     bodySize: size(response["bodySize"]),
                     transferSize: size(response["_transferSize"]),
                     serverIPAddress: text(object["serverIPAddress"]))
    }

    // MARK: Values

    static func text(_ value: Any?) -> String? {
        (value as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A JSON number. Booleans don't count; neither do NaN or infinity.
    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    static func integer(_ value: Double) -> Int? {
        guard value.rounded() == value, abs(value) < 1e15 else { return nil }
        return Int(value)
    }

    /// A byte count; -1 and other negatives mean "not available".
    static func size(_ value: Any?) -> Int? {
        number(value).flatMap(integer).flatMap { $0 >= 0 ? $0 : nil }
    }

    /// `{"name": "Firefox", "version": "131.0"}` as "Firefox 131.0".
    static func product(_ value: Any?) -> String? {
        guard let object = value as? [String: Any] else { return nil }
        let parts = [text(object["name"]), text(object["version"])].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// "text/html; charset=utf-8" → "text/html".
    static func mediaType(_ value: String) -> String? {
        let type = value.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let trimmed = type.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// ISO 8601 with or without fractional seconds. Browsers write anything
    /// from none to microseconds.
    final class DateReader {
        private let fractional: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
        private let whole = ISO8601DateFormatter()

        func date(from text: String) -> Date? {
            fractional.date(from: text) ?? whole.date(from: text)
        }
    }
}
