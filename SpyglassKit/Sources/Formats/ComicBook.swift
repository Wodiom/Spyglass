import Foundation

/// The details a comic's `ComicInfo.xml` gives (the ComicRack schema).
/// Only the fields Spyglass shows are kept.
public struct ComicInfo: Equatable, Sendable {
    public var series: String?
    /// The issue number as written: "1", "12.5", "Annual 2".
    public var number: String?
    public var title: String?
    public var writer: String?
    public var penciller: String?
    public var year: Int?
    public var pageCount: Int?
    public var summary: String?

    public init(series: String? = nil, number: String? = nil, title: String? = nil, writer: String? = nil,
                penciller: String? = nil, year: Int? = nil, pageCount: Int? = nil, summary: String? = nil) {
        self.series = series
        self.number = number
        self.title = title
        self.writer = writer
        self.penciller = penciller
        self.year = year
        self.pageCount = pageCount
        self.summary = summary
    }

    /// Nil when the XML is malformed, isn't a ComicInfo document, or sets
    /// none of the fields above.
    public static func parse(_ data: Data) -> ComicInfo? {
        guard let root = EPUBXMLNode.parse(data, maxElements: 10_000), root.name == "ComicInfo" else { return nil }
        func text(_ name: String) -> String? {
            guard let node = root.child(name) else { return nil }
            let value = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        // Writers record "0" or "-1" for an unknown year or page count.
        func positive(_ name: String) -> Int? {
            text(name).flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil }
        }
        let info = ComicInfo(series: text("Series"), number: text("Number"), title: text("Title"),
                             writer: text("Writer"), penciller: text("Penciller"), year: positive("Year"),
                             pageCount: positive("PageCount"), summary: text("Summary"))
        return info == ComicInfo() ? nil : info
    }
}

/// Comic book archives (`.cbz`, `.cbr`, `.cb7`, `.cbt`): which members are
/// pages, the order they read in, and the cover.
public enum ComicBook {
    /// Larger members aren't treated as readable pages.
    public static let maxPageSize = 64 << 20
    static let maxInfoSize = 1 << 20

    static let pageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "avif", "bmp", "tif", "tiff",
    ]

    /// Whether the member at `path` is a page: an image outside any
    /// dotfile or `__MACOSX` folder (Archive Utility's resource forks).
    public static func isPage(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        guard let name = components.last,
              !components.contains(where: { $0.hasPrefix(".") || $0 == "__MACOSX" }),
              let dot = name.lastIndex(of: ".") else { return false }
        return pageExtensions.contains(name[name.index(after: dot)...].lowercased())
    }

    /// Finder's order, folder by folder: "page2" before "page10", case
    /// ignored.
    public static func readsBefore(_ a: String, _ b: String) -> Bool {
        var left = a.split(separator: "/", omittingEmptySubsequences: false).makeIterator()
        var right = b.split(separator: "/", omittingEmptySubsequences: false).makeIterator()
        while true {
            switch (left.next(), right.next()) {
            case let (x?, y?):
                let order = ArchiveTree.compareNames(String(x), String(y))
                if order != 0 { return order < 0 }
            case (nil, _?): return true
            default: return false
            }
        }
    }

    public static func sortedPages(_ paths: [String]) -> [String] {
        paths.filter(isPage).sorted(by: readsBefore)
    }

    static func isComicInfo(_ path: String) -> Bool {
        path.split(separator: "/").last?.lowercased() == "comicinfo.xml"
    }

    /// The first page's bytes, nil when the archive has no pages. A zip
    /// reads just that member; the other formats are walked in order,
    /// reading only members that sort before the best page so far, and
    /// settle for that page when the walk runs out of time.
    public static func coverImageData(at url: URL, format: ArchiveFormat) throws -> Data? {
        if format == .zip {
            let comic = try ZipComic(url: url)
            guard let first = comic.pages.first else { return nil }
            return try comic.pageData(first)
        }
        let stream = try LibArchiveReader.MemberStream(url: url, maxDuration: 3, maxTotalBytes: 4 * maxPageSize)
        var best: (path: String, data: Data)?
        do {
            while let member = try stream.next(maxSize: maxPageSize, wants: { path in
                isPage(path) && best.map { readsBefore(path, $0.path) } ?? true
            }) {
                if let data = member.data { best = (member.path, data) }
            }
        } catch {
            guard best != nil else { throw error }
        }
        return best?.data
    }
}

/// A source of comic pages for a viewer. Safe to use from any thread.
public protocol ComicPages: AnyObject, Sendable {
    /// The pages found so far, in reading order.
    var pages: [String] { get }
    var info: ComicInfo? { get }
    /// False while pages are still being found.
    var isComplete: Bool { get }
    /// Why reading stopped before the end, once it has.
    var stopReason: String? { get }
    func pageData(_ path: String) throws -> Data
}

/// A zip comic: the central directory names every page up front, and each
/// page is read on demand.
public final class ZipComic: ComicPages, @unchecked Sendable {
    public let pages: [String]
    public let info: ComicInfo?
    public var isComplete: Bool { true }
    public var stopReason: String? { nil }
    private let reader: ZipReader
    private let entries: [String: ZipEntry]

    public init(url: URL) throws {
        let reader = try ZipReader(url: url)
        var entries: [String: ZipEntry] = [:]
        var infoEntry: ZipEntry?
        for entry in reader.entries where !entry.isDirectory && !entry.isSymlink && !entry.isEncrypted {
            if ComicBook.isPage(entry.path), entry.uncompressedSize <= UInt64(ComicBook.maxPageSize) {
                entries[entry.path] = entry
            } else if ComicBook.isComicInfo(entry.path),
                      infoEntry.map({ entry.path.count < $0.path.count }) ?? true {
                infoEntry = entry
            }
        }
        self.reader = reader
        self.entries = entries
        pages = entries.keys.sorted(by: ComicBook.readsBefore)
        // A damaged ComicInfo.xml costs only the details, not the pages.
        info = infoEntry
            .flatMap { try? reader.contents(of: $0, maxSize: ComicBook.maxInfoSize) }
            .flatMap(ComicInfo.parse)
    }

    public func pageData(_ path: String) throws -> Data {
        guard let entry = entries[path] else { throw ArchiveError.corrupt("\(path) isn't in the archive") }
        return try reader.contents(of: entry, maxSize: ComicBook.maxPageSize)
    }
}

/// A RAR, 7-Zip or tar comic. These are read front to back (a solid
/// archive can't be read any other way), so each page is copied into a
/// scratch folder as the walk passes it, and read from there on demand.
/// Call `advance` until `isComplete`; the folder is removed on deinit.
public final class StreamedComic: ComicPages, @unchecked Sendable {
    /// The whole walk, across every `advance`.
    public static let maxDuration: TimeInterval = 120
    /// Page bytes copied into the scratch folder, across the whole walk.
    public static let maxTotalBytes = 2 << 30

    private let lock = NSLock()
    private let stream: LibArchiveReader.MemberStream
    private let scratch: URL
    private var files: [String: URL] = [:]
    private var sorted: [String] = []
    private var foundInfo: ComicInfo?
    private var infoPathLength = Int.max
    private var done = false
    private var stopped: String?

    public init(url: URL) throws {
        stream = try LibArchiveReader.MemberStream(url: url, maxDuration: Self.maxDuration,
                                                   maxTotalBytes: Self.maxTotalBytes)
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("comic-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: scratch)
    }

    public var pages: [String] { lock.withLock { sorted } }
    public var info: ComicInfo? { lock.withLock { foundInfo } }
    public var isComplete: Bool { lock.withLock { done } }
    public var stopReason: String? { lock.withLock { stopped } }

    /// Walks on until `deadline` (in `ProcessInfo.systemUptime` seconds) or
    /// the end of the archive. Call it from one task at a time. An error
    /// with no pages found is thrown; after that it just ends the walk and
    /// is kept as `stopReason`.
    public func advance(until deadline: TimeInterval) throws {
        guard !isComplete else { return }
        do {
            while ProcessInfo.processInfo.systemUptime < deadline {
                let infoLength = lock.withLock { infoPathLength }
                guard let member = try stream.next(maxSize: ComicBook.maxPageSize, wants: { path in
                    ComicBook.isPage(path) || (ComicBook.isComicInfo(path) && path.count < infoLength)
                }) else {
                    lock.withLock { done = true }
                    return
                }
                guard let data = member.data else { continue }
                if ComicBook.isPage(member.path) {
                    try store(data, for: member.path)
                } else if data.count <= ComicBook.maxInfoSize, let info = ComicInfo.parse(data) {
                    lock.withLock {
                        foundInfo = info
                        infoPathLength = member.path.count
                    }
                }
            }
        } catch {
            let none = lock.withLock {
                done = true
                stopped = (error as? ArchiveError)?.description ?? error.localizedDescription
                return sorted.isEmpty
            }
            if none { throw error }
        }
    }

    private func store(_ data: Data, for path: String) throws {
        let index = lock.withLock { files.count }
        let ext = (path as NSString).pathExtension.lowercased()
        let file = scratch.appendingPathComponent("\(index).\(ext)")
        try data.write(to: file)
        lock.withLock {
            guard files[path] == nil else { return }
            files[path] = file
            let at = sorted.firstIndex { ComicBook.readsBefore(path, $0) } ?? sorted.count
            sorted.insert(path, at: at)
        }
    }

    public func pageData(_ path: String) throws -> Data {
        guard let file = lock.withLock({ files[path] }) else {
            throw ArchiveError.corrupt("\(path) hasn't been read yet")
        }
        return try Data(contentsOf: file, options: .mappedIfSafe)
    }
}
