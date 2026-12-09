import CryptoKit
import XCTest
@testable import SpyglassKit

final class ChromeExtensionTests: ArchiveTestCase {

    private let manifestJSON = """
        {
          "manifest_version": 3,
          "name": "__MSG_appName__",
          "version": "3.1.0",
          "default_locale": "en",
          "description": "Blocks things",
          "permissions": ["storage", "tabs", "scripting"],
          "host_permissions": ["<all_urls>"]
        }
        """

    private func fields(_ manifest: PackageManifest?) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (manifest?.fields ?? []).map { ($0.label, $0.value) })
    }

    /// The extension's files, as a zip with offsets counted from its own start.
    private func extensionZip() -> ZipBuilder {
        var builder = ZipBuilder()
        builder.members = [
            .init(name: Array("manifest.json".utf8), data: Array(manifestJSON.utf8)),
            .init(name: Array("_locales/en/messages.json".utf8), data: Array(#"{ "AppName": { "message": "Blocker" } }"#.utf8)),
            .init(name: Array("js/background.js".utf8), data: Array("console.log(1)\n".utf8)),
        ]
        return builder
    }

    /// How Chrome writes an ID: 16 bytes as the letters a to p.
    private func extensionID(_ bytes: [UInt8]) -> String {
        String(bytes.prefix(16).flatMap { [$0 >> 4, $0 & 0x0F] }.map { Character(Unicode.Scalar(0x61 + $0)) })
    }

    private func protobuf(_ field: UInt64, _ bytes: [UInt8]) -> [UInt8] {
        func varint(_ value: UInt64) -> [UInt8] {
            var value = value
            var out: [UInt8] = []
            repeat {
                out.append(UInt8(value & 0x7F) | (value > 0x7F ? 0x80 : 0))
                value >>= 7
            } while value > 0
            return out
        }
        return varint(field << 3 | 2) + varint(UInt64(bytes.count)) + bytes
    }

    /// Stands in for a DER public key; only its hash matters here.
    private let publicKey = (0..<294).map { UInt8(truncatingIfNeeded: $0 * 7) }

    /// A CRX3: "Cr24", version 3, then a CrxFileHeader whose signed data
    /// carries the ID's 16 bytes.
    private func crx3(_ zip: ZipBuilder, id: [UInt8]) -> Data {
        let proof = protobuf(1, publicKey) + protobuf(2, [UInt8](repeating: 1, count: 256))
        let header = protobuf(2, proof) + protobuf(10000, protobuf(1, id))
        var builder = zip
        builder.prefix = Array("Cr24".utf8)
        builder.prefix.le32(3); builder.prefix.le32(UInt32(header.count))
        builder.prefix += header
        return builder.build()
    }

    func testReadsACRX3Package() throws {
        let id = Array(SHA256.hash(data: Data(publicKey)).prefix(16))
        let url = try write("blocker.crx", crx3(extensionZip(), id: id))
        let (listing, manifest) = try ArchiveReader.listPackage(url, type: .crx)
        XCTAssertEqual(listing.entries.map(\.path), ["manifest.json", "_locales/en/messages.json", "js/background.js"])
        XCTAssertEqual(manifest?.kind, "Chrome extension")
        XCTAssertEqual(manifest?.source, "manifest.json")
        XCTAssertEqual(fields(manifest), [
            "Name": "Blocker",
            "Version": "3.1.0",
            "ID": extensionID(id),
            "Manifest version": "3",
            "Permissions": "3",
            "Host permissions": "1",
            "Description": "Blocks things",
        ])
        // Members are found through offsets that don't count the header.
        let reader = try ZipReader(url: url)
        XCTAssertEqual(reader.crx?.version, 3)
        XCTAssertEqual(try reader.contents(of: reader.entries[2], maxSize: 100), Data("console.log(1)\n".utf8))
    }

    func testReadsACRX2Package() throws {
        let signature = [UInt8](repeating: 2, count: 128)
        var builder = extensionZip()
        builder.prefix = Array("Cr24".utf8)
        builder.prefix.le32(2); builder.prefix.le32(UInt32(publicKey.count)); builder.prefix.le32(UInt32(signature.count))
        builder.prefix += publicKey + signature
        let url = try write("legacy.crx", builder.build())
        let (listing, manifest) = try ArchiveReader.listPackage(url, type: .crx)
        XCTAssertEqual(listing.entries.count, 3)
        // CRX2 carries the key itself; the ID is its hash.
        XCTAssertEqual(fields(manifest)["ID"], extensionID(Array(SHA256.hash(data: Data(publicKey)))))
        let reader = try ZipReader(url: url)
        XCTAssertEqual(reader.crx?.version, 2)
        XCTAssertEqual(try reader.contents(of: reader.entries[0], maxSize: 1000), Data(manifestJSON.utf8))
    }

    func testCutShortExtensionSaysSo() throws {
        let whole = crx3(extensionZip(), id: [UInt8](repeating: 0, count: 16))
        XCTAssertThrowsError(try ZipReader(url: try write("cut.crx", whole.prefix(whole.count - 40)))) { error in
            guard case ArchiveError.truncated = error else { return XCTFail("\(error)") }
        }
    }

    func testHeaderParsing() {
        func header(_ version: UInt32, _ fields: [UInt32]) -> [UInt8] {
            var bytes = Array("Cr24".utf8)
            bytes.le32(version)
            fields.forEach { bytes.le32($0) }
            return bytes
        }
        XCTAssertEqual(CRXHeader(header(3, [10]), fileSize: 100)?.version, 3)
        XCTAssertEqual(CRXHeader(header(3, [10]), fileSize: 100)?.length, 22)
        XCTAssertEqual(CRXHeader(header(2, [5, 7]), fileSize: 100)?.length, 28)
        XCTAssertNil(CRXHeader(header(4, [10]), fileSize: 100))                 // unknown version
        XCTAssertNil(CRXHeader(header(3, [1000]), fileSize: 100))               // longer than the file
        XCTAssertNil(CRXHeader([0x50, 0x4B, 0x03, 0x04] + [UInt8](repeating: 0, count: 12), fileSize: 100))
    }

    func testProtobufFieldLookup() {
        // A varint, a fixed64 and a fixed32 field come before the bytes.
        let message: [UInt8] = [0x08, 0x96, 0x01, 0x11] + [UInt8](repeating: 0, count: 8)
            + [0x1D, 0, 0, 0, 0] + [0x22, 0x02, 0xAB, 0xCD]
        XCTAssertEqual(PackageManifest.protobufBytes(field: 4, in: message[...]).map(Array.init), [0xAB, 0xCD])
        XCTAssertNil(PackageManifest.protobufBytes(field: 5, in: message[...]))
        // The last field's length runs past the end.
        XCTAssertNil(PackageManifest.protobufBytes(field: 4, in: message.dropLast()))
    }

    func testReadsTheChromeFixture() throws {
        let (listing, manifest) = try ArchiveReader.listPackage(fixture("sample.crx"), type: .crx)
        XCTAssertEqual(manifest?.kind, "Chrome extension")
        XCTAssertEqual(fields(manifest), [
            "Name": "Spyglass Sample",
            "Version": "1.2.0",
            "ID": "ngnjodiffommgojelfcfkpejpjfakkmj",
            "Manifest version": "3",
            "Permissions": "2",
            "Host permissions": "1",
            "Description": "A sample Chrome extension.",
        ])
        XCTAssertEqual(Set(listing.entries.map(\.path)), ["manifest.json", "background.js", "_locales", "_locales/en",
                                                          "_locales/en/messages.json"])
        XCTAssertNil(listing.incomplete)
    }

    func testExtensionsRouteAsPackages() {
        XCTAssertEqual(PackageType(filename: "Blocker.CRX"), .crx)
    }
}
