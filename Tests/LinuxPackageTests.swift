import XCTest
@testable import SpyglassKit

final class LinuxPackageTests: ArchiveTestCase {

    private func fields(_ manifest: PackageManifest?) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (manifest?.fields ?? []).map { ($0.label, $0.value) })
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - Debian

    /// An ar archive laid out as dpkg-deb writes one: plain names, odd
    /// members padded with a newline.
    private func ar(_ members: [(String, Data)]) -> Data {
        func field(_ text: String, _ width: Int) -> String { text.padding(toLength: width, withPad: " ", startingAt: 0) }
        var out = Data("!<arch>\n".utf8)
        for (name, data) in members {
            let header = field(name, 16) + field("1791455772", 12) + field("0", 6) + field("0", 6) + field("100644", 8)
                + field("\(data.count)", 10) + "`\n"
            out += Data(header.utf8) + data
            if data.count % 2 == 1 { out.append(0x0A) }
        }
        return out
    }

    /// A tarball of `files` made from "." as dpkg-deb makes its members,
    /// compressed by the tar flag `compression` ("-z", "-J", "-j").
    private func tarball(_ files: [String: String], compression: String) throws -> Data {
        let folder = "tar-\(UUID().uuidString)"
        for (path, text) in files { try write("\(folder)/\(path)", text) }
        return try run("/usr/bin/tar", ["--no-mac-metadata", "-c", compression, "-f", "-", "."],
                       in: dir.appendingPathComponent(folder))
    }

    func testListsTheDataAndReadsTheControlFile() throws {
        let control = """
            Package: tool
            Version: 2.4.1-1
            Architecture: arm64
            Maintainer: Jane Doe <jane@example.com>
            Installed-Size: 2048
            Pre-Depends: dpkg (>= 1.19)
            Depends: libc6 (>= 2.34),
             libssl3 (>= 3.0.0)
            Homepage: https://example.com/tool
            Description: A tool that does things
             The long description isn't shown.

            """
        let deb = ar([
            ("debian-binary", Data("2.0\n".utf8)),
            ("control.tar.xz", try tarball(["control": control, "md5sums": "0  usr/bin/tool\n"], compression: "-J")),
            ("data.tar.gz", try tarball(["usr/bin/tool": "#!/bin/sh\n", "usr/share/doc/tool/copyright": "MIT\n"],
                                        compression: "-z")),
        ])
        let (listing, manifest) = try ArchiveReader.listPackage(try write("tool_2.4.1-1_arm64.deb", deb), format: .deb)
        XCTAssertEqual(Set(listing.entries.map(\.path)), ["usr", "usr/bin", "usr/bin/tool", "usr/share", "usr/share/doc",
                                                          "usr/share/doc/tool", "usr/share/doc/tool/copyright"])
        XCTAssertEqual(listing.entries.first { $0.path == "usr/bin/tool" }?.size, 10)
        XCTAssertNil(listing.incomplete)
        XCTAssertEqual(manifest?.kind, "Debian package")
        XCTAssertEqual(manifest?.source, "control.tar.xz/control")
        XCTAssertEqual(manifest?.fields.map(\.label), ["Package", "Version", "Architecture", "Maintainer", "Description",
                                                       "Depends", "Installed size", "Homepage"])
        XCTAssertEqual(fields(manifest)["Version"], "2.4.1-1")
        XCTAssertEqual(fields(manifest)["Description"], "A tool that does things")
        XCTAssertEqual(fields(manifest)["Depends"], "libc6 (>= 2.34), libssl3 (>= 3.0.0)")
        XCTAssertEqual(fields(manifest)["Installed size"], size(2048 * 1024))
    }

    func testZstandardPackagesListTheirOwnParts() throws {
        let zstd = Data([0x28, 0xB5, 0x2F, 0xFD]) + Data(repeating: 0, count: 40)
        let deb = ar([("debian-binary", Data("2.0\n".utf8)), ("control.tar.zst", zstd), ("data.tar.zst", zstd)])
        let (listing, manifest) = try ArchiveReader.listPackage(try write("new_1.0_amd64.deb", deb), format: .deb)
        XCTAssertEqual(listing.entries.map(\.path), ["debian-binary", "control.tar.zst", "data.tar.zst"])
        XCTAssertEqual(listing.entries.map(\.size), [4, 44, 44])
        XCTAssertEqual(listing.incomplete, .unsupportedCompression("Zstandard"))
        XCTAssertEqual(manifest, PackageManifest(kind: "Debian package", source: nil, fields: []))
    }

    func testOtherArArchivesListTheirMembers() throws {
        try write("members/a-member-with-a-long-name.txt", "long")
        try write("members/short.txt", "s")
        // macOS ar writes BSD "#1/<length>" names for long ones.
        try run("/usr/bin/ar", ["rcS", "plain.a", "a-member-with-a-long-name.txt", "short.txt"],
                in: dir.appendingPathComponent("members"))
        let (listing, manifest) = try ArchiveReader.listPackage(dir.appendingPathComponent("members/plain.a"), format: .deb)
        XCTAssertEqual(listing.entries.map(\.path), ["a-member-with-a-long-name.txt", "short.txt"])
        XCTAssertEqual(listing.entries.map(\.size), [4, 1])
        XCTAssertNil(manifest)
    }

    func testReadsTheDebianFixture() throws {
        let (listing, manifest) = try ArchiveReader.listPackage(fixture("sample_1.0_all.deb"), format: .deb)
        XCTAssertEqual(manifest?.kind, "Debian package")
        XCTAssertEqual(manifest?.source, "control.tar.gz/control")
        XCTAssertEqual(fields(manifest), [
            "Package": "sample",
            "Version": "1.0",
            "Architecture": "all",
            "Maintainer": "Spyglass Samples <samples@spyglass.example>",
            "Description": "A sample package for Spyglass",
            "Depends": "libc6 (>= 2.31), python3 (>= 3.8)",
            "Installed size": size(12 * 1024),
            "Homepage": "https://spyglass.example/sample",
        ])
        let byPath = Dictionary(uniqueKeysWithValues: listing.entries.map { ($0.path, $0) })
        XCTAssertEqual(byPath.count, 8)
        XCTAssertEqual(byPath["usr/bin/sample"]?.size, 35)
        XCTAssertEqual(byPath["usr/bin/sample-link"]?.kind, .symlink)
        XCTAssertEqual(byPath["usr/bin/sample-link"]?.linkTarget, "sample")
        XCTAssertEqual(byPath["usr/share/doc/sample"]?.kind, .directory)
        XCTAssertNil(listing.incomplete)
    }

    func testDamagedPackagesThrow() throws {
        let deb = try Data(contentsOf: fixture("sample_1.0_all.deb"))
        // Cut inside the data member, which its header says is longer.
        XCTAssertThrowsError(try DebianPackage.read(try write("cut.deb", deb.prefix(deb.count - 100)))) { error in
            guard case ArchiveError.truncated = error else { return XCTFail("\(error)") }
        }
        let noData = ar([("debian-binary", Data("2.0\n".utf8)),
                         ("control.tar.gz", try tarball(["control": "Package: x\n"], compression: "-z"))])
        XCTAssertThrowsError(try DebianPackage.read(try write("nodata.deb", noData))) { error in
            guard case ArchiveError.corrupt = error else { return XCTFail("\(error)") }
        }
        let junk = Data("!<arch>\n".utf8) + Data(repeating: 0x41, count: 100)
        XCTAssertThrowsError(try DebianPackage.read(try write("junk.deb", junk)))
        XCTAssertThrowsError(try DebianPackage.read(try write("plain.deb", Data("not an ar archive".utf8)))) { error in
            guard case ArchiveError.unrecognized = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: - RPM

    /// An .rpm of `files` (absolute paths; nil contents make a folder),
    /// with the usual fields. `change` edits the tags before they're written.
    private func rpm(_ files: [(String, String?)], payload: [UInt8] = [0x28, 0xB5, 0x2F, 0xFD, 0, 0, 0, 0],
                     isSource: Bool = false, change: (inout [UInt32: RPMBuilder.Value]) -> Void = { _ in }) -> Data {
        var folders: [String] = []
        var names: [String] = []
        var indexes: [UInt32] = []
        for (path, _) in files {
            let slash = path.lastIndex(of: "/")!
            let folder = String(path[...slash])
            if !folders.contains(folder) { folders.append(folder) }
            names.append(String(path[path.index(after: slash)...]))
            indexes.append(UInt32(folders.firstIndex(of: folder)!))
        }
        var tags: [UInt32: RPMBuilder.Value] = [
            100: .strings(["C"]),
            1000: .string("tool"), 1001: .string("2.0"), 1002: .string("3.fc40"), 1004: .i18n(["A tool"]),
            1009: .int32([1234]), 1014: .string("Apache-2.0"), 1022: .string("x86_64"),
            1028: .int32(files.map { UInt32($0.1?.utf8.count ?? 4096) }),
            1030: .int16(files.map { $0.1 == nil ? 0o40755 : 0o100644 }),
            1034: .int32(Array(repeating: 1_791_455_772, count: files.count)),
            1037: .int32(Array(repeating: 0, count: files.count)),
            1044: .string("tool-2.0-3.fc40.src.rpm"),
            1116: .int32(indexes), 1117: .strings(names), 1118: .strings(folders),
            1124: .string("cpio"), 1125: .string("zstd"),
        ]
        change(&tags)
        return RPMBuilder(tags: tags, isSource: isSource, payload: payload).build()
    }

    func testListsFilesFromTheHeaderAndReadsItsFields() throws {
        let files: [(String, String?)] = [("/usr/bin/tool", "#!/bin/sh\n"), ("/usr/share/doc/tool", nil),
                                          ("/usr/share/doc/tool/README", "hello\n"), ("/var/log/tool.log", "")]
        let package = rpm(files) { tags in
            tags[1003] = .int32([1])                                  // epoch
            tags[1037] = .int32([0, 0, 0, 0x40])                      // the log is a ghost: owned, not shipped
            tags[5008] = .int64([5_000_000_000, 4096, 6, 0])          // sizes past 4 GB
        }
        // The payload is Zstandard, which can't be read; the header has everything.
        let (listing, manifest) = try ArchiveReader.listPackage(try write("tool-2.0-3.fc40.x86_64.rpm", package), format: .rpm)
        XCTAssertEqual(listing.entries.map(\.path), ["usr/bin/tool", "usr/share/doc/tool", "usr/share/doc/tool/README"])
        XCTAssertEqual(listing.entries.map(\.kind), [.file, .directory, .file])
        XCTAssertEqual(listing.entries.map(\.size), [5_000_000_000, 0, 6])
        XCTAssertEqual(listing.entries.first?.modified, Date(timeIntervalSince1970: 1_791_455_772))
        XCTAssertNil(listing.incomplete)
        XCTAssertEqual(manifest?.kind, "RPM package")
        XCTAssertNil(manifest?.source)
        XCTAssertEqual(manifest?.fields.map(\.label), ["Name", "Version", "Release", "Architecture", "Summary", "License",
                                                       "Installed size"])
        XCTAssertEqual(fields(manifest), ["Name": "tool", "Version": "1:2.0", "Release": "3.fc40", "Architecture": "x86_64",
                                          "Summary": "A tool", "License": "Apache-2.0", "Installed size": size(1234)])
    }

    func testOldStyleFileNamesAndSymlinks() throws {
        let package = rpm([("/usr/bin/tool", "x"), ("/usr/bin/t", "")]) { tags in
            for tag: UInt32 in [1116, 1117, 1118] { tags[tag] = nil }
            tags[1027] = .strings(["/usr/bin/tool", "/usr/bin/t"])
            tags[1030] = .int16([0o100755, 0o120777])
            tags[1036] = .strings(["", "tool"])
        }
        let listing = try RPMPackage.read(try write("old.rpm", package)).listing
        XCTAssertEqual(listing.entries.map(\.path), ["usr/bin/tool", "usr/bin/t"])
        XCTAssertEqual(listing.entries.map(\.kind), [.file, .symlink])
        XCTAssertEqual(listing.entries.map(\.linkTarget), [nil, "tool"])
    }

    func testSourcePackages() throws {
        let fromLead = rpm([("/tool.spec", "Name: tool\n")], isSource: true)
        XCTAssertEqual(try RPMPackage.read(try write("lead.src.rpm", fromLead)).manifest?.kind, "Source RPM")
        // rpm itself calls a package without a source package name a source package.
        let fromHeader = rpm([("/tool.spec", "Name: tool\n")]) { $0[1044] = nil }
        XCTAssertEqual(try RPMPackage.read(try write("header.src.rpm", fromHeader)).manifest?.kind, "Source RPM")
    }

    func testDamagedFileListFallsBackToThePayload() throws {
        try write("payload/usr/bin/tool", "#!/bin/sh\n")
        let cpio = try run("/usr/bin/bsdtar", ["--no-mac-metadata", "--format", "newc", "-czf", "-", "./usr"],
                           in: dir.appendingPathComponent("payload"))
        let package = rpm([("/usr/bin/tool", "#!/bin/sh\n")], payload: [UInt8](cpio)) { tags in
            tags[1116] = .int32([7])                                  // points past the folder list
            tags[1125] = .string("gzip")
        }
        let listing = try RPMPackage.read(try write("fallback.rpm", package)).listing
        XCTAssertEqual(listing.entries.map(\.path), ["usr", "usr/bin", "usr/bin/tool"])
        XCTAssertEqual(listing.entries.last?.size, 10)
        XCTAssertNil(listing.incomplete)

        // With nothing in the header to go on, a Zstandard payload can't be listed.
        let zstd = rpm([("/usr/bin/tool", "x")]) { tags in
            for tag: UInt32 in [1116, 1117, 1118] { tags[tag] = nil }
        }
        let (unlisted, manifest) = try RPMPackage.read(try write("zstd.rpm", zstd))
        XCTAssertEqual(unlisted.entries, [])
        XCTAssertEqual(unlisted.incomplete, .unsupportedCompression("Zstandard"))
        XCTAssertEqual(fields(manifest)["Name"], "tool")
    }

    func testStopsAtTheEntryLimit() throws {
        let package = rpm([("/a", "1"), ("/b", "2"), ("/c", "3")])
        let listing = try RPMPackage.read(try write("three.rpm", package), limits: ArchiveLimits(maxEntries: 2)).listing
        XCTAssertEqual(listing.entries.map(\.path), ["a", "b"])
        XCTAssertEqual(listing.incomplete, .entryLimit(total: 3))
    }

    func testReadsTheRPMFixture() throws {
        let (listing, manifest) = try ArchiveReader.listPackage(fixture("sample-1.0-1.noarch.rpm"), format: .rpm)
        XCTAssertEqual(manifest?.kind, "RPM package")
        XCTAssertEqual(fields(manifest), [
            "Name": "sample",
            "Version": "1.0",
            "Release": "1",
            "Architecture": "noarch",
            "Summary": "A sample package for Spyglass",
            "License": "MIT",
            "URL": "https://spyglass.example/sample",
            "Packager": "Spyglass Samples <samples@spyglass.example>",
            "Vendor": "Spyglass",
            "Installed size": size(4166),
        ])
        XCTAssertEqual(listing.entries.map(\.path), ["usr/bin/sample", "usr/share/doc/sample", "usr/share/doc/sample/README",
                                                     "usr/bin/sample-link"])
        XCTAssertEqual(listing.entries.map(\.kind), [.file, .directory, .file, .symlink])
        XCTAssertEqual(listing.entries.last?.linkTarget, "sample")
        XCTAssertNil(listing.incomplete)
    }

    func testTruncatedAndForeignFilesThrow() throws {
        let package = try Data(contentsOf: fixture("sample-1.0-1.noarch.rpm"))
        XCTAssertThrowsError(try RPMPackage.read(try write("cut.rpm", package.prefix(400)))) { error in
            guard case ArchiveError.truncated = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try RPMPackage.read(try write("lead.rpm", package.prefix(96)))) { error in
            guard case ArchiveError.truncated = error else { return XCTFail("\(error)") }
        }
        var damaged = [UInt8](package)
        damaged[96] = 0                                                // the signature header's magic
        XCTAssertThrowsError(try RPMPackage.read(try write("damaged.rpm", Data(damaged)))) { error in
            guard case ArchiveError.corrupt = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try RPMPackage.read(try write("not.rpm", Data("hello".utf8)))) { error in
            guard case ArchiveError.unrecognized = error else { return XCTFail("\(error)") }
        }
    }
}

/// Writes .rpm files byte by byte: the 96-byte lead, a signature header,
/// a main header of the given tags, then the payload.
struct RPMBuilder {
    enum Value {
        case string(String), strings([String]), i18n([String])
        case int16([UInt16]), int32([UInt32]), int64([UInt64])
    }

    var tags: [UInt32: Value]
    var isSource = false
    var payload: [UInt8] = []

    /// One header structure: intro, index entries, then the data they
    /// point into, each value aligned to its integer size.
    static func header(_ tags: [UInt32: Value]) -> [UInt8] {
        var index: [UInt8] = []
        var store: [UInt8] = []
        for (tag, value) in tags.sorted(by: { $0.key < $1.key }) {
            let (type, alignment, count, bytes) = encode(value)
            while store.count % alignment != 0 { store.append(0) }
            index.be32(tag); index.be32(type); index.be32(UInt32(store.count)); index.be32(UInt32(count))
            store += bytes
        }
        var out: [UInt8] = [0x8E, 0xAD, 0xE8, 0x01, 0, 0, 0, 0]
        out.be32(UInt32(tags.count)); out.be32(UInt32(store.count))
        return out + index + store
    }

    private static func encode(_ value: Value) -> (type: UInt32, alignment: Int, count: Int, bytes: [UInt8]) {
        var bytes: [UInt8] = []
        switch value {
        case .string(let text):
            return (6, 1, 1, Array(text.utf8) + [0])
        case .strings(let texts):
            return (8, 1, texts.count, texts.flatMap { Array($0.utf8) + [0] })
        case .i18n(let texts):
            return (9, 1, texts.count, texts.flatMap { Array($0.utf8) + [0] })
        case .int16(let values):
            values.forEach { bytes.be16($0) }
            return (3, 2, values.count, bytes)
        case .int32(let values):
            values.forEach { bytes.be32($0) }
            return (4, 4, values.count, bytes)
        case .int64(let values):
            values.forEach { bytes.be64($0) }
            return (5, 8, values.count, bytes)
        }
    }

    func build() -> Data {
        let main = Self.header(tags)
        var signature = Self.header([1000: .int32([UInt32(main.count + payload.count)])])
        while signature.count % 8 != 0 { signature.append(0) }
        let name = Array("tool-2.0-3".utf8)
        var lead: [UInt8] = [0xED, 0xAB, 0xEE, 0xDB, 3, 0]
        lead.be16(isSource ? 1 : 0); lead.be16(1)
        lead += name + [UInt8](repeating: 0, count: 66 - name.count)
        lead.be16(1); lead.be16(5)
        lead += [UInt8](repeating: 0, count: 16)
        return Data(lead + signature + main + payload)
    }
}
