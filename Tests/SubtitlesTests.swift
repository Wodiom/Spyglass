import XCTest
@testable import SpyglassKit

final class SubtitlesTests: XCTestCase {

    // MARK: SRT

    func testSRTBasicsWithCRLFAndMissingIndex() throws {
        let text = "1\r\n00:00:01,000 --> 00:00:04,500\r\nHello\r\nworld\r\n\r\n"
            + "00:00:05.250 --> 00:00:06.000\r\n<i>Second</i> <font color=\"red\">cue</font>\r\n"
        let doc = try SubtitleDocument.parse(text, format: .srt)
        XCTAssertEqual(doc.cues.count, 2)
        XCTAssertEqual(doc.cues[0].start, 1)
        XCTAssertEqual(doc.cues[0].end, 4.5)
        XCTAssertEqual(doc.cues[0].text, "Hello\nworld")
        XCTAssertFalse(doc.cues[0].isItalic)
        XCTAssertEqual(doc.cues[1].start, 5.25)
        XCTAssertEqual(doc.cues[1].text, "Second cue")
        XCTAssertTrue(doc.cues[1].isItalic)
    }

    func testSRTHoursAndOverlap() throws {
        let text = """
        1
        01:02:03,004 --> 01:02:05,000
        A

        2
        01:02:04,000 --> 01:02:06,000
        B

        3
        01:02:07,000 --> 01:02:08,000
        C
        """
        let doc = try SubtitleDocument.parse(text, format: .srt)
        XCTAssertEqual(doc.cues[0].start, 3723.004, accuracy: 0.0001)
        XCTAssertEqual(doc.overlappingIndexes, [0, 1])
        XCTAssertEqual(doc.totalDuration, 3728)
    }

    func testEmptyFileThrows() {
        XCTAssertThrowsError(try SubtitleDocument.parse("just some text", format: .srt))
    }

    // MARK: Encoding

    func testDecodeBOMsAndWindows1252() {
        let utf8 = Data([0xEF, 0xBB, 0xBF]) + Data("café".utf8)
        XCTAssertEqual(SubtitleDocument.decode(utf8), "café")
        let utf16 = Data([0xFF, 0xFE]) + "naïve".data(using: .utf16LittleEndian)!
        XCTAssertEqual(SubtitleDocument.decode(utf16), "naïve")
        // 0xE9 alone is invalid UTF-8; in Windows-1252 it's é. 0x93/0x94 are curly quotes.
        XCTAssertEqual(SubtitleDocument.decode(Data([0x93, 0x63, 0x61, 0x66, 0xE9, 0x94])), "\u{201C}café\u{201D}")
    }

    // MARK: WebVTT

    func testVTTSkipsBlocksAndReadsShortTimesAndVoices() throws {
        let text = """
        WEBVTT - Example

        NOTE this is a comment
        spanning two lines

        STYLE
        ::cue { color: yellow }

        REGION
        id:fred width:40%

        intro
        00:01.000 --> 00:04.000 align:start line:0%
        <v Roger Bingham>We are in New York City</v>

        00:00:05.000 --> 00:00:07.000
        <c.loud>Plain</c> &amp; <i>slanted</i>
        """
        let doc = try SubtitleDocument.parse(text, format: .webvtt)
        XCTAssertEqual(doc.cues.count, 2)
        XCTAssertEqual(doc.cues[0].start, 1)
        XCTAssertEqual(doc.cues[0].end, 4)
        XCTAssertEqual(doc.cues[0].speaker, "Roger Bingham")
        XCTAssertEqual(doc.cues[0].text, "We are in New York City")
        XCTAssertEqual(doc.cues[1].text, "Plain & slanted")
        XCTAssertTrue(doc.cues[1].isItalic)
        XCTAssertEqual(doc.speakers, ["Roger Bingham"])
    }

    func testVTTRequiresHeader() {
        XCTAssertThrowsError(try SubtitleDocument.parse("00:01.000 --> 00:02.000\nHi", format: .webvtt))
    }

    // MARK: ASS

    func testASSFormatOrderCommasOverridesAndItalics() throws {
        let text = """
        [Script Info]
        Title: Test Episode
        ScriptType: v4.00+

        [V4+ Styles]
        Format: Name, Fontname, Fontsize
        Style: Default,Arial,20
        Style: Sign,Arial,16

        [Events]
        Format: Layer, Start, End, Style, Actor, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.50,0:00:03.00,Default,Alice,0,0,0,,Well, hello,\\Nthere
        Comment: 0,0:00:02.00,0:00:03.00,Default,,0,0,0,,ignored
        Dialogue: 0,0:01:00.00,0:01:02.25,Sign,,0,0,0,,{\\an8\\i1}Shop{\\i0}\\hsign
        """
        let doc = try SubtitleDocument.parse(text, format: .ass)
        XCTAssertEqual(doc.title, "Test Episode")
        XCTAssertEqual(doc.styles, ["Default", "Sign"])
        XCTAssertEqual(doc.cues.count, 2)
        XCTAssertEqual(doc.cues[0].start, 1.5)
        XCTAssertEqual(doc.cues[0].text, "Well, hello,\nthere")
        XCTAssertFalse(doc.cues[0].isItalic)
        XCTAssertEqual(doc.cues[0].style, "Default")
        XCTAssertEqual(doc.cues[1].start, 60)
        XCTAssertEqual(doc.cues[1].end, 62.25)
        XCTAssertEqual(doc.cues[1].text, "Shop\u{00A0}sign")
        XCTAssertTrue(doc.cues[1].isItalic)
        XCTAssertEqual(doc.cues[1].style, "Sign")
    }

    func testSSAV4StylesAndReorderedFormat() throws {
        let text = """
        [V4 Styles]
        Format: Name, Fontname
        Style: Main,Tahoma

        [Events]
        Format: Marked, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: Marked=0,0:00:10.00,0:00:12.00,Main,Bob,0000,0000,0000,,Line one
        """
        let doc = try SubtitleDocument.parse(text, format: .ass)
        XCTAssertEqual(doc.styles, ["Main"])
        XCTAssertEqual(doc.cues.first?.start, 10)
        XCTAssertEqual(doc.cues.first?.speaker, "Bob")
        XCTAssertEqual(doc.cues.first?.text, "Line one")
    }
}
