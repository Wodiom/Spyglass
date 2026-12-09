import Foundation
import SQLite3

/// The flattened preview a design app saves inside its document, plus the
/// cheap facts about the document: canvas size, layers, pages. Reads only
/// the members it needs and never decodes the artwork itself.
public struct DesignFile: Equatable, Sendable {
    public var format: DesignFormat
    /// PNG (or whatever image the app embedded); nil when the file has none.
    public var previewImage: Data?
    /// The app that made the file, with its version when the file records it.
    public var application: String
    /// The document's own name, when it has one apart from the filename.
    public var title: String?
    /// Canvas size in pixels.
    public var width: Int?
    public var height: Int?
    /// Pixels per inch.
    public var resolution: Double?
    public var layerCount: Int?
    /// In document order.
    public var pageNames: [String] = []
    public var artboardCount: Int?
    public var colorSpace: String?

    public static let maxPreviewSize = 48 << 20
    static let maxMetadataSize = 8 << 20
    static let maxDatabaseSize = 128 << 20
    /// Affinity files are scanned for embedded PNGs; past this size only the
    /// first and last half of this many bytes are.
    static let maxScanSize: UInt64 = 256 << 20

    init(format: DesignFormat, application: String) {
        self.format = format
        self.application = application
    }

    public static func read(at url: URL, format: DesignFormat) throws -> DesignFile {
        switch format {
        case .procreate: return try readProcreate(url)
        case .sketch: return try readSketch(url)
        case .krita: return try readKrita(url)
        case .openRaster: return try readOpenRaster(url)
        case .figma: return try readFigma(url)
        case .clipStudio: return try readClipStudio(url)
        case .affinity: return try readAffinity(url)
        }
    }
}

public enum DesignFileError: Error, Equatable, CustomStringConvertible {
    case unrecognized(String)

    public var description: String {
        switch self {
        case .unrecognized(let why): return why
        }
    }
}

// MARK: - Zip-based documents

private extension ZipReader {
    func entry(_ path: String) -> ZipEntry? {
        entries.first { !$0.isDirectory && $0.path == path }
    }

    /// The first of `paths` present and small enough to read.
    func firstData(_ paths: [String], maxSize: Int) -> Data? {
        for path in paths {
            guard let entry = entry(path), entry.uncompressedSize <= UInt64(maxSize),
                  let data = try? contents(of: entry, maxSize: maxSize) else { continue }
            return data
        }
        return nil
    }

    func json(_ path: String) -> [String: Any]? {
        firstData([path], maxSize: DesignFile.maxMetadataSize)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    func xml(_ path: String) -> EPUBXMLNode? {
        firstData([path], maxSize: DesignFile.maxMetadataSize).flatMap { EPUBXMLNode.parse($0) }
    }
}

extension DesignFile {

    /// A zip with `QuickLook/Thumbnail.png`, and the document's properties
    /// in `Document.archive`, a keyed archive of a `SilicaDocument`.
    static func readProcreate(_ url: URL) throws -> DesignFile {
        let zip = try ZipReader(url: url)
        var file = DesignFile(format: .procreate, application: "Procreate")
        file.previewImage = zip.firstData(["QuickLook/Thumbnail.png"], maxSize: maxPreviewSize)
        if let archive = zip.firstData(["Document.archive"], maxSize: maxMetadataSize),
           let document = ProcreateDocument.decode(archive) {
            file.width = document.width
            file.height = document.height
            file.layerCount = document.layerCount
            file.title = document.name
            file.resolution = document.dpi
        }
        guard file.previewImage != nil || zip.entry("Document.archive") != nil else {
            throw DesignFileError.unrecognized("Not a Procreate document")
        }
        return file
    }

    /// A zip with `previews/preview.png`; `meta.json` names the app version,
    /// pages and artboards, and `document.json` the page order.
    static func readSketch(_ url: URL) throws -> DesignFile {
        let zip = try ZipReader(url: url)
        var file = DesignFile(format: .sketch, application: "Sketch")
        file.previewImage = zip.firstData(["previews/preview.png"], maxSize: maxPreviewSize)
        let meta = zip.json("meta.json")
        guard file.previewImage != nil || meta != nil else { throw DesignFileError.unrecognized("Not a Sketch document") }
        if let version = meta?["appVersion"] as? String { file.application = "Sketch \(version)" }

        if let pages = meta?["pagesAndArtboards"] as? [String: Any] {
            // document.json lists pages as "pages/<id>" references, in order.
            let order = ((zip.json("document.json")?["pages"] as? [[String: Any]]) ?? [])
                .compactMap { ($0["_ref"] as? String)?.split(separator: "/").last.map(String.init) }
            let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            let ids = pages.keys.sorted { (rank[$0] ?? .max, $0) < (rank[$1] ?? .max, $1) }
            var artboards = 0
            for id in ids {
                guard let page = pages[id] as? [String: Any] else { continue }
                file.pageNames.append(page["name"] as? String ?? "Untitled")
                artboards += (page["artboards"] as? [String: Any])?.count ?? 0
            }
            file.artboardCount = artboards
        }
        return file
    }

    /// A zip with `mergedimage.png` at full size and `preview.png` as a
    /// small thumbnail; `maindoc.xml` describes the image and its layers.
    static func readKrita(_ url: URL) throws -> DesignFile {
        let zip = try ZipReader(url: url)
        var file = DesignFile(format: .krita, application: "Krita")
        file.previewImage = zip.firstData(["mergedimage.png", "preview.png"], maxSize: maxPreviewSize)
        guard let doc = zip.xml("maindoc.xml"), doc.name == "DOC" else {
            guard file.previewImage != nil else { throw DesignFileError.unrecognized("Not a Krita document") }
            return file
        }
        if let version = doc.attributes["kritaVersion"], !version.isEmpty { file.application = "Krita \(version)" }
        if let image = doc.child("IMAGE") {
            file.width = image.attributes["width"].flatMap { Int($0) }
            file.height = image.attributes["height"].flatMap { Int($0) }
            file.resolution = image.attributes["x-res"].flatMap { Double($0) }.flatMap { $0 > 0 ? $0 : nil }
            file.colorSpace = image.attributes["colorspacename"].flatMap { $0.isEmpty ? nil : $0 }
            file.layerCount = image.descendants("layer").count
            let name = image.attributes["name"] ?? ""
            if !name.isEmpty, name != "Unnamed" { file.title = name }
        }
        return file
    }

    /// A zip with `mergedimage.png` (else `Thumbnails/thumbnail.png`) and
    /// the layer stack in `stack.xml`.
    static func readOpenRaster(_ url: URL) throws -> DesignFile {
        let zip = try ZipReader(url: url)
        var file = DesignFile(format: .openRaster, application: "OpenRaster")
        file.previewImage = zip.firstData(["mergedimage.png", "Thumbnails/thumbnail.png"], maxSize: maxPreviewSize)
        let image = zip.xml("stack.xml")
        guard file.previewImage != nil || image?.name == "image" else {
            throw DesignFileError.unrecognized("Not an OpenRaster image")
        }
        if let image, image.name == "image" {
            file.width = image.attributes["w"].flatMap { Int($0) }
            file.height = image.attributes["h"].flatMap { Int($0) }
            file.resolution = image.attributes["xres"].flatMap { Double($0) }.flatMap { $0 > 0 ? $0 : nil }
            file.layerCount = image.descendants("layer").count
        }
        return file
    }

    static let figmaMagic = Array("fig-kiwi".utf8)

    /// Figma's local copies: newer ones are zips holding `canvas.fig`,
    /// `thumbnail.png` and `meta.json`; older ones are the bare `fig-kiwi`
    /// canvas, which has no image in it.
    static func readFigma(_ url: URL) throws -> DesignFile {
        var file = DesignFile(format: .figma, application: "Figma")
        let head = try FileBytes(url: url).read(at: 0, count: 8)
        if head == figmaMagic { return file }
        guard head.starts(with: [0x50, 0x4B]), let zip = try? ZipReader(url: url),
              zip.entry("canvas.fig") != nil || zip.entry("meta.json") != nil else {
            throw DesignFileError.unrecognized("Not a Figma file")
        }
        file.previewImage = zip.firstData(["thumbnail.png"], maxSize: maxPreviewSize)
        if let name = zip.json("meta.json")?["file_name"] as? String, !name.isEmpty { file.title = name }
        return file
    }
}

// MARK: - Procreate's keyed archive

/// Decodes just the size, name, resolution and layer count from a
/// `SilicaDocument` archive. Every other class in it (layers, video
/// settings) decodes as an empty placeholder.
@objc(SpyglassProcreateDocument)
private final class ProcreateDocument: NSObject, NSCoding {
    var width: Int?
    var height: Int?
    var layerCount: Int?
    var name: String?
    var dpi: Double?

    static func decode(_ data: Data) -> ProcreateDocument? {
        guard let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        unarchiver.requiresSecureCoding = false
        unarchiver.decodingFailurePolicy = .setErrorAndReturn
        unarchiver.setClass(ProcreateDocument.self, forClassName: "SilicaDocument")
        // The unarchiver doesn't retain its delegate.
        let delegate = Placeholders()
        unarchiver.delegate = delegate
        return withExtendedLifetime(delegate) {
            defer { unarchiver.finishDecoding() }
            return unarchiver.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? ProcreateDocument
        }
    }

    required init?(coder: NSCoder) {
        super.init()
        // "{2048, 1536}", as NSStringFromCGSize writes it.
        if let size = coder.decodeObject(forKey: "size") as? String {
            let numbers = size.split { !"0123456789.".contains($0) }.compactMap { Double($0) }
            if numbers.count == 2, numbers[0] > 0, numbers[1] > 0 {
                width = Int(numbers[0].rounded())
                height = Int(numbers[1].rounded())
            }
        }
        // `unwrappedLayers` flattens groups; older documents only have `layers`.
        layerCount = (coder.decodeObject(forKey: "unwrappedLayers") as? NSArray)?.count
            ?? (coder.decodeObject(forKey: "layers") as? NSArray)?.count
        if let name = coder.decodeObject(forKey: "name") as? String, !name.isEmpty { self.name = name }
        // A plain number, not an object. Read last: a failed primitive read
        // makes every later read come back empty.
        let dpiKey = "SilicaDocumentArchiveDPIKey"
        if let number = coder.decodeObject(forKey: dpiKey) as? NSNumber {
            dpi = number.doubleValue
        } else if coder.containsValue(forKey: dpiKey) {
            dpi = coder.decodeDouble(forKey: dpiKey)
        }
        if let value = dpi, value <= 0 { dpi = nil }
    }

    func encode(with coder: NSCoder) {}

    @objc(SpyglassArchivePlaceholder)
    private final class Placeholder: NSObject, NSCoding {
        required init?(coder: NSCoder) {}
        func encode(with coder: NSCoder) {}
    }

    private final class Placeholders: NSObject, NSKeyedUnarchiverDelegate {
        func unarchiver(_ unarchiver: NSKeyedUnarchiver, cannotDecodeObjectOfClassName name: String,
                        originalClasses classNames: [String]) -> AnyClass? {
            Placeholder.self
        }
    }
}

// MARK: - Clip Studio Paint

extension DesignFile {
    static let clipMagic = Array("CSFCHUNK".utf8)

    /// A `CSFCHUNK` container: a 24-byte header, then chunks of "CHNK", a
    /// four-letter type and a big-endian 64-bit length. The `SQLi` chunk is
    /// a whole SQLite database holding the canvas size and a preview PNG;
    /// the `Exta` chunks before it hold the layer pixels and are skipped.
    static func readClipStudio(_ url: URL) throws -> DesignFile {
        let bytes = try FileBytes(url: url)
        guard try bytes.read(at: 0, count: 8) == clipMagic else {
            throw DesignFileError.unrecognized("Not a Clip Studio Paint file")
        }
        var file = DesignFile(format: .clipStudio, application: "Clip Studio Paint")
        var offset: UInt64 = 24
        while offset + 16 <= bytes.size {
            let header = try bytes.readExactly(at: offset, count: 16, "chunk header")
            guard header.starts(with: Array("CHNK".utf8)) else {
                throw ArchiveError.corrupt("The file's chunks are damaged")
            }
            let type = String(decoding: header[4..<8], as: UTF8.self)
            let length = header[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            let start = offset + 16
            guard length <= bytes.size - start else { throw ArchiveError.truncated("The file ends inside a chunk") }
            if type == "SQLi" {
                guard length <= UInt64(maxDatabaseSize) else { return file }
                let database = try bytes.readExactly(at: start, count: Int(length), "database")
                try readClipDatabase(database, into: &file)
                return file
            }
            offset = start + length
        }
        return file
    }

    private static func readClipDatabase(_ bytes: [UInt8], into file: inout DesignFile) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(":memory:", &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db = handle else {
            sqlite3_close_v2(handle)
            throw ArchiveError.unsupported("SQLite couldn't start")
        }
        defer { sqlite3_close_v2(db) }
        guard let buffer = sqlite3_malloc64(UInt64(bytes.count)) else { throw ArchiveError.tooLarge("Out of memory") }
        bytes.withUnsafeBytes { buffer.copyMemory(from: $0.baseAddress!, byteCount: bytes.count) }
        let flags = UInt32(SQLITE_DESERIALIZE_FREEONCLOSE | SQLITE_DESERIALIZE_READONLY)
        guard sqlite3_deserialize(db, "main", buffer.assumingMemoryBound(to: UInt8.self),
                                  sqlite3_int64(bytes.count), sqlite3_int64(bytes.count), flags) == SQLITE_OK else {
            throw ArchiveError.corrupt("The file's database is damaged")
        }

        /// The first row's columns, nil when the query fails (a table or
        /// column this version of the app doesn't write).
        func row(_ sql: String) -> [Any?]? {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return (0..<sqlite3_column_count(statement)).map { column -> Any? in
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER, SQLITE_FLOAT: return sqlite3_column_double(statement, column)
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    guard count > 0, count <= maxPreviewSize, let blob = sqlite3_column_blob(statement, column) else { return nil }
                    return Data(bytes: blob, count: count)
                default: return nil
                }
            }
        }

        if let canvas = row("SELECT CanvasWidth, CanvasHeight, CanvasResolution FROM Canvas") {
            file.width = (canvas[0] as? Double).map { Int($0.rounded()) }
            file.height = (canvas[1] as? Double).map { Int($0.rounded()) }
            file.resolution = (canvas[2] as? Double).flatMap { $0 > 0 ? $0 : nil }
        }
        // Skip the hidden root folder every canvas has.
        let layers = row("SELECT count(*) FROM Layer WHERE MainId NOT IN (SELECT CanvasRootFolder FROM Canvas)")
            ?? row("SELECT count(*) FROM Layer")
        file.layerCount = (layers?.first as? Double).map { Int($0) }
        file.previewImage = row("SELECT ImageData FROM CanvasPreview ORDER BY ImageWidth * ImageHeight DESC")?
            .first as? Data
    }
}

// MARK: - Affinity

extension DesignFile {
    static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Affinity's format is undocumented, but every document carries a PNG
    /// thumbnail stored as is. This scans for PNG signatures, walks each
    /// image's chunks to its end, and keeps the largest.
    static func readAffinity(_ url: URL) throws -> DesignFile {
        let application: String
        switch url.pathExtension.lowercased() {
        case "afdesign": application = "Affinity Designer"
        case "afphoto": application = "Affinity Photo"
        case "afpub": application = "Affinity Publisher"
        default: application = "Affinity"
        }
        var file = DesignFile(format: .affinity, application: application)
        let bytes = try FileBytes(url: url)
        file.previewImage = try largestEmbeddedPNG(in: bytes)
        return file
    }

    static func largestEmbeddedPNG(in bytes: FileBytes) throws -> Data? {
        let ranges: [Range<UInt64>] = bytes.size <= maxScanSize
            ? [0..<bytes.size]
            : [0..<maxScanSize / 2, (bytes.size - maxScanSize / 2)..<bytes.size]
        var best: (offset: UInt64, length: Int, pixels: Int)?
        let chunkSize = 4 << 20
        for range in ranges {
            var position = range.lowerBound
            while position < range.upperBound {
                let count = Int(min(UInt64(chunkSize), range.upperBound - position))
                // Overlap by a signature's length so one split across reads is still found.
                let chunk = try bytes.read(at: position, count: count + pngSignature.count - 1)
                guard chunk.count >= pngSignature.count else { break }
                var next = position + UInt64(count)
                var index = 0
                while let found = firstSignature(in: chunk, from: index), found < count {
                    let offset = position + UInt64(found)
                    if let image = try pngExtent(at: offset, in: bytes) {
                        if image.pixels > best?.pixels ?? -1 { best = (offset, image.length, image.pixels) }
                        // Carry on after this image.
                        let end = offset + UInt64(image.length)
                        if end >= next { next = end; break }
                        index = Int(end - position)
                    } else {
                        index = found + 1
                    }
                }
                position = next
            }
        }
        guard let best else { return nil }
        return Data(try bytes.readExactly(at: best.offset, count: best.length, "preview image"))
    }

    private static func firstSignature(in buffer: [UInt8], from start: Int) -> Int? {
        guard start <= buffer.count - pngSignature.count else { return nil }
        return buffer.withUnsafeBytes { raw -> Int? in
            pngSignature.withUnsafeBytes { needle -> Int? in
                guard let hit = memmem(raw.baseAddress! + start, raw.count - start,
                                       needle.baseAddress!, needle.count) else { return nil }
                return raw.baseAddress!.distance(to: UnsafeRawPointer(hit))
            }
        }
    }

    /// The byte length and pixel count of the PNG starting at `offset`,
    /// found by walking its chunks to IEND; nil when it isn't a whole PNG.
    static func pngExtent(at offset: UInt64, in bytes: FileBytes) throws -> (length: Int, pixels: Int)? {
        var position = offset + 8
        var pixels: Int?
        while position - offset <= UInt64(maxPreviewSize) {
            let header = try bytes.read(at: position, count: pixels == nil ? 16 : 8)
            guard header.count >= 8 else { return nil }
            let length = UInt64(header[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            let type = header[4..<8]
            guard type.allSatisfy({ (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) }) else { return nil }
            if pixels == nil {
                guard type.elementsEqual("IHDR".utf8), length == 13, header.count == 16 else { return nil }
                let width = header[8..<12].reduce(0) { $0 << 8 | Int($1) }
                let height = header[12..<16].reduce(0) { $0 << 8 | Int($1) }
                guard width > 0, height > 0 else { return nil }
                pixels = width * height
            }
            position += 12 + length
            if type.elementsEqual("IEND".utf8) {
                guard position <= bytes.size, let pixels else { return nil }
                return (Int(position - offset), pixels)
            }
        }
        return nil
    }
}
