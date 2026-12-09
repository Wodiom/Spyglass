import XCTest
@testable import SpyglassKit

final class LibArchiveReaderTests: ArchiveTestCase {

    /// 2026-10-08 10:36:12 UTC, the time stamped on the sample archives.
    private let sampleDate = Date(timeIntervalSince1970: 1_791_455_772)

    /// The small tree project.zip holds, plus a symlink; made once per test.
    private func makeTree() throws -> URL {
        let root = dir.appendingPathComponent("tree", isDirectory: true)
        if FileManager.default.fileExists(atPath: root.path) { return root }
        try write("tree/project/README.md", "# hi\n")
        try write("tree/project/src/main.swift", "print(1)\n")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("project/assets"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("project/latest").path,
                                                   withDestinationPath: "README.md")
        return root
    }

    /// An archive of the tree in `format`, written by bsdtar (libarchive's
    /// own writer).
    private func bsdtar(_ format: String) throws -> URL {
        let root = try makeTree()
        let out = dir.appendingPathComponent("project-\(format).archive")
        try run("/usr/bin/bsdtar", ["--no-mac-metadata", "--format", format, "-cf", out.path, "project"], in: root)
        return out
    }

    func testListsWhatLibarchiveWrites() throws {
        for format in ["7zip", "newc", "odc", "bin", "xar"] {
            let listing = try LibArchiveReader.list(try bsdtar(format))
            let byPath = Dictionary(uniqueKeysWithValues: listing.entries.map { ($0.path, $0) })
            XCTAssertEqual(Set(byPath.keys), ["project", "project/README.md", "project/assets", "project/latest",
                                              "project/src", "project/src/main.swift"], format)
            XCTAssertEqual(byPath["project/README.md"]?.kind, .file, format)
            XCTAssertEqual(byPath["project/README.md"]?.size, 5, format)
            XCTAssertEqual(byPath["project/src/main.swift"]?.size, 9, format)
            XCTAssertEqual(byPath["project/assets"]?.kind, .directory, format)
            XCTAssertEqual(byPath["project/latest"]?.kind, .symlink, format)
            XCTAssertEqual(byPath["project/latest"]?.linkTarget, "README.md", format)
            XCTAssertNil(listing.incomplete, format)
        }
    }

    func testModifiedDateComesFromTheHeader() throws {
        let root = try makeTree()
        try FileManager.default.setAttributes([.modificationDate: sampleDate],
                                              ofItemAtPath: root.appendingPathComponent("project/README.md").path)
        for format in ["7zip", "newc", "xar"] {
            let out = dir.appendingPathComponent("dated-\(format).archive")
            try run("/usr/bin/bsdtar", ["--no-mac-metadata", "--format", format, "-cf", out.path, "project/README.md"],
                    in: root)
            XCTAssertEqual(try LibArchiveReader.list(out).entries.map(\.modified), [sampleDate], format)
        }
    }

    func testNamesBeyondASCII() throws {
        try write("names/naïve café.txt", "x")
        try write("names/日本語/ファイル.txt", "y")
        for format in ["7zip", "newc", "xar"] {
            let out = dir.appendingPathComponent("names-\(format).archive")
            try run("/usr/bin/bsdtar", ["--no-mac-metadata", "--format", format, "-cf", out.path, "naïve café.txt", "日本語"],
                    in: dir.appendingPathComponent("names"))
            XCTAssertEqual(Set(try LibArchiveReader.list(out).entries.map(\.path)),
                           ["naïve café.txt", "日本語", "日本語/ファイル.txt"], format)
        }
    }

    func testListsTheSampleFixtures() throws {
        let everything: Set = ["project", "project/README.md", "project/assets", "project/src", "project/src/main.swift"]
        let expected: [(String, ArchiveFormat, Set<String>)] = [
            ("project.7z", .sevenZip, everything),
            ("project.cpio", .cpio, everything),
            ("project.xar", .xar, everything),
            ("project.rar", .rar, ["project/README.md", "project/assets", "project/src/main.swift"]),
            ("project.lzh", .lha, ["project/README.md", "project/assets", "project/src/main.swift"]),
            // A cabinet has no folder entries, only paths.
            ("project.cab", .cab, ["project/README.md", "project/src/main.swift"]),
        ]
        for (name, format, paths) in expected {
            let listing = try ArchiveReader.list(fixture(name), format: format)
            XCTAssertEqual(Set(listing.entries.map(\.path)), paths, name)
            XCTAssertNil(listing.incomplete, name)
            let main = try XCTUnwrap(listing.entries.first { $0.path == "project/src/main.swift" }, name)
            XCTAssertEqual(main.kind, .file, name)
            XCTAssertEqual(main.size, 9, name)
            XCTAssertFalse(main.isEncrypted, name)
            // A cabinet's DOS times are local time wherever it was made.
            if format != .cab { XCTAssertEqual(main.modified, sampleDate, name) }
        }
    }

    func testFirstBytesWinOverTheName() throws {
        let expected: [(String, ArchiveFormat)] = [
            ("project.7z", .sevenZip), ("project.cpio", .cpio), ("project.xar", .xar), ("project.rar", .rar),
            ("project.cab", .cab), ("project.lzh", .lha), ("sample_1.0_all.deb", .deb),
            ("sample-1.0-1.noarch.rpm", .rpm),
        ]
        for (name, format) in expected {
            XCTAssertEqual(ArchiveReader.sniff([UInt8](try Data(contentsOf: fixture(name)).prefix(512))), format, name)
            let renamed = dir.appendingPathComponent("renamed-\(name).zip")
            try FileManager.default.copyItem(at: fixture(name), to: renamed)
            XCTAssertFalse(try ArchiveReader.list(renamed, format: .zip).entries.isEmpty, name)
        }
        // Old binary cpio counts only when its header holds together.
        let binary = [UInt8](try Data(contentsOf: try bsdtar("bin")).prefix(512))
        XCTAssertEqual(ArchiveReader.sniff(binary), .cpio)
        XCTAssertNil(ArchiveReader.sniff([0xC7, 0x71] + [UInt8](repeating: 0, count: 100)))
        XCTAssertNil(ArchiveReader.sniff(Array("plain text, not an archive".utf8)))
    }

    // MARK: - Encryption

    /// A 7-Zip archive whose header is packed with AES, as 7-Zip writes one
    /// with "encrypt file names" on. The packed bytes stand in for the
    /// encrypted header; nothing gets far enough to decrypt them.
    private func sevenZipWithEncryptedHeader() -> [UInt8] {
        let packed = [UInt8](repeating: 0x5A, count: 32)
        let header: [UInt8] = [0x17,                                // encoded header
                               0x06, 0x00, 0x01, 0x09, 32, 0x00,    // pack info: one 32-byte stream at 0
                               0x07, 0x0B, 0x01, 0x00,              // unpack info: one folder
                               0x01, 0x04, 0x06, 0xF1, 0x07, 0x01,  // one coder: AES-256 + SHA-256
                               0x0C, 32, 0x00,                      // its unpacked size; end
                               0x00]
        var start: [UInt8] = []
        start.le64(UInt64(packed.count)); start.le64(UInt64(header.count)); start.le32(crc32(of: header))
        var signature: [UInt8] = [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0, 4]
        signature.le32(crc32(of: start))
        return signature + start + packed + header
    }

    private func vint(_ value: Int) -> [UInt8] {
        var value = value
        var bytes: [UInt8] = []
        repeat {
            bytes.append(UInt8(value & 0x7F) | (value > 0x7F ? 0x80 : 0))
            value >>= 7
        } while value > 0
        return bytes
    }

    /// A RAR 5 archive opening with an archive encryption header, which
    /// "encrypt file names" puts before everything else.
    private func rar5WithEncryptedHeaders() -> [UInt8] {
        // Type 4, no flags; AES-256, password check present, KDF count, salt, check value.
        let body = vint(4) + vint(0) + vint(0) + vint(1) + [15] + [UInt8](repeating: 7, count: 16)
            + [UInt8](repeating: 0, count: 12)
        let size = vint(body.count)
        var block: [UInt8] = []
        block.le32(crc32(of: size + body))
        return Array("Rar!".utf8) + [0x1A, 0x07, 0x01, 0x00] + block + size + body + [UInt8](repeating: 0xA5, count: 64)
    }

    /// A RAR 1.5-4 block: the low half of the CRC-32 of the rest, then
    /// type, flags, size and fields, then any data.
    private func rar4Block(_ type: UInt8, flags: UInt16, _ fields: [UInt8], data: [UInt8] = []) -> [UInt8] {
        var body: [UInt8] = [type]
        body.le16(flags); body.le16(UInt16(7 + fields.count))
        body += fields
        var block: [UInt8] = []
        block.le16(UInt16(crc32(of: body) & 0xFFFF))
        return block + body + data
    }

    /// A RAR 4 archive of stored members (nil data makes a folder).
    private func rar4(_ members: [(String, [UInt8]?)], locked: Set<String> = [], encryptedHeaders: Bool = false) -> [UInt8] {
        var out: [UInt8] = Array("Rar!".utf8) + [0x1A, 0x07, 0x00]
        out += rar4Block(0x73, flags: encryptedHeaders ? 0x0080 : 0, [0, 0, 0, 0, 0, 0])
        if encryptedHeaders { return out + [UInt8](repeating: 0xA5, count: 64) }
        for (name, data) in members {
            let bytes = data ?? []
            let encoded = Array(name.replacingOccurrences(of: "/", with: "\\").utf8)
            var fields: [UInt8] = []
            fields.le32(UInt32(bytes.count)); fields.le32(UInt32(bytes.count))
            fields.append(0)                                // made on MS-DOS
            fields.le32(crc32(of: bytes))
            fields.le32(0x5D48_5486)                        // DOS time 2026-10-08 10:36:12
            fields += [20, 0x30]                            // RAR 2.0, stored
            fields.le16(UInt16(encoded.count))
            fields.le32(data == nil ? 0x10 : 0x20)
            fields += encoded
            let flags: UInt16 = 0x8000 | (data == nil ? 0x00E0 : 0) | (locked.contains(name) ? 0x0004 : 0)
            out += rar4Block(0x74, flags: flags, fields, data: bytes)
        }
        return out + rar4Block(0x7B, flags: 0x4000, [])
    }

    func testEncryptedFileListsSaySo() throws {
        let archives: [(String, ArchiveFormat, [UInt8])] = [
            ("hidden.7z", .sevenZip, sevenZipWithEncryptedHeader()),
            ("hidden5.rar", .rar, rar5WithEncryptedHeaders()),
            ("hidden4.rar", .rar, rar4([], encryptedHeaders: true)),
        ]
        for (name, format, bytes) in archives {
            let listing = try ArchiveReader.list(try write(name, Data(bytes)), format: format)
            XCTAssertEqual(listing.entries, [], name)
            XCTAssertEqual(listing.incomplete, .encrypted, name)
        }
    }

    func testRAR4MembersAndTheirEncryption() throws {
        let url = try write("locked.rar", Data(rar4([("project/README.md", Array("# hi\n".utf8)),
                                                     ("project/src/main.swift", Array("print(1)\n".utf8)),
                                                     ("project/assets", nil)],
                                                    locked: ["project/src/main.swift"])))
        let listing = try ArchiveReader.list(url, format: .rar)
        XCTAssertEqual(listing.entries.map(\.path), ["project/README.md", "project/src/main.swift", "project/assets"])
        XCTAssertEqual(listing.entries.map(\.kind), [.file, .file, .directory])
        XCTAssertEqual(listing.entries.filter(\.isEncrypted).map(\.path), ["project/src/main.swift"])
        XCTAssertNil(listing.incomplete)
    }

    // MARK: - Limits and damage

    func testStopsAtTheEntryLimitAndSaysSo() throws {
        let limited = try LibArchiveReader.list(fixture("project.cpio"), limits: ArchiveLimits(maxEntries: 2))
        XCTAssertEqual(limited.entries.map(\.path), ["project", "project/README.md"])
        XCTAssertEqual(limited.incomplete, .entryLimit(total: nil))
        XCTAssertNil(try LibArchiveReader.list(fixture("project.cpio"), limits: ArchiveLimits(maxEntries: 5)).incomplete)
    }

    func testStopsWhenTheTimeBudgetRunsOut() throws {
        let session = try LibArchiveSession(url: fixture("project.cpio"), formats: .archives,
                                            deadline: monotonicSeconds() + 0.2)
        Thread.sleep(forTimeInterval: 0.3)
        let listing = try session.listing(maxEntries: 100)
        XCTAssertEqual(listing.entries, [])
        guard case .workLimit = listing.incomplete else { return XCTFail("\(String(describing: listing.incomplete))") }
    }

    func testKeepsEntriesBeforeTheArchiveIsCutShort() throws {
        let cpio = try Data(contentsOf: fixture("project.cpio"))
        // The third member's header starts at byte 256.
        let listing = try LibArchiveReader.list(try write("cut.cpio", cpio.prefix(300)))
        XCTAssertEqual(listing.entries.map(\.path), ["project", "project/README.md"])
        XCTAssertEqual(listing.incomplete, .damaged("The archive is cut short"))

        // RAR 5 always ends with an end-of-archive block. The second
        // member's header starts at byte 62.
        let rar = try Data(contentsOf: fixture("project.rar"))
        let cutRAR = try LibArchiveReader.list(try write("cut.rar", rar.prefix(62)))
        XCTAssertEqual(cutRAR.entries.map(\.path), ["project/README.md"])
        XCTAssertEqual(cutRAR.incomplete, .damaged("The archive is cut short"))
    }

    func testTruncatedDamagedAndForeignFilesThrow() throws {
        let sevenZip = try Data(contentsOf: fixture("project.7z"))
        // 7-Zip keeps its file list at the end.
        XCTAssertThrowsError(try LibArchiveReader.list(try write("cut.7z", sevenZip.prefix(sevenZip.count - 20))))
        var damaged = [UInt8](sevenZip)
        damaged[damaged.count - 10] ^= 0xFF
        XCTAssertThrowsError(try LibArchiveReader.list(try write("damaged.7z", Data(damaged)))) { error in
            guard case ArchiveError.corrupt = error else { return XCTFail("\(error)") }
        }
        let garbage = Data((0..<5000).map { UInt8(truncatingIfNeeded: $0 * 31) })
        XCTAssertThrowsError(try LibArchiveReader.list(try write("garbage.rar", garbage))) { error in
            guard case ArchiveError.unrecognized = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try LibArchiveReader.list(try write("empty.cab", Data())))
        let rar = try Data(contentsOf: fixture("project.rar"))
        XCTAssertThrowsError(try LibArchiveReader.list(try write("stub.rar", rar.prefix(20)))) { error in
            guard case ArchiveError.truncated = error else { return XCTFail("\(error)") }
        }
        let lha = try Data(contentsOf: fixture("project.lzh"))
        XCTAssertThrowsError(try LibArchiveReader.list(try write("cut.lzh", lha.prefix(30))))
    }
}
