import Foundation

public enum StringCatalogError: Error, Equatable {
    case malformed(String)
    /// Longer than the read limit; a catalog can only be read whole.
    case tooLarge(Int)
}

/// An Xcode string catalog (`.xcstrings`): every key with its comment and
/// the value in each language, plus how far each language is translated.
public struct StringCatalog: Equatable, Sendable {

    /// One language's value for a key.
    public struct Localization: Equatable, Sendable {
        /// The value, with plural, device and substitution variants written
        /// out inline: `one: %lld item; other: %lld items`.
        public var text: String
        /// The least finished state among the value's string units:
        /// `translated` only when every variant is. nil when the
        /// localization has no string units at all.
        public var state: String?

        public var isTranslated: Bool { state == StringCatalog.translated }
    }

    public struct Entry: Equatable, Sendable {
        public var key: String
        public var comment: String?
        /// `manual`, `stale`, `extracted_with_value`, `migrated`; nil when
        /// the key was found in code the normal way.
        public var extractionState: String?
        public var shouldTranslate: Bool
        public var localizations: [String: Localization]

        public var isStale: Bool { extractionState == "stale" }
    }

    /// Keys that count toward a language's completion, and how many of
    /// them are translated.
    public struct Progress: Equatable, Sendable {
        public var translated: Int
        public var total: Int
    }

    public static let translated = "translated"

    public var sourceLanguage: String?
    public var version: String?
    /// The source language first, then the others in alphabetical order.
    public var languages: [String]
    /// Entries sorted by key, up to the entry limit.
    public var entries: [Entry]
    /// Keys in the catalog, counting those past the entry limit.
    public var keyCount: Int
    /// Per language other than the source, over every key that should be
    /// translated. The source language needs no translating: a key with no
    /// value there is its own value.
    public var progress: [String: Progress]

    public var entriesTruncated: Bool { entries.count < keyCount }
}

// MARK: - Reading

extension StringCatalog {

    public static let entryLimit = 10_000
    public static let byteLimit = 40 * 1024 * 1024

    public static func read(at url: URL, entryLimit: Int = entryLimit,
                            byteLimit: Int = byteLimit) throws -> StringCatalog {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: byteLimit + 1) ?? Data()
        guard data.count <= byteLimit else { throw StringCatalogError.tooLarge(byteLimit) }
        return try decode(data, entryLimit: entryLimit)
    }

    /// Throws for anything that isn't a JSON object with a `strings`
    /// object. Inside it, values of the wrong type are read as missing.
    public static func decode(_ data: Data, entryLimit: Int = entryLimit) throws -> StringCatalog {
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw StringCatalogError.malformed("The catalog isn't valid JSON")
        }
        guard let object = root as? [String: Any] else {
            throw StringCatalogError.malformed("The catalog isn't a JSON object")
        }
        guard let strings = object["strings"] as? [String: Any] else {
            throw StringCatalogError.malformed("The catalog has no strings")
        }
        let source = (object["sourceLanguage"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        var languageSet = Set<String>()
        var progress: [String: Progress] = [:]
        var countable = 0
        var entries: [Entry] = []
        entries.reserveCapacity(min(strings.count, max(0, entryLimit)))
        let keys = strings.keys.sorted()
        for (index, key) in keys.enumerated() {
            let entry = Self.entry(key: key, strings[key] as? [String: Any] ?? [:])
            languageSet.formUnion(entry.localizations.keys)
            if entry.shouldTranslate {
                countable += 1
                for (language, localization) in entry.localizations where localization.isTranslated {
                    progress[language, default: Progress(translated: 0, total: 0)].translated += 1
                }
            }
            if index < entryLimit { entries.append(entry) }
        }

        if let source { languageSet.remove(source) }
        let languages = (source.map { [$0] } ?? []) + languageSet.sorted()
        var totals: [String: Progress] = [:]
        for language in languages where language != source {
            totals[language] = Progress(translated: progress[language]?.translated ?? 0, total: countable)
        }
        return StringCatalog(sourceLanguage: source,
                             version: object["version"] as? String,
                             languages: languages,
                             entries: entries,
                             keyCount: keys.count,
                             progress: totals)
    }

    static func entry(key: String, _ object: [String: Any]) -> Entry {
        var localizations: [String: Localization] = [:]
        for (language, value) in object["localizations"] as? [String: Any] ?? [:] {
            guard let value = value as? [String: Any] else { continue }
            var reader = UnitReader()
            let text = reader.localization(value)
            localizations[language] = Localization(text: text, state: reader.state)
        }
        let comment = (object["comment"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return Entry(key: key,
                     comment: comment,
                     extractionState: object["extractionState"] as? String,
                     shouldTranslate: (object["shouldTranslate"] as? Bool) ?? true,
                     localizations: localizations)
    }

    /// Walks one localization's string units, writing their values out and
    /// keeping the least finished state seen.
    struct UnitReader {
        private(set) var state: String?

        /// Plural categories and devices in the order Xcode lists them;
        /// anything else follows alphabetically.
        static let caseOrder = ["zero", "one", "two", "few", "many",
                                "iphone", "ipad", "ipod", "mac", "applewatch", "appletv", "applevision",
                                "other"]

        /// A localization or a variation case: a string unit, variations,
        /// or both (a unit beside substitutions).
        mutating func localization(_ object: [String: Any]) -> String {
            var parts: [String] = []
            if let unit = object["stringUnit"] as? [String: Any] {
                parts.append(self.unit(unit))
            }
            if let variations = object["variations"] as? [String: Any] {
                parts.append(self.variations(variations))
            }
            if let substitutions = object["substitutions"] as? [String: Any] {
                let written = substitutions.keys.sorted().compactMap { name -> String? in
                    guard let substitution = substitutions[name] as? [String: Any],
                          let variations = substitution["variations"] as? [String: Any] else { return nil }
                    return "\(name): (\(self.variations(variations)))"
                }
                if !written.isEmpty { parts.append("{" + written.joined(separator: "; ") + "}") }
            }
            return parts.joined(separator: " ")
        }

        private mutating func unit(_ object: [String: Any]) -> String {
            if let state = object["state"] as? String { note(state) }
            return object["value"] as? String ?? ""
        }

        /// `{"plural": {"one": {...}, "other": {...}}}`, or `device`, whose
        /// cases can hold plurals of their own.
        private mutating func variations(_ object: [String: Any]) -> String {
            var written: [String] = []
            for selector in object.keys.sorted() {
                guard let cases = object[selector] as? [String: Any] else { continue }
                for name in Self.ordered(cases.keys) {
                    guard let value = cases[name] as? [String: Any] else { continue }
                    let nested = value["stringUnit"] == nil && value["variations"] != nil
                    let text = localization(value)
                    written.append(nested ? "\(name): (\(text))" : "\(name): \(text)")
                }
            }
            return written.joined(separator: "; ")
        }

        static func ordered(_ names: Dictionary<String, Any>.Keys) -> [String] {
            names.sorted { a, b in
                let x = caseOrder.firstIndex(of: a) ?? caseOrder.count
                let y = caseOrder.firstIndex(of: b) ?? caseOrder.count
                return x != y ? x < y : a < b
            }
        }

        /// stale, then needs_review, then new, then anything unrecognized,
        /// then translated.
        private mutating func note(_ next: String) {
            guard let current = state else {
                state = next
                return
            }
            if Self.rank(next) > Self.rank(current) { state = next }
        }

        private static func rank(_ state: String) -> Int {
            switch state {
            case StringCatalog.translated: return 0
            case "new": return 2
            case "needs_review": return 3
            case "stale": return 4
            default: return 1
            }
        }
    }
}
