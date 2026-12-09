import Foundation

/// What an EPUB says about itself: the package metadata, its cover image,
/// and the table of contents. Reads zipped books (`.epub`) and unzipped
/// book folders alike, opening only the few members it needs.
public struct EPUBBook: Equatable, Sendable {
    public struct Creator: Equatable, Sendable {
        public var name: String
        /// MARC relator code (`aut`, `ill`, `trl`, ...), lowercased, when the
        /// book records one.
        public var role: String?

        public init(name: String, role: String? = nil) {
            self.name = name
            self.role = role
        }
    }

    public struct TOCEntry: Equatable, Sendable {
        public var title: String
        /// Path inside the book, relative to its root, with any `#fragment`
        /// kept; nil for headings that link nowhere.
        public var href: String?
        public var children: [TOCEntry]

        public init(title: String, href: String? = nil, children: [TOCEntry] = []) {
            self.title = title
            self.href = href
            self.children = children
        }
    }

    public enum TOCSource: Equatable, Sendable {
        /// EPUB 3 navigation document.
        case nav
        /// EPUB 2 NCX.
        case ncx
    }

    /// The package's `version` attribute ("2.0", "3.0").
    public var version: String?
    public var title: String?
    public var creators: [Creator]
    public var languages: [String]
    public var publisher: String?
    /// As written; usually ISO 8601, sometimes just a year.
    public var date: String?
    /// Plain text with markup removed, paragraphs separated by blank lines,
    /// cut at `maxDescriptionLength` characters.
    public var description: String?
    /// The identifier the package names as its unique one.
    public var identifier: String?
    /// The first identifier that is an ISBN, without any `urn:isbn:` prefix.
    public var isbn: String?
    public var subjects: [String]
    public var manifestCount: Int
    public var spineCount: Int
    public var cover: Data?
    /// Nested entries, at most `maxTOCEntries` in total.
    public var toc: [TOCEntry]
    public var tocSource: TOCSource?
    /// True when the table of contents had more entries than were kept.
    public var tocTruncated: Bool
    /// Set when the content is encrypted: the DRM scheme's name when it
    /// can be told, otherwise "DRM".
    public var protection: String?
    /// Where the package document lives inside the book.
    public var packagePath: String

    public static let maxTOCEntries = 500
    public static let maxDescriptionLength = 2_000
    static let maxListItems = 50
    static let maxXMLSize = 8 << 20
    static let maxCoverSize = 16 << 20
}

public enum EPUBError: Error, Equatable, CustomStringConvertible {
    /// A member the book can't do without.
    case missing(String)
    case malformed(String)

    public var description: String {
        switch self {
        case .missing(let path): return "The book has no \(path)"
        case .malformed(let why): return why
        }
    }
}

extension EPUBBook {

    /// Reads a zipped EPUB, or an EPUB folder when `url` is a directory.
    public static func read(at url: URL) throws -> EPUBBook {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw EPUBError.missing(url.lastPathComponent)
        }
        let container: EPUBContainer = isDirectory.boolValue
            ? FolderContainer(root: url)
            : try ZipContainer(reader: ZipReader(url: url))
        return try read(from: container)
    }

    static func read(from container: EPUBContainer) throws -> EPUBBook {
        let packagePath = try rootfilePath(in: container)
        let packageData = try container.data(at: packagePath, maxSize: maxXMLSize)
        guard let package = EPUBXMLNode.parse(packageData), package.name == "package" else {
            throw EPUBError.malformed("\(packagePath) isn't an EPUB package document")
        }
        let base = directory(of: packagePath)

        var book = EPUBBook(version: package.attributes["version"].flatMap(nonEmpty),
                            title: nil, creators: [], languages: [], publisher: nil, date: nil,
                            description: nil, identifier: nil, isbn: nil, subjects: [],
                            manifestCount: 0, spineCount: 0, cover: nil, toc: [], tocSource: nil,
                            tocTruncated: false, protection: nil, packagePath: packagePath)

        let metadata = package.child("metadata")
        let metas = metadata?.descendants("meta") ?? []
        if let metadata {
            book.readMetadata(metadata, metas: metas,
                              uniqueID: package.attributes["unique-identifier"])
        }

        let manifest = (package.child("manifest")?.children("item") ?? []).compactMap { item -> ManifestItem? in
            guard let id = item.attributes["id"], let href = item.attributes["href"],
                  let path = resolve(href, from: base) else { return nil }
            return ManifestItem(id: id, path: path,
                                mediaType: item.attributes["media-type"]?.lowercased() ?? "",
                                properties: Set((item.attributes["properties"] ?? "").split(separator: " ").map(String.init)))
        }
        book.manifestCount = manifest.count
        let spine = package.child("spine")
        book.spineCount = spine?.children("itemref").count ?? 0

        if let cover = coverItem(manifest, metas: metas) {
            book.cover = try? container.data(at: cover.path, maxSize: maxCoverSize)
        }
        book.readTOC(container: container, manifest: manifest, ncxID: spine?.attributes["toc"])
        book.protection = protection(in: container)
        return book
    }

    // MARK: - Container and package

    private static func rootfilePath(in container: EPUBContainer) throws -> String {
        let path = "META-INF/container.xml"
        guard container.contains(path) else { throw EPUBError.missing(path) }
        guard let root = EPUBXMLNode.parse(try container.data(at: path, maxSize: 1 << 20)),
              root.name == "container" else {
            throw EPUBError.malformed("\(path) isn't valid XML")
        }
        let rootfiles = root.descendants("rootfile")
        let preferred = rootfiles.first { $0.attributes["media-type"] == "application/oebps-package+xml" }
            ?? rootfiles.first
        guard let fullPath = preferred?.attributes["full-path"],
              let resolved = resolve(fullPath, from: ""), !resolved.isEmpty else {
            throw EPUBError.malformed("\(path) doesn't name a package document")
        }
        guard container.contains(resolved) else { throw EPUBError.missing(resolved) }
        return resolved
    }

    private mutating func readMetadata(_ metadata: EPUBXMLNode, metas: [EPUBXMLNode], uniqueID: String?) {
        // EPUB 3 attaches roles and title types with <meta refines="#id">.
        var refinements: [String: [String: String]] = [:]
        for meta in metas {
            guard let target = meta.attributes["refines"], target.hasPrefix("#"),
                  let property = meta.attributes["property"], let value = Self.nonEmpty(meta.text) else { continue }
            refinements[String(target.dropFirst()), default: [:]][property] = value
        }
        func refined(_ node: EPUBXMLNode, _ property: String) -> String? {
            node.attributes["id"].flatMap { refinements[$0]?[property] }
        }

        // OPF 1.2-era books nest these in <dc-metadata>, so look at any depth.
        let titles = metadata.descendants("title").filter { Self.nonEmpty($0.text) != nil }
        let mainTitle = titles.first { refined($0, "title-type") == "main" } ?? titles.first
        title = mainTitle.flatMap { Self.nonEmpty($0.text) }

        creators = metadata.descendants("creator").prefix(Self.maxListItems).compactMap { node in
            guard let name = Self.nonEmpty(node.text) else { return nil }
            let role = (node.attributes["role"] ?? refined(node, "role")).flatMap(Self.nonEmpty)?.lowercased()
            return Creator(name: name, role: role)
        }
        languages = Self.texts(metadata.descendants("language"))
        publisher = metadata.descendants("publisher").lazy.compactMap { Self.nonEmpty($0.text) }.first
        subjects = Self.texts(metadata.descendants("subject"))

        // EPUB 2 can list several dates by event; the publication date is
        // the one a reader means.
        let dates = metadata.descendants("date")
        let published = dates.first { $0.attributes["event"]?.lowercased() == "publication" } ?? dates.first
        date = published.flatMap { Self.nonEmpty($0.text) }

        if let raw = metadata.descendants("description").lazy.compactMap({ Self.nonEmpty($0.text) }).first {
            description = Self.plainText(fromHTML: raw)
        }

        let identifiers = metadata.descendants("identifier")
        identifier = (identifiers.first { uniqueID != nil && $0.attributes["id"] == uniqueID } ?? identifiers.first)
            .flatMap { Self.nonEmpty($0.text) }
        isbn = identifiers.lazy.compactMap { Self.isbn(in: $0) }.first
    }

    private static func texts(_ nodes: [EPUBXMLNode]) -> [String] {
        var seen = Set<String>()
        var texts: [String] = []
        for node in nodes {
            guard texts.count < maxListItems else { break }
            if let text = nonEmpty(node.text), seen.insert(text).inserted { texts.append(text) }
        }
        return texts
    }

    // MARK: - Cover

    struct ManifestItem {
        var id: String
        var path: String
        var mediaType: String
        var properties: Set<String>

        var isImage: Bool { mediaType.hasPrefix("image/") }
    }

    private static func coverItem(_ manifest: [ManifestItem], metas: [EPUBXMLNode]) -> ManifestItem? {
        if let item = manifest.first(where: { $0.properties.contains("cover-image") }) { return item }
        // EPUB 2: <meta name="cover" content="item-id">; some tools put the
        // href there instead.
        if let reference = metas.first(where: { $0.attributes["name"] == "cover" })?.attributes["content"] {
            if let item = manifest.first(where: { $0.id == reference && $0.isImage }) { return item }
            if let item = manifest.first(where: { $0.isImage && $0.path.hasSuffix(reference) }) { return item }
        }
        return manifest.first { item in
            item.isImage && (item.id.lowercased().contains("cover")
                             || (item.path.split(separator: "/").last ?? "").lowercased().contains("cover"))
        }
    }

    // MARK: - Table of contents

    private mutating func readTOC(container: EPUBContainer, manifest: [ManifestItem], ncxID: String?) {
        if let nav = manifest.first(where: { $0.properties.contains("nav") }),
           let data = try? container.data(at: nav.path, maxSize: Self.maxXMLSize),
           let root = EPUBXMLNode.parse(data) ?? EPUBXMLNode.parse(Self.withNumericEntities(data)) {
            var budget = TOCBudget()
            let entries = Self.navEntries(root, base: Self.directory(of: nav.path), budget: &budget)
            if !entries.isEmpty {
                toc = entries
                tocSource = .nav
                tocTruncated = budget.truncated
                return
            }
        }
        let ncx = ncxID.flatMap { id in manifest.first { $0.id == id } }
            ?? manifest.first { $0.mediaType == "application/x-dtbncx+xml" }
        if let ncx, let data = try? container.data(at: ncx.path, maxSize: Self.maxXMLSize),
           let root = EPUBXMLNode.parse(data), let navMap = root.descendants("navMap").first {
            var budget = TOCBudget()
            let entries = Self.navPoints(navMap, base: Self.directory(of: ncx.path), budget: &budget)
            if !entries.isEmpty {
                toc = entries
                tocSource = .ncx
                tocTruncated = budget.truncated
            }
        }
    }

    private struct TOCBudget {
        var remaining = EPUBBook.maxTOCEntries
        var truncated = false

        mutating func take() -> Bool {
            guard remaining > 0 else { truncated = true; return false }
            remaining -= 1
            return true
        }
    }

    private static func navEntries(_ root: EPUBXMLNode, base: String, budget: inout TOCBudget) -> [TOCEntry] {
        let navs = root.descendants("nav")
        let tocNav = navs.first { nav in
            (nav.attributes["type"] ?? "").split(separator: " ").contains("toc")
        } ?? navs.first
        guard let list = tocNav?.descendants("ol").first else { return [] }
        return navList(list, base: base, budget: &budget)
    }

    private static func navList(_ list: EPUBXMLNode, base: String, budget: inout TOCBudget) -> [TOCEntry] {
        var entries: [TOCEntry] = []
        for item in list.children("li") {
            let link = item.child("a") ?? item.child("span")
            let title = link.flatMap { nonEmpty(collapse($0.text)) }
            let sublist = item.child("ol")
            guard title != nil || sublist != nil else { continue }
            guard budget.take() else { break }
            let href = link?.attributes["href"].flatMap { resolveKeepingFragment($0, from: base) }
            let children = sublist.map { navList($0, base: base, budget: &budget) } ?? []
            entries.append(TOCEntry(title: title ?? "Untitled", href: href, children: children))
        }
        return entries
    }

    private static func navPoints(_ parent: EPUBXMLNode, base: String, budget: inout TOCBudget) -> [TOCEntry] {
        var entries: [TOCEntry] = []
        for point in parent.children("navPoint") {
            guard budget.take() else { break }
            let title = point.child("navLabel")?.child("text").flatMap { nonEmpty(collapse($0.text)) }
            let href = point.child("content")?.attributes["src"].flatMap { resolveKeepingFragment($0, from: base) }
            let children = navPoints(point, base: base, budget: &budget)
            entries.append(TOCEntry(title: title ?? "Untitled", href: href, children: children))
        }
        return entries
    }

    // MARK: - DRM

    /// Font obfuscation (IDPF and Adobe) also lists files in encryption.xml,
    /// but it only scrambles embedded fonts; the book itself is readable.
    private static let fontObfuscation: Set<String> = [
        "http://www.idpf.org/2008/embedding",
        "http://ns.adobe.com/pdf/enc#RC",
    ]

    private static func protection(in container: EPUBContainer) -> String? {
        if container.contains("META-INF/license.lcpl") { return "Readium LCP" }
        if container.contains("META-INF/sinf.xml") { return "Apple FairPlay" }
        if container.contains("META-INF/rights.xml") {
            let rights = (try? container.data(at: "META-INF/rights.xml", maxSize: 1 << 20)).flatMap { EPUBXMLNode.parse($0) }
            return rights?.namespaceDeclarations.contains("http://ns.adobe.com/adept") == true ? "Adobe DRM" : "DRM"
        }
        let path = "META-INF/encryption.xml"
        guard container.contains(path) else { return nil }
        guard let root = (try? container.data(at: path, maxSize: 4 << 20)).flatMap({ EPUBXMLNode.parse($0) }) else {
            return "DRM"
        }
        let algorithms = root.descendants("EncryptionMethod").compactMap { $0.attributes["Algorithm"] }
        return algorithms.allSatisfy(fontObfuscation.contains) ? nil : "DRM"
    }

    // MARK: - Text helpers

    static func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Runs of whitespace, including line breaks, become one space.
    static func collapse(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Descriptions are often HTML, escaped or not. Block elements become
    /// paragraph breaks, other tags vanish, entities are decoded.
    static func plainText(fromHTML html: String) -> String? {
        var text = html.replacingOccurrences(
            of: #"<\s*(br|/p|/div|/li|/h[1-6]|p|div|li|h[1-6])\b[^>]*>"#,
            with: "\n", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
        text = decodeEntities(text)
        let paragraphs = text.components(separatedBy: "\n").map(collapse).filter { !$0.isEmpty }
        guard !paragraphs.isEmpty else { return nil }
        let joined = paragraphs.joined(separator: "\n\n")
        guard joined.count > maxDescriptionLength else { return joined }
        let cut = joined.prefix(maxDescriptionLength)
        let wordEnd = cut.lastIndex(where: { $0.isWhitespace }) ?? cut.endIndex
        return cut[..<wordEnd].trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}",
        "mdash": "—", "ndash": "–", "hellip": "…", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”",
        "laquo": "«", "raquo": "»", "copy": "©", "reg": "®", "trade": "™", "middot": "·", "bull": "•",
        "eacute": "é", "egrave": "è", "aacute": "á", "agrave": "à", "iacute": "í", "oacute": "ó",
        "uacute": "ú", "ntilde": "ñ", "ccedil": "ç", "uuml": "ü", "ouml": "ö", "auml": "ä", "szlig": "ß",
    ]

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var output = ""
        var rest = Substring(text)
        while let amp = rest.firstIndex(of: "&") {
            output += rest[..<amp]
            let after = rest[rest.index(after: amp)...]
            if let semicolon = after.prefix(12).firstIndex(of: ";"),
               let decoded = decodeEntity(after[..<semicolon]) {
                output += decoded
                rest = after[after.index(after: semicolon)...]
            } else {
                output += "&"
                rest = after
            }
        }
        return output + rest
    }

    private static func decodeEntity(_ name: Substring) -> String? {
        if name.hasPrefix("#") {
            let digits = name.dropFirst()
            let value = digits.first == "x" || digits.first == "X"
                ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
            return value.flatMap { Unicode.Scalar($0) }.map { String(Character($0)) }
        }
        return namedEntities[String(name)]
    }

    /// XHTML navigation documents sometimes use HTML entities XML doesn't
    /// define; rewrite the known ones as character references.
    static func withNumericEntities(_ data: Data) -> Data {
        guard var text = String(data: data, encoding: .utf8) else { return data }
        for (name, value) in namedEntities where !["amp", "lt", "gt", "quot", "apos"].contains(name) {
            guard let scalar = value.unicodeScalars.first else { continue }
            text = text.replacingOccurrences(of: "&\(name);", with: "&#\(scalar.value);")
        }
        return Data(text.utf8)
    }

    /// The ISBN in an identifier, from an `ISBN` scheme, a `urn:isbn:`
    /// prefix, or ten or thirteen digits whose check digit is right.
    static func isbn(in node: EPUBXMLNode) -> String? {
        guard var value = nonEmpty(node.text) else { return nil }
        let lowered = value.lowercased()
        for prefix in ["urn:isbn:", "isbn:"] where lowered.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        if node.attributes["scheme"]?.lowercased() == "isbn" { return value }
        return isValidISBN(value) ? value : nil
    }

    static func isValidISBN(_ text: String) -> Bool {
        let characters = text.filter { $0 != "-" && $0 != " " }
        let digits = characters.compactMap(\.wholeNumberValue)
        if characters.count == 13, digits.count == 13, characters.hasPrefix("978") || characters.hasPrefix("979") {
            let sum = digits.enumerated().reduce(0) { $0 + $1.element * ($1.offset % 2 == 0 ? 1 : 3) }
            return sum % 10 == 0
        }
        if characters.count == 10 {
            var values = characters.prefix(9).compactMap(\.wholeNumberValue)
            guard values.count == 9 else { return false }
            guard let last = characters.last else { return false }
            if last == "X" || last == "x" { values.append(10) } else if let digit = last.wholeNumberValue { values.append(digit) } else { return false }
            let sum = values.enumerated().reduce(0) { $0 + $1.element * (10 - $1.offset) }
            return sum % 11 == 0
        }
        return false
    }

    // MARK: - Paths

    /// The folder part of a member path, with its trailing slash.
    static func directory(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[...slash])
    }

    /// A member path from an href relative to `base`. Nil for links that
    /// leave the book: other schemes, or `..` above the root.
    static func resolve(_ href: String, from base: String) -> String? {
        var reference = href.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hash = reference.firstIndex(of: "#") { reference = String(reference[..<hash]) }
        if let query = reference.firstIndex(of: "?") { reference = String(reference[..<query]) }
        if let colon = reference.firstIndex(of: ":"),
           !reference[..<colon].contains("/"), reference[..<colon].allSatisfy({ $0.isLetter || $0 == "+" || $0 == "-" || $0 == "." }) {
            return nil
        }
        reference = reference.removingPercentEncoding ?? reference
        let combined = reference.hasPrefix("/") ? reference : base + reference
        var parts: [Substring] = []
        for part in combined.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..":
                guard !parts.isEmpty else { return nil }
                parts.removeLast()
            default: parts.append(part)
            }
        }
        return parts.joined(separator: "/")
    }

    /// Like `resolve`, keeping any `#fragment` so entries in one file stay apart.
    static func resolveKeepingFragment(_ href: String, from base: String) -> String? {
        guard let path = resolve(href, from: base), !path.isEmpty else { return nil }
        guard let hash = href.firstIndex(of: "#") else { return path }
        let fragment = href[href.index(after: hash)...]
        return fragment.isEmpty ? path : path + "#" + fragment
    }
}

// MARK: - Containers

/// Where a book's members come from: a ZIP archive or a folder.
protocol EPUBContainer {
    func contains(_ path: String) -> Bool
    /// The member's bytes; throws `.missing` when it isn't there.
    func data(at path: String, maxSize: Int) throws -> Data
}

struct ZipContainer: EPUBContainer {
    let reader: ZipReader
    private let entries: [String: ZipEntry]
    /// Paths are case-sensitive, but books made on case-insensitive disks
    /// sometimes get the case of an href wrong.
    private let folded: [String: ZipEntry]

    init(reader: ZipReader) {
        self.reader = reader
        var entries: [String: ZipEntry] = [:]
        var folded: [String: ZipEntry] = [:]
        for entry in reader.entries where !entry.isDirectory {
            if entries[entry.path] == nil { entries[entry.path] = entry }
            let key = entry.path.lowercased()
            if folded[key] == nil { folded[key] = entry }
        }
        self.entries = entries
        self.folded = folded
    }

    private func entry(_ path: String) -> ZipEntry? {
        entries[path] ?? folded[path.lowercased()]
    }

    func contains(_ path: String) -> Bool { entry(path) != nil }

    func data(at path: String, maxSize: Int) throws -> Data {
        guard let entry = entry(path) else { throw EPUBError.missing(path) }
        return try reader.contents(of: entry, maxSize: maxSize)
    }
}

struct FolderContainer: EPUBContainer {
    let root: URL

    /// Member paths are already resolved; refuse any that climb out of the book.
    private func url(_ path: String) -> URL? {
        let parts = path.split(separator: "/")
        guard !parts.isEmpty, !parts.contains("..") else { return nil }
        return root.appendingPathComponent(parts.joined(separator: "/"))
    }

    func contains(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard let url = url(path) else { return false }
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    func data(at path: String, maxSize: Int) throws -> Data {
        guard contains(path), let url = url(path), let handle = try? FileHandle(forReadingFrom: url) else {
            throw EPUBError.missing(path)
        }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxSize + 1) ?? Data()
        guard data.count <= maxSize else { throw ArchiveError.tooLarge("\(path) is larger than \(maxSize) bytes") }
        return data
    }
}

// MARK: - XML

/// A small XML tree for package documents, NCX and navigation documents.
/// Names drop their namespace prefix (`dc:title` is `title`, `opf:role` is
/// `role`) since books are loose about prefixes. `text` holds all text
/// inside the element, children's included, in document order.
final class EPUBXMLNode {
    let name: String
    let attributes: [String: String]
    /// Namespace URIs declared on this element (`xmlns` attributes).
    let namespaceDeclarations: [String]
    fileprivate(set) var children: [EPUBXMLNode] = []
    fileprivate(set) var text = ""

    init(name: String, attributes: [String: String], namespaceDeclarations: [String]) {
        self.name = name
        self.attributes = attributes
        self.namespaceDeclarations = namespaceDeclarations
    }

    func child(_ name: String) -> EPUBXMLNode? { children.first { $0.name == name } }
    func children(_ name: String) -> [EPUBXMLNode] { children.filter { $0.name == name } }

    /// Every element named `name` below this one, in document order.
    func descendants(_ name: String) -> [EPUBXMLNode] {
        var found: [EPUBXMLNode] = []
        var stack = Array(children.reversed())
        while let node = stack.popLast() {
            if node.name == name { found.append(node) }
            stack.append(contentsOf: node.children.reversed())
        }
        return found
    }

    static func localName(_ name: String) -> String {
        guard let colon = name.lastIndex(of: ":") else { return name }
        return String(name[name.index(after: colon)...])
    }

    /// The root element, or nil for malformed XML. Element count and depth
    /// are capped; past them the tree so far is kept.
    static func parse(_ data: Data, maxElements: Int = 200_000, maxDepth: Int = 64) -> EPUBXMLNode? {
        let builder = Builder(maxElements: maxElements, maxDepth: maxDepth)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = builder
        guard parser.parse() || builder.hitLimit else { return nil }
        return builder.root
    }

    private final class Builder: NSObject, XMLParserDelegate {
        /// Text kept per element; enough for any title or description.
        static let maxText = 64 << 10
        let maxElements: Int
        let maxDepth: Int
        var root: EPUBXMLNode?
        var stack: [EPUBXMLNode] = []
        var count = 0
        var hitLimit = false

        init(maxElements: Int, maxDepth: Int) {
            self.maxElements = maxElements
            self.maxDepth = maxDepth
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            count += 1
            guard count <= maxElements, stack.count < maxDepth else {
                hitLimit = true
                parser.abortParsing()
                return
            }
            var local: [String: String] = [:]
            var namespaces: [String] = []
            for (key, value) in attributes {
                if key == "xmlns" || key.hasPrefix("xmlns:") {
                    namespaces.append(value)
                    continue
                }
                let localKey = EPUBXMLNode.localName(key)
                // An unprefixed attribute wins over a prefixed one of the same name.
                if local[localKey] == nil || !key.contains(":") { local[localKey] = value }
            }
            let node = EPUBXMLNode(name: EPUBXMLNode.localName(name), attributes: local,
                                   namespaceDeclarations: namespaces)
            if let parent = stack.last { parent.children.append(node) } else if root == nil { root = node }
            stack.append(node)
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            _ = stack.popLast()
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            append(string)
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            append(String(decoding: CDATABlock, as: UTF8.self))
        }

        private func append(_ string: String) {
            for node in stack where node.text.utf8.count < Self.maxText {
                node.text += string
            }
        }
    }
}
