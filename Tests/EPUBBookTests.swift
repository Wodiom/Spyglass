import XCTest
@testable import SpyglassKit

final class EPUBBookTests: ArchiveTestCase {

    private let container = """
        <?xml version="1.0"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles><rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles>
        </container>
        """

    private func package(metadata: String = "<dc:title>Plain</dc:title>", manifest: String = "",
                         spine: String = "", version: String = "3.0") -> String {
        """
        <?xml version="1.0"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="\(version)">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">\(metadata)</metadata>
          <manifest>\(manifest)</manifest>
          <spine>\(spine)</spine>
        </package>
        """
    }

    /// A stored-only EPUB with the given members after `mimetype`.
    private func epub(_ members: [(String, String)], name: String = "book.epub") throws -> URL {
        var builder = ZipBuilder()
        builder.members.append(ZipBuilder.Member(name: Array("mimetype".utf8), data: Array("application/epub+zip".utf8)))
        for (path, text) in members {
            builder.members.append(ZipBuilder.Member(name: Array(path.utf8), data: Array(text.utf8)))
        }
        return try write(name, builder.build())
    }

    private func titles(_ entries: [EPUBBook.TOCEntry]) -> [String] {
        entries.flatMap { [$0.title] + titles($0.children) }
    }

    // MARK: - Fixtures

    func testReadsTheEPUB3Fixture() throws {
        let book = try EPUBBook.read(at: fixture("book3.epub"))
        XCTAssertEqual(book.version, "3.0")
        XCTAssertEqual(book.title, "The Lantern Keeper")
        XCTAssertEqual(book.creators, [EPUBBook.Creator(name: "Mara Ellison", role: "aut"),
                                       EPUBBook.Creator(name: "Tomas Varga", role: "ill")])
        XCTAssertEqual(book.languages, ["en"])
        XCTAssertEqual(book.publisher, "Harbor Light Press")
        XCTAssertEqual(book.date, "2024-03-15")
        XCTAssertEqual(book.identifier, "urn:uuid:8f1c2d0e-5a7b-4c3d-9e2f-1a2b3c4d5e6f")
        XCTAssertEqual(book.isbn, "9780306406157")
        XCTAssertEqual(book.subjects, ["Fiction", "Lighthouses"])
        XCTAssertEqual(book.description, """
            On a storm-battered island, Ada Wren inherits a lighthouse & the secrets that came with it.

            A quiet story about keeping a light on for strangers.
            """)
        XCTAssertEqual(book.packagePath, "OEBPS/content.opf")
        XCTAssertEqual(book.manifestCount, 5)
        XCTAssertEqual(book.spineCount, 3)
        XCTAssertEqual(book.cover?.prefix(4), Data([0x89, 0x50, 0x4E, 0x47]))
        XCTAssertNil(book.protection)

        XCTAssertEqual(book.tocSource, .nav)
        XCTAssertFalse(book.tocTruncated)
        // The landmarks nav comes first in the file but isn't the TOC.
        XCTAssertEqual(book.toc.map(\.title), ["Part One: The Island", "Part Two: The Storm"])
        XCTAssertEqual(book.toc[0].href, "OEBPS/text/chapter1.xhtml")
        XCTAssertEqual(book.toc[0].children.map(\.title), ["1. Arrival", "2. The Logbook"])
        XCTAssertEqual(book.toc[0].children[0].href, "OEBPS/text/chapter1.xhtml#top")
        XCTAssertNil(book.toc[1].href, "a <span> heading links nowhere")
        XCTAssertEqual(book.toc[1].children.map(\.href), ["OEBPS/text/chapter3.xhtml"])
    }

    func testReadsTheEPUB2Fixture() throws {
        let book = try EPUBBook.read(at: fixture("book2.epub"))
        XCTAssertEqual(book.version, "2.0")
        XCTAssertEqual(book.title, "Notes from a Small Harbor")
        XCTAssertEqual(book.creators, [EPUBBook.Creator(name: "June Okafor", role: "aut"),
                                       EPUBBook.Creator(name: "Lena Brandt", role: "trl")])
        XCTAssertEqual(book.languages, ["en-GB"])
        XCTAssertEqual(book.date, "2010-06-01", "the publication date wins over the creation date")
        XCTAssertEqual(book.isbn, "0-306-40615-2")
        XCTAssertEqual(book.spineCount, 2)
        XCTAssertNotNil(book.cover, "<meta name=\"cover\"> names the cover's manifest item")

        XCTAssertEqual(book.tocSource, .ncx)
        XCTAssertEqual(book.toc.map(\.title), ["Low Tide", "High Water"])
        XCTAssertEqual(book.toc[0].children, [EPUBBook.TOCEntry(title: "Mooring Lines", href: "OEBPS/essay1.xhtml#part2")])
        XCTAssertEqual(book.toc[1].href, "OEBPS/essay2.xhtml")
    }

    func testReadsADirectoryEPUB() throws {
        let folder = try EPUBBook.read(at: fixture("Book.epub"))
        let zipped = try EPUBBook.read(at: fixture("book3.epub"))
        XCTAssertEqual(folder, zipped)
    }

    // MARK: - Built books

    func testMissingCoverStaysEmpty() throws {
        let url = try epub([
            ("META-INF/container.xml", container),
            ("content.opf", package(manifest: #"<item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>"#,
                                    spine: #"<itemref idref="c1"/>"#)),
        ])
        let book = try EPUBBook.read(at: url)
        XCTAssertEqual(book.title, "Plain")
        XCTAssertNil(book.cover)
        XCTAssertEqual(book.spineCount, 1)
        XCTAssertTrue(book.toc.isEmpty)
        XCTAssertNil(book.tocSource)
        XCTAssertTrue(book.creators.isEmpty)
        XCTAssertNil(book.description)
    }

    func testCoverListedButAbsentIsLeftOut() throws {
        let url = try epub([
            ("META-INF/container.xml", container),
            ("content.opf", package(manifest: #"<item id="i" href="gone.jpg" media-type="image/jpeg" properties="cover-image"/>"#)),
        ])
        XCTAssertNil(try EPUBBook.read(at: url).cover)
    }

    func testFallsBackToAnImageNamedCover() throws {
        let url = try epub([
            ("META-INF/container.xml", container),
            ("content.opf", package(manifest: """
                <item id="a" href="images/map.jpg" media-type="image/jpeg"/>
                <item id="b" href="images/Cover.jpg" media-type="image/jpeg"/>
                """)),
            ("images/map.jpg", "map"),
            ("images/Cover.jpg", "cover"),
        ])
        XCTAssertEqual(try EPUBBook.read(at: url).cover, Data("cover".utf8))
    }

    func testBrokenContainerThrows() throws {
        let url = try epub([("META-INF/container.xml", "<container><rootfiles><rootfile")])
        XCTAssertThrowsError(try EPUBBook.read(at: url)) { error in
            guard case .malformed = error as? EPUBError else { return XCTFail("\(error)") }
        }
    }

    func testContainerWithoutRootfileThrows() throws {
        let url = try epub([("META-INF/container.xml", "<container><rootfiles/></container>")])
        XCTAssertThrowsError(try EPUBBook.read(at: url))
    }

    func testMissingContainerThrows() throws {
        let url = try epub([("content.opf", package())])
        XCTAssertThrowsError(try EPUBBook.read(at: url)) { error in
            XCTAssertEqual(error as? EPUBError, .missing("META-INF/container.xml"))
        }
    }

    func testMissingPackageThrows() throws {
        let url = try epub([("META-INF/container.xml", container)])
        XCTAssertThrowsError(try EPUBBook.read(at: url)) { error in
            XCTAssertEqual(error as? EPUBError, .missing("content.opf"))
        }
    }

    func testPackageThatIsntOPFThrows() throws {
        let url = try epub([("META-INF/container.xml", container), ("content.opf", "<html><body/></html>")])
        XCTAssertThrowsError(try EPUBBook.read(at: url))
    }

    func testNotAZipThrows() throws {
        let url = try write("fake.epub", "just text")
        XCTAssertThrowsError(try EPUBBook.read(at: url))
    }

    func testEncryptionMarksTheBookProtected() throws {
        let encryption = """
            <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
              <enc:EncryptedData><enc:EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/></enc:EncryptedData>
            </encryption>
            """
        let url = try epub([
            ("META-INF/container.xml", container),
            ("META-INF/encryption.xml", encryption),
            ("content.opf", package()),
        ])
        let book = try EPUBBook.read(at: url)
        XCTAssertEqual(book.protection, "DRM")
        XCTAssertEqual(book.title, "Plain", "metadata is still read")
    }

    func testFontObfuscationAloneIsntDRM() throws {
        let encryption = """
            <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
              <enc:EncryptedData><enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/></enc:EncryptedData>
            </encryption>
            """
        let url = try epub([
            ("META-INF/container.xml", container),
            ("META-INF/encryption.xml", encryption),
            ("content.opf", package()),
        ])
        XCTAssertNil(try EPUBBook.read(at: url).protection)
    }

    func testAdobeRightsFile() throws {
        let url = try epub([
            ("META-INF/container.xml", container),
            ("META-INF/rights.xml", #"<adept:rights xmlns:adept="http://ns.adobe.com/adept"/>"#),
            ("content.opf", package()),
        ])
        XCTAssertEqual(try EPUBBook.read(at: url).protection, "Adobe DRM")
    }

    func testTableOfContentsIsCapped() throws {
        let points = (0..<(EPUBBook.maxTOCEntries + 20)).map {
            #"<navPoint><navLabel><text>Chapter \#($0)</text></navLabel><content src="c.xhtml"/></navPoint>"#
        }.joined()
        let url = try epub([
            ("META-INF/container.xml", container),
            ("content.opf", package(manifest: #"<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>"#,
                                    version: "2.0")),
            ("toc.ncx", #"<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/"><navMap>\#(points)</navMap></ncx>"#),
        ])
        let book = try EPUBBook.read(at: url)
        XCTAssertEqual(book.toc.count, EPUBBook.maxTOCEntries)
        XCTAssertTrue(book.tocTruncated)
    }

    func testNavDocumentWithHTMLEntities() throws {
        let nav = """
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body>
            <nav epub:type="toc"><ol><li><a href="../text/a.xhtml">Before&nbsp;&mdash;&nbsp;After</a></li></ol></nav>
            </body></html>
            """
        let url = try epub([
            ("META-INF/container.xml", container),
            ("content.opf", package(manifest: #"<item id="n" href="nav/nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>"#)),
            ("nav/nav.xhtml", nav),
        ])
        let book = try EPUBBook.read(at: url)
        // Titles collapse every kind of space, non-breaking ones included.
        XCTAssertEqual(book.toc, [EPUBBook.TOCEntry(title: "Before — After", href: "text/a.xhtml")])
    }

    func testLongDescriptionIsCut() throws {
        let words = String(repeating: "harbor ", count: 1_000)
        let url = try epub([
            ("META-INF/container.xml", container),
            ("content.opf", package(metadata: "<dc:description>\(words)</dc:description>")),
        ])
        let description = try XCTUnwrap(EPUBBook.read(at: url).description)
        XCTAssertLessThanOrEqual(description.count, EPUBBook.maxDescriptionLength + 1)
        XCTAssertTrue(description.hasSuffix("harbor…"))
    }

    // MARK: - Helpers

    func testResolvesHrefsAgainstThePackage() {
        XCTAssertEqual(EPUBBook.resolve("text/a.xhtml", from: "OEBPS/"), "OEBPS/text/a.xhtml")
        XCTAssertEqual(EPUBBook.resolve("../images/c%20d.png", from: "OEBPS/text/"), "OEBPS/images/c d.png")
        XCTAssertEqual(EPUBBook.resolve("./a.xhtml#x", from: ""), "a.xhtml")
        XCTAssertNil(EPUBBook.resolve("../../a.xhtml", from: "OEBPS/"))
        XCTAssertNil(EPUBBook.resolve("https://example.com/a", from: "OEBPS/"))
        XCTAssertEqual(EPUBBook.resolveKeepingFragment("a.xhtml#ch2", from: "OEBPS/"), "OEBPS/a.xhtml#ch2")
    }

    func testStripsHTMLFromDescriptions() {
        XCTAssertEqual(EPUBBook.plainText(fromHTML: "<div><p>One&#8217;s</p>\n<p>Two <b>bold</b></p></div>"),
                       "One’s\n\nTwo bold")
        XCTAssertNil(EPUBBook.plainText(fromHTML: "<p> </p>"))
    }

    func testRecognizesISBNs() {
        XCTAssertTrue(EPUBBook.isValidISBN("978-0-306-40615-7"))
        XCTAssertTrue(EPUBBook.isValidISBN("080442957X"))
        XCTAssertFalse(EPUBBook.isValidISBN("9780306406158"))
        XCTAssertFalse(EPUBBook.isValidISBN("urn:uuid:1234"))
    }
}
