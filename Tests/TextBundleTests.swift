import XCTest
@testable import SpyglassKit

final class TextBundleTests: XCTestCase {
    private var bundle: URL!

    override func setUpWithError() throws {
        bundle = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("TextBundleTests-\(UUID().uuidString).textbundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("assets"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: bundle)
    }

    private func write(_ name: String, _ contents: String = "") throws {
        try Data(contents.utf8).write(to: bundle.appendingPathComponent(name))
    }

    func testFindsTheTextFile() throws {
        try write("text.markdown", "# Hello\n\n![](assets/image.png)\n")
        try write("info.json", #"{"version": 2, "type": "net.daringfireball.markdown"}"#)
        try write("assets/image.png")
        XCTAssertEqual(TextBundle.textFile(in: bundle)?.lastPathComponent, "text.markdown")
    }

    func testWorksWithoutInfoJSON() throws {
        try write("text.md", "# Hello\n")
        XCTAssertEqual(TextBundle.textFile(in: bundle)?.lastPathComponent, "text.md")
    }

    func testNoTextFile() throws {
        try write("info.json", #"{"version": 2}"#)
        XCTAssertNil(TextBundle.textFile(in: bundle))
        // A folder named like the text file isn't one.
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("text.md"), withIntermediateDirectories: true)
        XCTAssertNil(TextBundle.textFile(in: bundle))
    }

    func testDeclaredTypeComesFromInfoJSON() throws {
        try write("info.json", #"{"version": 2, "type": "public.plain-text", "transient": true}"#)
        XCTAssertEqual(TextBundle.declaredType(in: bundle.appendingPathComponent("info.json")), "public.plain-text")
        try write("info.json", #"{"version": 1}"#)
        XCTAssertNil(TextBundle.declaredType(in: bundle.appendingPathComponent("info.json")))
        try write("info.json", "not JSON")
        XCTAssertNil(TextBundle.declaredType(in: bundle.appendingPathComponent("info.json")))
        XCTAssertNil(TextBundle.declaredType(in: bundle.appendingPathComponent("missing.json")))
    }

    func testPicksTheFileTheTypeNames() {
        let names = ["text.md", "text.txt", "info.json"]
        XCTAssertEqual(TextBundle.textFileName(among: names, type: "public.plain-text"), "text.txt")
        // Markdown is the default, and wins when the type names neither.
        XCTAssertEqual(TextBundle.textFileName(among: names, type: nil), "text.md")
        XCTAssertEqual(TextBundle.textFileName(among: names, type: "com.example.unknown"), "text.md")
    }

    func testAnyTextExtensionWorks() {
        XCTAssertEqual(TextBundle.textFileName(among: ["text.fountain", "info.json"], type: nil), "text.fountain")
        XCTAssertEqual(TextBundle.textFileName(among: ["TEXT.MD"], type: nil), "TEXT.MD")
        XCTAssertNil(TextBundle.textFileName(among: ["text.", "textual.md", "info.json", "assets"], type: nil))
    }
}
