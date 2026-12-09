import Foundation

extension ArchiveReader {
    /// Lists a .deb or .rpm and reads its package fields. A file whose
    /// bytes say it's another kind of archive lists as that, without fields.
    public static func listPackage(_ url: URL, format: ArchiveFormat,
                                   limits: ArchiveLimits = .standard) throws -> (listing: ArchiveListing, manifest: PackageManifest?) {
        let head = try FileBytes(url: url).read(at: 0, count: 512)
        switch sniff(head) ?? format {
        case .deb: return try DebianPackage.read(url, limits: limits)
        case .rpm: return try RPMPackage.read(url, limits: limits)
        case let other: return (try list(url, format: other, limits: limits), nil)
        }
    }
}

/// Compression methods libarchive can only run as an outside program,
/// which the sandbox doesn't allow, so their contents can't be listed.
enum UndecodableCompression {
    /// The method's name when `head` starts a stream Spyglass can't decode.
    static func name(of head: [UInt8]) -> String? {
        if head.starts(with: [0x28, 0xB5, 0x2F, 0xFD]) { return "Zstandard" }
        if head.starts(with: [0x04, 0x22, 0x4D, 0x18]) { return "LZ4" }
        return nil
    }
}

// MARK: - Debian

/// A Debian package (.deb): an `ar` archive of `debian-binary`, a control
/// tarball and a data tarball. Its files are the data tarball's, listed by
/// libarchive straight from their place in the file; its fields come from
/// the control tarball's `control` file.
public enum DebianPackage {

    public static func read(_ url: URL, limits: ArchiveLimits = .standard) throws -> (listing: ArchiveListing, manifest: PackageManifest?) {
        let deadline = monotonicSeconds() + limits.maxDuration
        let file = try FileBytes(url: url)
        let (members, hitLimit) = try ArArchive.members(of: file, limit: limits.maxEntries)
        let parts = ArchiveListing(entries: members.map(\.entry), incomplete: hitLimit ? .entryLimit(total: nil) : nil)
        // Any other ar archive is just its members.
        guard members.first?.name == "debian-binary" else { return (parts, nil) }

        var control: String?
        var source: String?
        if let member = members.first(where: { $0.name.hasPrefix("control.tar") }),
           try UndecodableCompression.name(of: file.read(at: member.range.lowerBound, count: 4)) == nil,
           let data = try? LibArchiveSession(url: url, range: member.range, formats: .tarball, deadline: deadline)
               .contents(ofMemberAt: "control", maxSize: PackageManifest.memberLimit) {
            control = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
            source = "\(member.name)/control"
        }
        let manifest = PackageManifest.debian(control: control, source: source)

        guard let data = members.first(where: { $0.name.hasPrefix("data.tar") }) else {
            throw ArchiveError.corrupt("The package has no data archive")
        }
        let head = try file.read(at: data.range.lowerBound, count: 4)
        if let method = UndecodableCompression.name(of: head) {
            return (ArchiveListing(entries: parts.entries, incomplete: .unsupportedCompression(method)), manifest)
        }
        let session = try LibArchiveSession(url: url, range: data.range, formats: .tarball, deadline: deadline)
        return (try session.listing(maxEntries: limits.maxEntries), manifest)
    }
}

/// The members of a Unix `ar` archive, the container of a .deb: names in
/// the System V style ("name/", with a "//" table for long ones), the BSD
/// style ("#1/<length>" before the data) or plain.
enum ArArchive {
    struct Member {
        var name: String
        /// Where the member's data sits in the file.
        var range: Range<UInt64>
        var modified: Date?

        var entry: ArchiveEntry {
            ArchiveEntry(path: ArchiveEntry.normalize(name), kind: .file,
                         size: range.upperBound - range.lowerBound, modified: modified)
        }
    }

    static let magic = Array("!<arch>\n".utf8)

    static func members(of file: FileBytes, limit: Int) throws -> (members: [Member], hitLimit: Bool) {
        guard try file.read(at: 0, count: 8) == magic else { throw ArchiveError.unrecognized("Not an ar archive") }
        var members: [Member] = []
        var longNames: [UInt8] = []
        var position: UInt64 = 8
        while position < file.size {
            // Writers may pad the last member with a newline.
            if file.size - position < 60 {
                guard try file.read(at: position, count: 60).allSatisfy({ $0 == 0x0A }) else {
                    throw ArchiveError.truncated("The archive ends inside a member header")
                }
                break
            }
            let header = try file.readExactly(at: position, count: 60, "member header")
            guard header[58] == 0x60, header[59] == 0x0A, let size = decimal(header[48..<58]) else {
                throw ArchiveError.corrupt("A member header is damaged")
            }
            var start = position + 60
            guard size <= file.size - start else { throw ArchiveError.truncated("The archive ends inside a member") }
            let end = start + size
            position = end + (size & 1)

            var name = text(header[0..<16])
            if name == "//" {
                guard size <= 1 << 20 else { throw ArchiveError.tooLarge("The long-name table is too large") }
                longNames = try file.readExactly(at: start, count: Int(size), "long-name table")
                continue
            }
            if name == "/" || name == "/SYM64/" || name.hasPrefix("__.SYMDEF") { continue }
            if name.hasPrefix("#1/") {
                guard let length = decimal(Array(name.utf8.dropFirst(3))[...]), length <= size, length <= 4096 else {
                    throw ArchiveError.corrupt("A member's long name is damaged")
                }
                let bytes = try file.readExactly(at: start, count: Int(length), "member name")
                name = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                start += length
            } else if name.hasPrefix("/"), let index = decimal(Array(name.utf8.dropFirst())[...]) {
                guard index < UInt64(longNames.count) else {
                    throw ArchiveError.corrupt("A member's long name points outside the name table")
                }
                let tail = longNames[Int(index)...]
                var bytes = tail.prefix { $0 != 0x0A }
                if bytes.last == UInt8(ascii: "/") { bytes.removeLast() }
                name = String(decoding: bytes, as: UTF8.self)
            } else if name.hasSuffix("/") {
                name.removeLast()
            }
            guard !ArchiveEntry.normalize(name).isEmpty else { continue }
            guard members.count < limit else { return (members, true) }
            let mtime = decimal(header[16..<28]) ?? 0
            members.append(Member(name: name, range: start..<end,
                                  modified: mtime == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(mtime))))
        }
        return (members, false)
    }

    /// A space-padded ASCII header field.
    private static func text(_ bytes: ArraySlice<UInt8>) -> String {
        var trimmed = bytes
        while let last = trimmed.last, last == 0x20 || last == 0 { trimmed.removeLast() }
        return String(decoding: trimmed, as: UTF8.self)
    }

    /// A space-padded decimal field; nil when it holds anything else.
    private static func decimal(_ bytes: ArraySlice<UInt8>) -> UInt64? {
        var value: UInt64 = 0
        var digits = 0
        for byte in bytes {
            if byte == 0x20 || byte == 0 {
                if digits > 0 { break }
                continue
            }
            guard (0x30...0x39).contains(byte) else { return nil }
            let (shifted, overflow) = value.multipliedReportingOverflow(by: 10)
            guard !overflow else { return nil }
            value = shifted + UInt64(byte - 0x30)
            digits += 1
        }
        return digits > 0 ? value : nil
    }
}

// MARK: - RPM

/// An RPM package: a 96-byte lead, a signature header, the main header
/// (the package's fields, and its file list) and a compressed cpio
/// payload. The files are listed from the header, so a payload Spyglass
/// can't decompress (Zstandard, Fedora's default) still lists; only a
/// header without a usable file list sends the listing to the payload.
public enum RPMPackage {
    static let magic: [UInt8] = [0xED, 0xAB, 0xEE, 0xDB]

    public static func read(_ url: URL, limits: ArchiveLimits = .standard) throws -> (listing: ArchiveListing, manifest: PackageManifest?) {
        let file = try FileBytes(url: url)
        let lead = try file.read(at: 0, count: 96)
        guard lead.starts(with: magic) else { throw ArchiveError.unrecognized("Not an RPM package") }
        guard lead.count == 96 else { throw ArchiveError.truncated("The file ends inside the RPM lead") }
        let isSource = lead[6] == 0 && lead[7] == 1

        // The signature header is padded to a multiple of 8 bytes.
        let signature = try RPMHeader(file: file, at: 96)
        let headerStart = 96 + UInt64((signature.length + 7) & ~7)
        let header = try RPMHeader(file: file, at: headerStart)
        let manifest = PackageManifest.rpm(header, isSource: isSource || header.string(RPMHeader.Tag.sourceRPM) == nil)

        if let files = files(in: header) {
            let incomplete: ArchiveListing.Incomplete? = files.count > limits.maxEntries
                ? .entryLimit(total: UInt64(files.count)) : nil
            return (ArchiveListing(entries: Array(files.prefix(limits.maxEntries)), incomplete: incomplete), manifest)
        }

        let payload = headerStart + UInt64(header.length)
        guard payload < file.size else { throw ArchiveError.truncated("The package ends before its payload") }
        if let method = try UndecodableCompression.name(of: file.read(at: payload, count: 4)) {
            return (ArchiveListing(entries: [], incomplete: .unsupportedCompression(method)), manifest)
        }
        let session = try LibArchiveSession(url: url, range: payload..<file.size, formats: .cpio,
                                            deadline: monotonicSeconds() + limits.maxDuration)
        return (try session.listing(maxEntries: limits.maxEntries), manifest)
    }

    /// The files the header lists, ghosts (owned but not shipped) left
    /// out; nil when the header has no file list or a damaged one.
    static func files(in header: RPMHeader) -> [ArchiveEntry]? {
        typealias Tag = RPMHeader.Tag
        var paths: [String]
        if let names = header.strings(Tag.baseNames) {
            guard let folders = header.strings(Tag.dirNames), let indexes = header.integers(Tag.dirIndexes),
                  indexes.count == names.count else { return nil }
            paths = []
            paths.reserveCapacity(names.count)
            for (name, index) in zip(names, indexes) {
                guard index < UInt64(folders.count) else { return nil }
                paths.append(folders[Int(index)] + name)
            }
        } else if let names = header.strings(Tag.oldFileNames) {
            paths = names
        } else {
            return nil
        }
        func column<T>(_ values: [T]?) -> [T]? { values?.count == paths.count ? values : nil }
        let sizes = column(header.integers(Tag.longFileSizes)) ?? column(header.integers(Tag.fileSizes))
        let modes = column(header.integers(Tag.fileModes))
        let times = column(header.integers(Tag.fileModifiedTimes))
        let links = column(header.strings(Tag.fileLinkTargets))
        let flags = column(header.integers(Tag.fileFlags))

        var entries: [ArchiveEntry] = []
        entries.reserveCapacity(paths.count)
        for (index, raw) in paths.enumerated() {
            if let flags, flags[index] & 0x40 != 0 { continue }
            let path = ArchiveEntry.normalize(raw)
            guard !path.isEmpty else { continue }
            let kind: ArchiveEntry.Kind
            switch (modes?[index] ?? 0o100000) & 0o170000 {
            case 0o100000: kind = .file
            case 0o040000: kind = .directory
            case 0o120000: kind = .symlink
            default: kind = .other
            }
            let time = times?[index] ?? 0
            entries.append(ArchiveEntry(path: path, kind: kind, size: kind == .file ? sizes?[index] ?? 0 : 0,
                                        modified: time == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(time)),
                                        linkTarget: kind == .symlink ? links?[index] : nil))
        }
        return entries
    }
}

/// One header structure of an .rpm, the signature or the main header: an
/// index of (tag, type, offset, count) entries over a block of data.
struct RPMHeader {
    enum Tag {
        static let name: UInt32 = 1000
        static let version: UInt32 = 1001
        static let release: UInt32 = 1002
        static let epoch: UInt32 = 1003
        static let summary: UInt32 = 1004
        static let installedSize: UInt32 = 1009
        static let vendor: UInt32 = 1011
        static let license: UInt32 = 1014
        static let packager: UInt32 = 1015
        static let url: UInt32 = 1020
        static let architecture: UInt32 = 1022
        static let oldFileNames: UInt32 = 1027
        static let fileSizes: UInt32 = 1028
        static let fileModes: UInt32 = 1030
        static let fileModifiedTimes: UInt32 = 1034
        static let fileLinkTargets: UInt32 = 1036
        static let fileFlags: UInt32 = 1037
        static let sourceRPM: UInt32 = 1044
        static let dirIndexes: UInt32 = 1116
        static let baseNames: UInt32 = 1117
        static let dirNames: UInt32 = 1118
        static let longFileSizes: UInt32 = 5008
        static let longInstalledSize: UInt32 = 5009
    }

    private struct Entry {
        var type: UInt32
        var offset: Int
        var count: Int
    }

    static let magic: [UInt8] = [0x8E, 0xAD, 0xE8, 0x01]
    /// Bigger headers aren't read; rpm itself allows 256 MB.
    static let maxDataSize = 64 << 20

    /// The structure's size in the file: intro, index and data.
    let length: Int
    private let data: [UInt8]
    private var entries: [UInt32: Entry] = [:]

    init(file: FileBytes, at offset: UInt64) throws {
        let intro = try file.readExactly(at: offset, count: 16, "RPM header")
        guard intro.starts(with: Self.magic) else { throw ArchiveError.corrupt("The RPM header is damaged") }
        let count = Int(Self.be32(intro, 8))
        let size = Int(Self.be32(intro, 12))
        guard count <= 0xFFFF else { throw ArchiveError.corrupt("The RPM header is damaged") }
        guard size <= Self.maxDataSize else { throw ArchiveError.tooLarge("The RPM header is too large") }
        let index = try file.readExactly(at: offset + 16, count: count * 16, "RPM header")
        data = try file.readExactly(at: offset + 16 + UInt64(count * 16), count: size, "RPM header")
        length = 16 + count * 16 + size
        for start in stride(from: 0, to: index.count, by: 16) {
            let tag = Self.be32(index, start)
            let entry = Entry(type: Self.be32(index, start + 4), offset: Int(Self.be32(index, start + 8)),
                              count: Int(Self.be32(index, start + 12)))
            if entries[tag] == nil { entries[tag] = entry }
        }
    }

    /// A string, or the first of a string array or a translated string
    /// (whose first is the untranslated one).
    func string(_ tag: UInt32) -> String? {
        guard let entry = entries[tag], [6, 8, 9].contains(entry.type), entry.count >= 1 else { return nil }
        return strings(at: entry.offset, count: 1)?.first
    }

    func strings(_ tag: UInt32) -> [String]? {
        guard let entry = entries[tag], [6, 8, 9].contains(entry.type) else { return nil }
        return strings(at: entry.offset, count: entry.type == 6 ? 1 : entry.count)
    }

    /// An integer array of any width (INT8, INT16, INT32 or INT64).
    func integers(_ tag: UInt32) -> [UInt64]? {
        guard let entry = entries[tag] else { return nil }
        let width: Int
        switch entry.type {
        case 2: width = 1
        case 3: width = 2
        case 4: width = 4
        case 5: width = 8
        default: return nil
        }
        guard entry.offset <= data.count, entry.count <= (data.count - entry.offset) / width else { return nil }
        var values: [UInt64] = []
        values.reserveCapacity(entry.count)
        var position = entry.offset
        for _ in 0..<entry.count {
            var value: UInt64 = 0
            for byte in data[position..<(position + width)] { value = value << 8 | UInt64(byte) }
            values.append(value)
            position += width
        }
        return values
    }

    private func strings(at offset: Int, count: Int) -> [String]? {
        // Each string takes at least its NUL.
        guard offset <= data.count, count <= data.count - offset else { return nil }
        var strings: [String] = []
        strings.reserveCapacity(count)
        var position = offset
        for _ in 0..<count {
            guard let end = data[position...].firstIndex(of: 0) else { return nil }
            strings.append(String(decoding: data[position..<end], as: UTF8.self))
            position = end + 1
        }
        return strings
    }

    private static func be32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }
}
