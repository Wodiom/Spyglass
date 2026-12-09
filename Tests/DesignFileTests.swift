import XCTest
@testable import SpyglassKit

final class DesignFileTests: ArchiveTestCase {

    /// Width and height from a PNG's IHDR chunk.
    private func pngSize(_ data: Data?, file: StaticString = #filePath, line: UInt = #line) throws -> [Int] {
        let bytes = try XCTUnwrap(data.map(Array.init), "no preview image", file: file, line: line)
        XCTAssertEqual(Array(bytes.prefix(8)), DesignFile.pngSignature, file: file, line: line)
        guard bytes.count >= 24 else { return [] }
        return [bytes[16..<20].reduce(0) { $0 << 8 | Int($1) }, bytes[20..<24].reduce(0) { $0 << 8 | Int($1) }]
    }

    /// A minimal valid PNG of the given size (the pixel data isn't checked).
    private func png(width: UInt32, height: UInt32) -> [UInt8] {
        func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
            var out: [UInt8] = []
            out.be32(UInt32(body.count))
            let typed = Array(type.utf8) + body
            out += typed
            out.be32(crc32(of: typed))
            return out
        }
        var header: [UInt8] = []
        header.be32(width); header.be32(height)
        header += [8, 6, 0, 0, 0]
        return DesignFile.pngSignature + chunk("IHDR", header) + chunk("IDAT", [0x78, 0x9C, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01])
            + chunk("IEND", [])
    }

    private func zip(_ name: String, _ members: [(String, [UInt8])]) throws -> URL {
        var builder = ZipBuilder()
        builder.members = members.map { ZipBuilder.Member(name: Array($0.0.utf8), data: $0.1) }
        return try write(name, builder.build())
    }

    // MARK: - Fixtures

    func testProcreateReadsTheThumbnailAndTheKeyedArchive() throws {
        let file = try DesignFile.read(at: fixture("sketchbook.procreate"), format: .procreate)
        XCTAssertEqual(try pngSize(file.previewImage), [800, 600])
        XCTAssertEqual(file.width, 2048)
        XCTAssertEqual(file.height, 1536)
        XCTAssertEqual(file.layerCount, 4)
        XCTAssertEqual(file.title, "Harbor at dusk")
        XCTAssertEqual(file.resolution, 264)
        XCTAssertEqual(file.application, "Procreate")
    }

    func testSketchListsPagesInDocumentOrder() throws {
        let file = try DesignFile.read(at: fixture("wireframe.sketch"), format: .sketch)
        XCTAssertEqual(try pngSize(file.previewImage), [1000, 640])
        XCTAssertEqual(file.application, "Sketch 99.1")
        XCTAssertEqual(file.pageNames, ["Home", "Archive", "Symbols"])
        XCTAssertEqual(file.artboardCount, 4)
    }

    func testKritaPrefersTheMergedImageAndCountsNestedLayers() throws {
        let file = try DesignFile.read(at: fixture("painting.kra"), format: .krita)
        XCTAssertEqual(try pngSize(file.previewImage), [900, 600])
        XCTAssertEqual(file.application, "Krita 5.2.2")
        XCTAssertEqual(file.width, 3600)
        XCTAssertEqual(file.height, 2400)
        XCTAssertEqual(file.resolution, 300)
        XCTAssertEqual(file.colorSpace, "RGBA")
        // Two top-level paint layers, a group, and the two layers inside it; masks aren't layers.
        XCTAssertEqual(file.layerCount, 5)
        XCTAssertEqual(file.title, "Morning study")
    }

    func testKritaFallsBackToTheSmallPreview() throws {
        let url = try zip("small.kra", [("mimetype", Array("application/x-krita".utf8)),
                                        ("preview.png", png(width: 256, height: 128))])
        let file = try DesignFile.read(at: url, format: .krita)
        XCTAssertEqual(try pngSize(file.previewImage), [256, 128])
        XCTAssertNil(file.width)
    }

    func testOpenRasterReadsTheStack() throws {
        let file = try DesignFile.read(at: fixture("layers.ora"), format: .openRaster)
        XCTAssertEqual(try pngSize(file.previewImage), [800, 600])
        XCTAssertEqual(file.width, 1600)
        XCTAssertEqual(file.height, 1200)
        XCTAssertEqual(file.resolution, 150)
        XCTAssertEqual(file.layerCount, 3)
    }

    func testOpenRasterWithoutAMergedImageUsesTheThumbnail() throws {
        let url = try zip("old.ora", [("mimetype", Array("image/openraster".utf8)),
                                      ("stack.xml", Array(#"<image w="10" h="20"><stack/></image>"#.utf8)),
                                      ("Thumbnails/thumbnail.png", png(width: 64, height: 32))])
        let file = try DesignFile.read(at: url, format: .openRaster)
        XCTAssertEqual(try pngSize(file.previewImage), [64, 32])
        XCTAssertEqual(file.width, 10)
        XCTAssertEqual(file.layerCount, 0)
    }

    func testZippedFigmaHasAThumbnailAndLegacyFigmaHasNone() throws {
        let zipped = try DesignFile.read(at: fixture("poster.fig"), format: .figma)
        XCTAssertEqual(try pngSize(zipped.previewImage), [800, 500])
        XCTAssertEqual(zipped.title, "Spring poster")

        let legacy = try DesignFile.read(at: fixture("legacy.fig"), format: .figma)
        XCTAssertNil(legacy.previewImage)
        XCTAssertEqual(legacy.application, "Figma")

        let other = try write("other.fig", "not a figma file at all")
        XCTAssertThrowsError(try DesignFile.read(at: other, format: .figma))
    }

    func testClipStudioReadsTheEmbeddedDatabase() throws {
        let file = try DesignFile.read(at: fixture("illustration.clip"), format: .clipStudio)
        XCTAssertEqual(try pngSize(file.previewImage), [840, 600])
        XCTAssertEqual(file.width, 2894)
        XCTAssertEqual(file.height, 4093)
        XCTAssertEqual(file.resolution, 350)
        // Five rows, one of them the canvas's hidden root folder.
        XCTAssertEqual(file.layerCount, 4)
    }

    func testClipStudioRejectsOtherFilesAndCutChunks() throws {
        XCTAssertThrowsError(try DesignFile.read(at: try write("x.clip", "CSFCHUNX"), format: .clipStudio))
        let real = try Data(contentsOf: fixture("illustration.clip"))
        let cut = try write("cut.clip", real.prefix(real.count / 2))
        XCTAssertThrowsError(try DesignFile.read(at: cut, format: .clipStudio))
    }

    func testAffinityPicksTheLargestEmbeddedPNG() throws {
        let file = try DesignFile.read(at: fixture("logo.afdesign"), format: .affinity)
        XCTAssertEqual(try pngSize(file.previewImage), [900, 600])
        XCTAssertEqual(file.application, "Affinity Designer")
    }

    func testAffinityFindsAPNGSplitAcrossReads() throws {
        // The scan reads 4 MB at a time; start the image 3 bytes before a boundary.
        var bytes = [UInt8](repeating: 0x5A, count: (4 << 20) - 3)
        bytes += png(width: 300, height: 200)
        bytes += [UInt8](repeating: 0x5A, count: 1000)
        let file = try DesignFile.read(at: try write("split.af", Data(bytes)), format: .affinity)
        XCTAssertEqual(try pngSize(file.previewImage), [300, 200])
        XCTAssertEqual(file.application, "Affinity")
    }

    func testAffinityIgnoresAnImageThatNeverEnds() throws {
        let whole = png(width: 50, height: 50)
        let bytes = [0x00, 0xFF, 0x4B, 0x41] + whole.dropLast(12) + [UInt8](repeating: 0, count: 64)
        let file = try DesignFile.read(at: try write("broken.afphoto", Data(bytes)), format: .affinity)
        XCTAssertNil(file.previewImage)
    }

    func testZipWithoutTheDocumentThrows() throws {
        let url = try zip("empty.procreate", [("readme.txt", Array("hi".utf8))])
        XCTAssertThrowsError(try DesignFile.read(at: url, format: .procreate))
        XCTAssertThrowsError(try DesignFile.read(at: url, format: .sketch))
    }
}
