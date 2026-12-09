import XCTest
@testable import SpyglassKit

final class ComicBookTests: ArchiveTestCase {

    private let folder = "Lantern Keeper 001/"
    private var expectedPages: [String] { (1...8).map { "\(folder)page\($0).jpg" } }

    private func readAll(_ comic: StreamedComic) throws {
        try comic.advance(until: ProcessInfo.processInfo.systemUptime + 30)
    }

    // MARK: - Pages and order

    func testPagesSortLikeFinderAndSkipJunk() {
        let paths = ["p10.jpg", "p2.jpg", "P1.png", "__MACOSX/._p1.jpg", ".hidden.jpg", "notes.txt",
                     "ch10/p1.jpg", "ch2/p1.jpg", "ComicInfo.xml", "art/.thumbs/p0.jpg", "p3.WEBP"]
        XCTAssertEqual(ComicBook.sortedPages(paths),
                       ["ch2/p1.jpg", "ch10/p1.jpg", "P1.png", "p2.jpg", "p3.WEBP", "p10.jpg"])
    }

    func testNumbersCompareByValueAndOrderIsStrict() {
        XCTAssertTrue(ComicBook.readsBefore("a/p001.jpg", "a/p2.jpg"))
        XCTAssertTrue(ComicBook.readsBefore("a/p9.jpg", "b/p1.jpg"))
        XCTAssertFalse(ComicBook.readsBefore("a/p2.jpg", "a/p2.jpg"))
    }

    // MARK: - ComicInfo

    func testParsesComicInfo() throws {
        let xml = """
            <?xml version="1.0" encoding="utf-8"?>
            <ComicInfo xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
              <Series>Night Shift</Series><Number>12.5</Number><Title> Overtime </Title>
              <Writer>A. Writer</Writer><Penciller>B. Artist</Penciller>
              <Year>2019</Year><PageCount>24</PageCount><Summary>Things happen.</Summary>
            </ComicInfo>
            """
        XCTAssertEqual(ComicInfo.parse(Data(xml.utf8)),
                       ComicInfo(series: "Night Shift", number: "12.5", title: "Overtime", writer: "A. Writer",
                                 penciller: "B. Artist", year: 2019, pageCount: 24, summary: "Things happen."))
    }

    func testComicInfoTreatsZeroAsUnknownAndRejectsOtherDocuments() {
        let zeros = "<ComicInfo><Title>Only</Title><Year>0</Year><PageCount>-1</PageCount></ComicInfo>"
        XCTAssertEqual(ComicInfo.parse(Data(zeros.utf8)), ComicInfo(title: "Only"))
        XCTAssertNil(ComicInfo.parse(Data("<ComicInfo><Year>0</Year></ComicInfo>".utf8)))
        XCTAssertNil(ComicInfo.parse(Data("<package><Title>x</Title></package>".utf8)))
        XCTAssertNil(ComicInfo.parse(Data("<ComicInfo><Title>".utf8)))
    }

    // MARK: - Fixtures

    func testZipComicListsPagesInReadingOrderWithItsInfo() throws {
        let comic = try ZipComic(url: fixture("lantern.cbz"))
        XCTAssertEqual(comic.pages, expectedPages)
        XCTAssertEqual(comic.info?.series, "The Lantern Keeper")
        XCTAssertEqual(comic.info?.number, "1")
        XCTAssertEqual(comic.info?.title, "Keeping the Light")
        XCTAssertEqual(comic.info?.writer, "Mara Ellison")
        XCTAssertEqual(comic.info?.penciller, "Tomas Varga")
        XCTAssertEqual(comic.info?.year, 2026)
        XCTAssertEqual(comic.info?.pageCount, 8)
        XCTAssertTrue(comic.isComplete)
    }

    func testStreamedComicsMatchTheZip() throws {
        let zip = try ZipComic(url: fixture("lantern.cbz"))
        for name in ["lantern.cbr", "lantern.cb7", "lantern.cbt"] {
            let comic = try StreamedComic(url: fixture(name))
            try readAll(comic)
            XCTAssertTrue(comic.isComplete, name)
            XCTAssertNil(comic.stopReason, name)
            XCTAssertEqual(comic.pages, expectedPages, name)
            XCTAssertEqual(comic.info, zip.info, name)
            XCTAssertEqual(try comic.pageData(expectedPages[4]), try zip.pageData(expectedPages[4]), name)
        }
    }

    func testCoverIsTheFirstPageInReadingOrderNotInTheArchive() throws {
        // Every fixture stores page 3 before page 1.
        let page1 = try ZipComic(url: fixture("lantern.cbz")).pageData(expectedPages[0])
        let formats: [(String, ArchiveFormat)] = [("lantern.cbz", .zip), ("lantern.cbr", .rar),
                                                  ("lantern.cb7", .sevenZip), ("lantern.cbt", .tar)]
        for (name, format) in formats {
            XCTAssertEqual(try ComicBook.coverImageData(at: fixture(name), format: format), page1, name)
        }
    }

    func testArchiveWithoutPagesHasNoCover() throws {
        let source = dir.appendingPathComponent("text", isDirectory: true)
        try write("text/readme.txt", "no pictures here")
        let tar = dir.appendingPathComponent("words.cbt")
        try run("/usr/bin/bsdtar", ["--format", "ustar", "-cf", tar.path, "readme.txt"], in: source)
        XCTAssertNil(try ComicBook.coverImageData(at: tar, format: .tar))
        let comic = try StreamedComic(url: tar)
        try readAll(comic)
        XCTAssertTrue(comic.isComplete)
        XCTAssertEqual(comic.pages, [])
    }

    func testMemberStreamStopsAtItsByteLimit() throws {
        let stream = try LibArchiveReader.MemberStream(url: fixture("lantern.cbt"), maxDuration: 10, maxTotalBytes: 20_000)
        var read: [String] = []
        XCTAssertThrowsError(try {
            while let member = try stream.next(maxSize: 1 << 20, wants: ComicBook.isPage) {
                if member.data != nil { read.append(member.path) }
            }
        }()) { error in
            guard case ArchiveError.tooLarge = error else { return XCTFail("\(error)") }
        }
        // Each page is over 10 KB, so the limit stops the walk after two.
        XCTAssertEqual(read.count, 2)
    }
}
