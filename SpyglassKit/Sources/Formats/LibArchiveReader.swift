import Foundation
import CLibArchive
import zlib

/// Lists 7-Zip, RAR, CAB, LHA, cpio and xar archives through the system
/// libarchive. Listing reads only headers: member data is skipped (a solid
/// archive has to decode it to get past it, and throws it away). Member
/// data is read only through `MemberStream`, and nothing is ever written
/// anywhere.
public enum LibArchiveReader {

    public static func list(_ url: URL, limits: ArchiveLimits = .standard) throws -> ArchiveListing {
        let session = try LibArchiveSession(url: url, formats: .archives,
                                            deadline: monotonicSeconds() + limits.maxDuration)
        return try session.listing(maxEntries: limits.maxEntries)
    }

    /// A regular file met by a `MemberStream`, with its data when the
    /// caller asked for it and it fit.
    public struct Member: Sendable {
        public var path: String
        /// The size the header records, when it records one.
        public var size: UInt64?
        public var data: Data?
    }

    /// Walks an archive's files front to back, reading the ones the caller
    /// wants. A solid 7-Zip or RAR archive can only be decoded in order, so
    /// this is how to get at its contents: one pass, picking members off as
    /// they go by. Not thread-safe; use it from one task at a time.
    public final class MemberStream {
        private let session: LibArchiveSession
        private let maxTotalBytes: Int
        private var totalBytes = 0

        /// `maxDuration` bounds the whole walk and `maxTotalBytes` the data
        /// read across all members; past either, `next` throws.
        public init(url: URL, maxDuration: TimeInterval, maxTotalBytes: Int) throws {
            session = try LibArchiveSession(url: url, formats: .archives,
                                            deadline: monotonicSeconds() + maxDuration)
            self.maxTotalBytes = maxTotalBytes
        }

        /// The next regular file, nil at the end. `wants` sees the
        /// normalized path and says whether to read the data; members over
        /// `maxSize` come back without it.
        public func next(maxSize: Int, wants: (String) -> Bool) throws -> Member? {
            guard totalBytes < maxTotalBytes else {
                throw ArchiveError.tooLarge("The archive holds more than \(maxTotalBytes) bytes")
            }
            let member = try session.nextFile(maxSize: maxSize, wants: wants)
            totalBytes += member?.data?.count ?? 0
            return member
        }
    }
}

/// One libarchive read of a file, or of a byte range inside one (a tarball
/// inside a .deb, an .rpm's payload). It reads through its own callbacks
/// rather than `archive_read_open_filename`, so a range reads like a whole
/// file and the time budget can stop libarchive in the middle of a member.
final class LibArchiveSession {
    enum Formats {
        /// The archive formats Spyglass hands to libarchive.
        case archives
        /// A tarball, compressed or not: a .deb's control and data members.
        case tarball
        /// A cpio archive, compressed or not: an .rpm's payload.
        case cpio
    }

    private let source: RangeSource
    private let archive: OpaquePointer

    init(url: URL, range: Range<UInt64>? = nil, formats: Formats, deadline: TimeInterval) throws {
        source = try RangeSource(url: url, range: range, deadline: deadline)
        guard let archive = archive_read_new() else { throw ArchiveError.unsupported("libarchive couldn't start") }
        self.archive = archive

        // Only decoders that run in-process. libarchive handles zstd, lz4
        // and a few others by launching an outside program, which the
        // sandbox forbids, so those are left out and named by the callers.
        archive_read_support_filter_gzip(archive)
        archive_read_support_filter_bzip2(archive)
        archive_read_support_filter_xz(archive)
        archive_read_support_filter_lzma(archive)
        archive_read_support_filter_lzip(archive)
        archive_read_support_filter_compress(archive)
        switch formats {
        case .archives:
            archive_read_support_format_7zip(archive)
            archive_read_support_format_rar(archive)
            archive_read_support_format_rar5(archive)
            archive_read_support_format_cab(archive)
            archive_read_support_format_lha(archive)
            archive_read_support_format_cpio(archive)
            archive_read_support_format_xar(archive)
            archive_read_support_format_tar(archive)
        case .tarball:
            archive_read_support_format_tar(archive)
        case .cpio:
            archive_read_support_format_cpio(archive)
        }

        archive_read_set_read_callback(archive, readBlock)
        archive_read_set_skip_callback(archive, skipBytes)
        archive_read_set_seek_callback(archive, seekTo)
        archive_read_set_callback_data(archive, Unmanaged.passUnretained(source).toOpaque())
        if archive_read_open1(archive) < ARCHIVE_WARN {
            throw failure()
        }
    }

    deinit {
        archive_read_free(archive)
    }

    /// Every entry's header, up to the entry cap and the time budget. An
    /// error after some entries keeps them and says why the list stops.
    func listing(maxEntries: Int) throws -> ArchiveListing {
        var entries: [ArchiveEntry] = []
        var incomplete: ArchiveListing.Incomplete?
        // Entries libarchive gave up on but could step past.
        var skippedInARow = 0
        walk: while true {
            if monotonicSeconds() > source.deadline {
                incomplete = workLimit
                break
            }
            var header: OpaquePointer?
            let status = archive_read_next_header(archive, &header)
            switch status {
            case ARCHIVE_EOF:
                // libarchive reports a RAR 5 that runs out before its
                // closing end-of-archive block as a plain end.
                if archive_format(archive) == ARCHIVE_FORMAT_RAR_V5, !endsWithRAR5EndBlock() {
                    incomplete = try stop(after: entries, because: .truncated("The archive is cut short"))
                }
                break walk
            case ARCHIVE_OK, ARCHIVE_WARN:
                skippedInARow = 0
                if let header, let entry = Self.entry(header) {
                    if entries.count >= maxEntries {
                        incomplete = .entryLimit(total: nil)
                        break walk
                    }
                    entries.append(entry)
                }
                // Never read: skipping costs nothing in most formats.
                if archive_read_data_skip(archive) == ARCHIVE_FATAL {
                    incomplete = try stop(after: entries)
                    break walk
                }
            case ARCHIVE_RETRY, ARCHIVE_FAILED:
                skippedInARow += 1
                if skippedInARow > 100 {
                    incomplete = try stop(after: entries)
                    break walk
                }
            default:
                incomplete = try stop(after: entries)
                break walk
            }
        }
        return ArchiveListing(entries: entries, incomplete: incomplete)
    }

    /// Up to `maxSize` bytes of the first member at `path` (compared after
    /// normalizing, so "./control" matches "control"); nil when there's no
    /// such member or it's larger.
    func contents(ofMemberAt path: String, maxSize: Int) throws -> Data? {
        var skippedInARow = 0
        while true {
            var header: OpaquePointer?
            let status = archive_read_next_header(archive, &header)
            if status == ARCHIVE_EOF { return nil }
            guard status == ARCHIVE_OK || status == ARCHIVE_WARN, let header else {
                skippedInARow += 1
                if (status == ARCHIVE_RETRY || status == ARCHIVE_FAILED) && skippedInARow <= 100 { continue }
                throw failure()
            }
            skippedInARow = 0
            guard let name = Self.path(header), ArchiveEntry.normalize(name) == path else { continue }
            if archive_entry_size_is_set(header) != 0, archive_entry_size(header) > Int64(maxSize) { return nil }
            var data = Data()
            let chunk = UnsafeMutableRawPointer.allocate(byteCount: 64 * 1024, alignment: 1)
            defer { chunk.deallocate() }
            while true {
                let count = archive_read_data(archive, chunk, 64 * 1024)
                if count == 0 { return data }
                guard count > 0 else { throw failure() }
                guard data.count + count <= maxSize else { return nil }
                data.append(chunk.assumingMemoryBound(to: UInt8.self), count: count)
            }
        }
    }

    /// The next regular file's header, and its data when `wants` asks for
    /// it and it is no larger than `maxSize`. Nil at the end of the archive.
    func nextFile(maxSize: Int, wants: (String) -> Bool) throws -> LibArchiveReader.Member? {
        var skippedInARow = 0
        while true {
            var header: OpaquePointer?
            let status = archive_read_next_header(archive, &header)
            if status == ARCHIVE_EOF { return nil }
            guard status == ARCHIVE_OK || status == ARCHIVE_WARN, let header else {
                skippedInARow += 1
                if (status == ARCHIVE_RETRY || status == ARCHIVE_FAILED) && skippedInARow <= 100 { continue }
                throw failure()
            }
            skippedInARow = 0
            guard let entry = Self.entry(header), entry.kind == .file else { continue }
            let size = archive_entry_size_is_set(header) != 0 ? entry.size : nil
            var member = LibArchiveReader.Member(path: entry.path, size: size, data: nil)
            guard wants(entry.path), !entry.isEncrypted, (size ?? 0) <= UInt64(maxSize) else {
                if archive_read_data_skip(archive) == ARCHIVE_FATAL { throw failure() }
                return member
            }
            var data = Data()
            if let size { data.reserveCapacity(Int(size)) }
            let chunk = UnsafeMutableRawPointer.allocate(byteCount: 64 * 1024, alignment: 1)
            defer { chunk.deallocate() }
            while true {
                let count = archive_read_data(archive, chunk, 64 * 1024)
                if count == 0 { break }
                guard count > 0 else { throw failure() }
                guard data.count + count <= maxSize else {
                    // The header undersold the size; drop the rest.
                    if archive_read_data_skip(archive) == ARCHIVE_FATAL { throw failure() }
                    return member
                }
                data.append(chunk.assumingMemoryBound(to: UInt8.self), count: count)
            }
            member.data = data
            return member
        }
    }

    // MARK: - Entries

    private static func entry(_ header: OpaquePointer) -> ArchiveEntry? {
        guard let name = path(header) else { return nil }
        let path = ArchiveEntry.normalize(name)
        guard !path.isEmpty else { return nil }

        var kind: ArchiveEntry.Kind
        var linkTarget: String?
        if let target = text(archive_entry_hardlink_utf8(header)) ?? text(archive_entry_hardlink(header)) {
            kind = .hardlink
            linkTarget = target
        } else {
            switch Int32(archive_entry_filetype(header)) & AE_IFMT {
            case AE_IFREG:
                kind = .file
            case AE_IFDIR:
                kind = .directory
            case AE_IFLNK:
                kind = .symlink
                linkTarget = text(archive_entry_symlink_utf8(header)) ?? text(archive_entry_symlink(header))
            default:
                kind = .other
            }
        }
        var size: UInt64 = 0
        if kind == .file, archive_entry_size_is_set(header) != 0 {
            size = UInt64(max(0, archive_entry_size(header)))
        }
        // Writers that record no time leave zero; that's "unknown", not 1970.
        var modified: Date?
        if archive_entry_mtime_is_set(header) != 0, archive_entry_mtime(header) != 0 {
            modified = Date(timeIntervalSince1970: TimeInterval(archive_entry_mtime(header))
                                + TimeInterval(archive_entry_mtime_nsec(header)) / 1e9)
        }
        // In an encrypted 7-Zip archive libarchive flags the folders too;
        // only a file's contents can actually be locked.
        return ArchiveEntry(path: path, kind: kind, size: size, modified: modified,
                            isEncrypted: kind == .file && archive_entry_is_encrypted(header) != 0,
                            linkTarget: linkTarget)
    }

    /// The entry's name as UTF-8. libarchive converts what the format
    /// stores (UTF-16, a code page) when it can; failing that, the raw
    /// bytes are read as UTF-8 with replacements.
    private static func path(_ header: OpaquePointer) -> String? {
        text(archive_entry_pathname_utf8(header)) ?? text(archive_entry_pathname(header))
    }

    private static func text(_ pointer: UnsafePointer<CChar>?) -> String? {
        guard let pointer, pointer.pointee != 0 else { return nil }
        return String(decoding: UnsafeRawBufferPointer(start: pointer, count: strlen(pointer)), as: UTF8.self)
    }

    // MARK: - Errors

    private var workLimit: ArchiveListing.Incomplete {
        .workLimit(decompressedBytes: UInt64(max(0, archive_filter_bytes(archive, 0))))
    }

    /// Whether the archive's last bytes are a RAR 5 end-of-archive block:
    /// CRC-32, then the size of the rest, type 5, flags and end flags.
    private func endsWithRAR5EndBlock() -> Bool {
        let tail = source.lastBytes(16)
        // At least the CRC and four one-byte numbers.
        guard tail.count >= 8 else { return false }
        for start in stride(from: tail.count - 8, through: 0, by: -1) {
            var index = start + 4
            var size = 0
            var shift = 0
            while index < tail.count, shift < 28 {
                let byte = tail[index]
                index += 1
                size |= Int(byte & 0x7F) << shift
                if byte & 0x80 == 0 { break }
                shift += 7
            }
            // The size counts what follows it, which must reach the end.
            guard size >= 3, index + size == tail.count, tail[index] == 5 else { continue }
            let stored = (0..<4).reduce(UInt32(0)) { $0 | UInt32(tail[start + $1]) << (8 * $1) }
            let computed = tail[(start + 4)...].withUnsafeBufferPointer {
                UInt32(zlib.crc32(0, $0.baseAddress, uInt($0.count)))
            }
            if stored == computed { return true }
        }
        return false
    }

    /// Why the listing stops after `entries`, or the error to throw when
    /// there are none to show. The cause is libarchive's last error unless
    /// the caller knows better.
    private func stop(after entries: [ArchiveEntry], because cause: ArchiveError? = nil) throws -> ArchiveListing.Incomplete {
        if source.timedOut { return workLimit }
        let error = cause ?? failure()
        if case .unsupported(let reason) = error, reason == Self.encryptedListing { return .encrypted }
        guard !entries.isEmpty else { throw error }
        return .damaged(error.description)
    }

    static let encryptedListing = "The archive's file list is encrypted"

    /// libarchive's last error as an `ArchiveError`, in plainer words
    /// where the cause is clear.
    private func failure() -> ArchiveError {
        if source.timedOut { return .tooLarge("Listing the archive took too long") }
        if source.readFailed { return .truncated("The file couldn't be read") }
        // libarchive leaves no message when the input simply runs out.
        guard let message = Self.text(archive_error_string(archive)) else {
            return source.reachedEnd ? .truncated("The archive is cut short") : .corrupt("The archive is damaged")
        }
        // 7-Zip says "The archive header is encrypted", RAR "RAR encryption
        // support unavailable" or "Encryption is not supported".
        if message.range(of: "encrypt", options: .caseInsensitive) != nil {
            return .unsupported(Self.encryptedListing)
        }
        if message.hasPrefix("Unrecognized archive format") {
            return .unrecognized("Not an archive Spyglass can read")
        }
        if message.range(of: "truncated", options: .caseInsensitive) != nil || message.hasPrefix("Premature end") {
            return .truncated("The archive is cut short")
        }
        var reason = message.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(["."]))
        if let first = reason.first, first.isLowercase { reason = first.uppercased() + reason.dropFirst() }
        return .corrupt(reason.isEmpty ? "The archive is damaged" : reason)
    }
}

// MARK: - Reading

/// Hands libarchive one byte range of a file and refuses to read on once
/// the time budget runs out, which ends whatever libarchive was doing
/// (even decoding a solid block) with an error the session recognizes.
private final class RangeSource {
    let deadline: TimeInterval
    private let handle: FileHandle
    private let start: UInt64
    private let end: UInt64
    private var position: UInt64
    private let buffer: UnsafeMutableRawPointer
    private static let blockSize = 128 * 1024

    private(set) var timedOut = false
    /// libarchive asked for bytes past the end of the range.
    private(set) var reachedEnd = false
    private(set) var readFailed = false

    init(url: URL, range: Range<UInt64>?, deadline: TimeInterval) throws {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw ArchiveError.unrecognized("Can't open \(url.lastPathComponent)")
        }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_size >= 0 else {
            throw ArchiveError.unrecognized("Can't read \(url.lastPathComponent)")
        }
        let range = range ?? 0..<UInt64(info.st_size)
        guard range.upperBound <= UInt64(info.st_size) else {
            throw ArchiveError.truncated("The file ends inside the archive")
        }
        self.handle = handle
        self.deadline = deadline
        start = range.lowerBound
        end = range.upperBound
        position = range.lowerBound
        buffer = .allocate(byteCount: Self.blockSize, alignment: 16)
    }

    deinit {
        buffer.deallocate()
        try? handle.close()
    }

    func read(into out: UnsafeMutablePointer<UnsafeRawPointer?>) -> Int {
        if monotonicSeconds() > deadline {
            timedOut = true
            return -1
        }
        out.pointee = UnsafeRawPointer(buffer)
        guard position < end else {
            reachedEnd = true
            return 0
        }
        let wanted = Int(min(UInt64(Self.blockSize), end - position))
        var done = 0
        while done < wanted {
            let got = pread(handle.fileDescriptor, buffer + done, wanted - done, off_t(position) + off_t(done))
            if got < 0 {
                if errno == EINTR { continue }
                readFailed = true
                return -1
            }
            if got == 0 { break }
            done += got
        }
        if done == 0 { reachedEnd = true }
        position += UInt64(done)
        return done
    }

    func skip(_ request: Int64) -> Int64 {
        guard request > 0, position < end else { return 0 }
        let step = min(UInt64(request), end - position)
        position += step
        return Int64(step)
    }

    /// The range's last `count` bytes (all of it when it's shorter), read
    /// without moving libarchive's position; empty if the read fails.
    func lastBytes(_ count: Int) -> [UInt8] {
        let length = Int(min(UInt64(count), end - start))
        var bytes = [UInt8](repeating: 0, count: length)
        let got = bytes.withUnsafeMutableBytes {
            pread(handle.fileDescriptor, $0.baseAddress, length, off_t(end) - off_t(length))
        }
        return got == length ? bytes : []
    }

    /// Positions are relative to the range. Seeking past its end is
    /// allowed, as with a file; reads there find nothing.
    func seek(_ offset: Int64, whence: Int32) -> Int64 {
        let base: Int64
        switch whence {
        case SEEK_SET: base = 0
        case SEEK_CUR: base = Int64(position - start)
        case SEEK_END: base = Int64(end - start)
        default: return Int64(ARCHIVE_FATAL)
        }
        let (target, overflow) = base.addingReportingOverflow(offset)
        guard !overflow, target >= 0, UInt64(target) <= UInt64.max - start else { return Int64(ARCHIVE_FATAL) }
        position = start + UInt64(target)
        return target
    }
}

private func readBlock(_ archive: OpaquePointer?, _ context: UnsafeMutableRawPointer?,
                       _ buffer: UnsafeMutablePointer<UnsafeRawPointer?>?) -> Int {
    guard let context, let buffer else { return -1 }
    return Unmanaged<RangeSource>.fromOpaque(context).takeUnretainedValue().read(into: buffer)
}

private func skipBytes(_ archive: OpaquePointer?, _ context: UnsafeMutableRawPointer?, _ request: Int64) -> Int64 {
    guard let context else { return 0 }
    return Unmanaged<RangeSource>.fromOpaque(context).takeUnretainedValue().skip(request)
}

private func seekTo(_ archive: OpaquePointer?, _ context: UnsafeMutableRawPointer?,
                    _ offset: Int64, _ whence: Int32) -> Int64 {
    guard let context else { return Int64(ARCHIVE_FATAL) }
    return Unmanaged<RangeSource>.fromOpaque(context).takeUnretainedValue().seek(offset, whence: whence)
}
