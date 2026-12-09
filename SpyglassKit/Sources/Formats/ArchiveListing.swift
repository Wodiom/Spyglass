import Foundation

/// One item in an archive's table of contents.
public struct ArchiveEntry: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case file, directory, symlink, hardlink, other
    }

    /// Slash-separated path without a leading "/" or "./" or a trailing "/".
    public var path: String
    public var kind: Kind
    /// Uncompressed size in bytes.
    public var size: UInt64
    public var modified: Date?
    public var isEncrypted: Bool
    public var linkTarget: String?

    public init(path: String, kind: Kind, size: UInt64 = 0, modified: Date? = nil,
                isEncrypted: Bool = false, linkTarget: String? = nil) {
        self.path = path
        self.kind = kind
        self.size = size
        self.modified = modified
        self.isEncrypted = isEncrypted
        self.linkTarget = linkTarget
    }

    /// Strips the decorations archivers put around paths: leading "/" and
    /// "./", trailing "/", and empty components. Returns "" for the archive
    /// root itself (a tar of ".").
    static func normalize(_ raw: String) -> String {
        if !raw.hasPrefix("/"), !raw.hasPrefix("./"), !raw.hasSuffix("/"), !raw.contains("//") {
            return raw
        }
        return raw.split(separator: "/", omittingEmptySubsequences: true)
            .filter { $0 != "." }
            .joined(separator: "/")
    }
}

/// What a reader found in an archive, and why the list may be partial.
public struct ArchiveListing: Sendable {
    public enum Incomplete: Equatable, Sendable {
        /// Stopped at the entry cap. `total` is the count the archive
        /// declares, when its format records one.
        case entryLimit(total: UInt64?)
        /// Stopped decompressing after this many bytes (byte or time cap).
        case workLimit(decompressedBytes: UInt64)
        /// The archive is cut short or corrupt after the listed entries.
        case damaged(String)
        /// The rest of the file list is encrypted (a RAR or 7-Zip archive
        /// with encrypted headers) and can't be read without the password.
        case encrypted
        /// The files are compressed with a method Spyglass can't decode,
        /// named here ("Zstandard"). A package then lists its own parts.
        case unsupportedCompression(String)
    }

    public var entries: [ArchiveEntry]
    public var incomplete: Incomplete?
    /// A `.gz`, `.bz2` or `.xz` holding one compressed file rather than a tarball.
    public var isSingleFile: Bool
    /// A disc image's volume label.
    public var volumeName: String?

    public init(entries: [ArchiveEntry], incomplete: Incomplete? = nil, isSingleFile: Bool = false,
                volumeName: String? = nil) {
        self.entries = entries
        self.incomplete = incomplete
        self.isSingleFile = isSingleFile
        self.volumeName = volumeName
    }
}

/// Caps on how much work listing one archive may do.
public struct ArchiveLimits: Sendable {
    public var maxEntries: Int
    /// Decompressed bytes a `.gz`/`.bz2`/`.xz` may produce before listing stops.
    public var maxDecompressedBytes: UInt64
    /// Seconds of decompression or reading before listing stops.
    public var maxDuration: TimeInterval

    public init(maxEntries: Int = 50_000, maxDecompressedBytes: UInt64 = 1 << 30,
                maxDuration: TimeInterval = 1.2) {
        self.maxEntries = maxEntries
        self.maxDecompressedBytes = maxDecompressedBytes
        self.maxDuration = maxDuration
    }

    public static let standard = ArchiveLimits()
}

public enum ArchiveError: Error, Equatable, CustomStringConvertible {
    /// The bytes aren't this format at all.
    case unrecognized(String)
    /// The file ends before the structure it declares.
    case truncated(String)
    /// A structure is present but inconsistent.
    case corrupt(String)
    /// Valid, but uses something this reader doesn't handle.
    case unsupported(String)
    /// Over a size cap.
    case tooLarge(String)

    public var description: String {
        switch self {
        case .unrecognized(let why), .truncated(let why), .corrupt(let why),
             .unsupported(let why), .tooLarge(let why):
            return why
        }
    }
}

/// Lists any archive Spyglass previews.
public enum ArchiveReader {

    /// `format` comes from the filename. The leading bytes win when they
    /// clearly name another format, so a gzip saved as `.tar` still lists.
    public static func list(_ url: URL, format: ArchiveFormat,
                            limits: ArchiveLimits = .standard) throws -> ArchiveListing {
        let head = try FileBytes(url: url).read(at: 0, count: 512)
        switch sniff(head) ?? format {
        case .zip:
            return try ZipReader(url: url, maxEntries: limits.maxEntries).listing
        case .tar:
            return try TarReader.list(url, limits: limits)
        case .gzip:
            return try CompressedArchive.list(url, format: .gzip, limits: limits)
        case .bzip2:
            return try CompressedArchive.list(url, format: .bzip2, limits: limits)
        case .xz:
            return try CompressedArchive.list(url, format: .xz, limits: limits)
        case .iso:
            return try ISOImage.list(url, limits: limits)
        case .sevenZip, .rar, .cab, .lha, .cpio, .xar:
            return try LibArchiveReader.list(url, limits: limits)
        case .deb:
            return try DebianPackage.read(url, limits: limits).listing
        case .rpm:
            return try RPMPackage.read(url, limits: limits).listing
        }
    }

    static func sniff(_ head: [UInt8]) -> ArchiveFormat? {
        if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) || head.starts(with: [0x50, 0x4B, 0x05, 0x06]) {
            return .zip
        }
        if head.starts(with: [0x1F, 0x8B]) { return .gzip }
        if head.starts(with: CompressionFormat.xz.magic) { return .xz }
        if head.count >= 4, head.starts(with: [0x42, 0x5A, 0x68]), (0x31...0x39).contains(head[3]) {
            return .bzip2
        }
        if head.count >= 262, Array(head[257..<262]) == Array("ustar".utf8) { return .tar }
        if head.starts(with: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return .sevenZip }
        // "Rar!\x1A\x07", then 0 for RAR 1.5 to 4, or 1 0 for RAR 5.
        if head.count >= 8, head.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]),
           head[6] == 0 || (head[6] == 1 && head[7] == 0) {
            return .rar
        }
        if head.starts(with: Array("MSCF".utf8) + [0, 0, 0, 0]) { return .cab }
        if head.starts(with: Array("xar!".utf8)) { return .xar }
        if head.starts(with: Array("!<arch>\n".utf8)) { return .deb }
        if head.starts(with: [0xED, 0xAB, 0xEE, 0xDB]) { return .rpm }
        if isCpio(head) { return .cpio }
        if isLHA(head) { return .lha }
        return nil
    }

    /// The portable ASCII headers ("070707", "070701", "070702"), or the
    /// old binary one, whose two-byte magic only counts when the header
    /// around it holds together.
    private static func isCpio(_ head: [UInt8]) -> Bool {
        if head.count >= 6, head.starts(with: Array("07070".utf8)), [0x31, 0x32, 0x37].contains(head[5]) {
            return true
        }
        guard head.count >= 28 else { return false }
        let littleEndian: Bool
        switch (head[0], head[1]) {
        case (0xC7, 0x71): littleEndian = true
        case (0x71, 0xC7): littleEndian = false
        default: return false
        }
        func word(_ offset: Int) -> Int {
            littleEndian ? Int(head[offset]) | Int(head[offset + 1]) << 8 : Int(head[offset]) << 8 | Int(head[offset + 1])
        }
        let type = word(6) & 0o170000
        let nameSize = word(20)
        let types = [0o010000, 0o020000, 0o040000, 0o060000, 0o100000, 0o120000, 0o140000]
        // The name, NUL included, follows the 26-byte header.
        guard types.contains(type), nameSize >= 2, 26 + nameSize <= head.count else { return false }
        return head[26 + nameSize - 1] == 0
    }

    /// "-lh5-" (or another LHA method) at offset 2, and a header level
    /// LHA defines.
    private static func isLHA(_ head: [UInt8]) -> Bool {
        guard head.count >= 22, head[2] == UInt8(ascii: "-"), head[3] == UInt8(ascii: "l"),
              head[6] == UInt8(ascii: "-"), head[20] <= 3 else { return false }
        let methods: [UInt8: String] = [UInt8(ascii: "h"): "01234567d", UInt8(ascii: "z"): "s45"]
        return methods[head[4]]?.utf8.contains(head[5]) == true
    }
}
