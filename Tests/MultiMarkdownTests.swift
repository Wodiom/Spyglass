import XCTest
@testable import SpyglassKit

final class MultiMarkdownTests: XCTestCase {

    func testMetadataEndsAtTheFirstBlankLine() throws {
        let text = "Title:    Notes  \nAuthor:   Me  \nComment:  Spans\n          two lines\n\n# Notes\n\nBody.\n"
        let split = try XCTUnwrap(MultiMarkdown.splitMetadata(text))
        XCTAssertEqual(split.metadata, "Title:    Notes  \nAuthor:   Me  \nComment:  Spans\n          two lines\n")
        XCTAssertEqual(String(split.body), "# Notes\n\nBody.\n")
    }

    func testKeysMayHaveSpacesHyphensAndUnderscores() throws {
        let split = try XCTUnwrap(MultiMarkdown.splitMetadata("Base Header Level: 2\nlatex_mode-x: memoir\n\nText\n"))
        XCTAssertEqual(split.metadata, "Base Header Level: 2\nlatex_mode-x: memoir\n")
        XCTAssertEqual(String(split.body), "Text\n")
    }

    func testFencedMetadata() throws {
        let dashes = try XCTUnwrap(MultiMarkdown.splitMetadata("---\nBase Header Level: 2\nTitle: Notes\n---\n# Notes\n"))
        XCTAssertEqual(dashes.metadata, "Base Header Level: 2\nTitle: Notes\n")
        XCTAssertEqual(String(dashes.body), "# Notes\n")

        let dots = try XCTUnwrap(MultiMarkdown.splitMetadata("---\nTitle: Notes\n...\nText\n"))
        XCTAssertEqual(dots.metadata, "Title: Notes\n")
        XCTAssertEqual(String(dots.body), "Text\n")

        // An opening fence needs a closing one.
        XCTAssertNil(MultiMarkdown.splitMetadata("---\nTitle: Notes\n\nText\n"))
        XCTAssertNil(MultiMarkdown.splitMetadata("---\nTitle: Notes\n"))
    }

    func testMetadataWithNothingAfterIt() throws {
        let split = try XCTUnwrap(MultiMarkdown.splitMetadata("Title: Notes\nDate: Today"))
        XCTAssertEqual(split.metadata, "Title: Notes\nDate: Today\n")
        XCTAssertEqual(String(split.body), "")
    }

    func testWindowsLineBreaksAndByteOrderMark() throws {
        let split = try XCTUnwrap(MultiMarkdown.splitMetadata("\u{FEFF}Title: Notes\r\nAuthor: Me\r\n\r\nText\r\n"))
        XCTAssertEqual(split.metadata, "Title: Notes\nAuthor: Me\n")
        XCTAssertEqual(String(split.body), "Text\r\n")
    }

    func testDocumentsWithoutMetadata() {
        XCTAssertNil(MultiMarkdown.splitMetadata(""))
        XCTAssertNil(MultiMarkdown.splitMetadata("# Notes\n\nTitle: not metadata\n"))
        XCTAssertNil(MultiMarkdown.splitMetadata("\nTitle: Notes\n"))
        XCTAssertNil(MultiMarkdown.splitMetadata(" Title: indented\n"))
        XCTAssertNil(MultiMarkdown.splitMetadata("Just a paragraph.\n"))
        XCTAssertNil(MultiMarkdown.splitMetadata("- item: one\n"))
        XCTAssertNil(MultiMarkdown.splitMetadata("Café: not ASCII\n"))
        XCTAssertNil(MultiMarkdown.splitMetadata("---\n\nText\n"))
    }

    func testOversizedBlocksAreNotMetadata() {
        let long = "Title: Notes\n" + String(repeating: "  more of the value\n", count: MultiMarkdown.metadataLimit / 20 + 1)
        XCTAssertNil(MultiMarkdown.splitMetadata(long + "\nText\n"))
    }
}
