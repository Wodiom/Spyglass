import XCTest
@testable import SpyglassKit

final class WeblocParserTests: XCTestCase {

    /// Builds a real binary plist, which is what Finder and the Drive clients
    /// actually write, rather than hand-rolled XML.
    private func webloc(url: String) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: ["URL": url], format: .binary, options: 0)
    }

    func testReadsURLFromBinaryPlist() throws {
        let data = try webloc(url: "https://docs.google.com/document/d/abc123/edit")
        XCTAssertEqual(
            WeblocParser.url(from: data)?.absoluteString,
            "https://docs.google.com/document/d/abc123/edit")
    }

    func testReadsURLFromXMLPlist() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>URL</key><string>https://example.com/page</string>
        </dict></plist>
        """
        XCTAssertEqual(
            WeblocParser.url(from: Data(xml.utf8))?.absoluteString,
            "https://example.com/page")
    }

    func testEmptyURLIsRejected() throws {
        XCTAssertNil(WeblocParser.url(from: try webloc(url: "")))
    }

    func testNonPlistDataIsRejected() {
        XCTAssertNil(WeblocParser.url(from: Data("not a plist".utf8)))
    }

    func testPlistWithoutURLKeyIsRejected() throws {
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["Title": "no url here"], format: .binary, options: 0)
        XCTAssertNil(WeblocParser.url(from: data))
    }

    // MARK: - .url (Windows Internet Shortcut)

    func testReadsURLFromInternetShortcutWithCRLFAndExtraKeys() {
        let ini = "[{000214A0-0000-0000-C000-000000000046}]\r\nProp3=19,11\r\n"
            + "[InternetShortcut]\r\nIDList=\r\nURL=https://example.com/page?q=1\r\n"
            + "IconIndex=0\r\nHotKey=0\r\n"
        XCTAssertEqual(
            WeblocParser.url(fromInternetShortcut: Data(ini.utf8))?.absoluteString,
            "https://example.com/page?q=1")
    }

    func testInternetShortcutKeysAreCaseInsensitiveAndTrimmed() {
        let ini = "[internetshortcut]\n  url = https://example.com/  \n"
        XCTAssertEqual(
            WeblocParser.url(fromInternetShortcut: Data(ini.utf8))?.absoluteString,
            "https://example.com/")
    }

    func testReadsUTF8InternetShortcutWithBOM() {
        let data = Data([0xEF, 0xBB, 0xBF]) + Data("[InternetShortcut]\r\nURL=https://example.com/\r\n".utf8)
        XCTAssertEqual(
            WeblocParser.url(fromInternetShortcut: data)?.absoluteString,
            "https://example.com/")
    }

    func testReadsUTF16InternetShortcut() {
        let text = "[InternetShortcut]\r\nURL=https://docs.google.com/document/d/u16/edit\r\n"
        let withBOM = text.data(using: .utf16)!   // Foundation prepends a BOM
        let littleEndianNoBOM = text.data(using: .utf16LittleEndian)!
        for data in [withBOM, littleEndianNoBOM] {
            XCTAssertEqual(
                WeblocParser.url(fromInternetShortcut: data)?.absoluteString,
                "https://docs.google.com/document/d/u16/edit")
        }
    }

    func testInternetShortcutWithoutURLIsRejected() {
        let ini = "[InternetShortcut]\r\nIconIndex=0\r\n"
        XCTAssertNil(WeblocParser.url(fromInternetShortcut: Data(ini.utf8)))
    }

    func testInternetShortcutWithEmptyURLIsRejected() {
        let ini = "[InternetShortcut]\r\nURL=\r\n"
        XCTAssertNil(WeblocParser.url(fromInternetShortcut: Data(ini.utf8)))
    }

    /// A URL key in another section is not the shortcut's destination.
    func testURLOutsideInternetShortcutSectionIsIgnored() {
        let ini = "[Other]\r\nURL=https://example.com/\r\n[InternetShortcut]\r\nIconIndex=0\r\n"
        XCTAssertNil(WeblocParser.url(fromInternetShortcut: Data(ini.utf8)))
    }

    // MARK: - Dispatch by extension

    func testExtensionPicksTheFormat() throws {
        let ini = Data("[InternetShortcut]\r\nURL=https://example.com/\r\n".utf8)
        XCTAssertEqual(WeblocParser.url(from: ini, fileExtension: "URL")?.absoluteString, "https://example.com/")
        XCTAssertNil(WeblocParser.url(from: ini, fileExtension: "webloc"))

        let plist = try webloc(url: "file:///Users/me/Notes.txt")
        for ext in ["webloc", "inetloc", "fileloc"] {
            XCTAssertEqual(
                WeblocParser.url(from: plist, fileExtension: ext)?.absoluteString,
                "file:///Users/me/Notes.txt")
        }
        XCTAssertNil(WeblocParser.url(from: plist, fileExtension: "url"))
    }
}
