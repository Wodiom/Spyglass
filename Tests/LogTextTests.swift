import XCTest
@testable import SpyglassKit

final class LogTextTests: XCTestCase {

    private func substring(_ log: LogText, _ range: NSRange?) -> String? {
        range.map { (log.text as NSString).substring(with: $0) }
    }

    func testStackTraceBelongsToTheEntryAbove() {
        let log = LogText("""
        2026-11-30 18:07:01,123 ERROR app - failed
        java.lang.IllegalStateException: closed
        \tat app.Queue.take(Queue.java:88)
        Caused by: java.io.IOException: broken pipe
        2026-11-30 18:07:02,000 INFO app - retrying

        """)
        XCTAssertEqual(log.entries.count, 2)
        XCTAssertEqual(log.entries[0].level, .error)
        XCTAssertEqual(substring(log, log.entries[0].range), """
        2026-11-30 18:07:01,123 ERROR app - failed
        java.lang.IllegalStateException: closed
        \tat app.Queue.take(Queue.java:88)
        Caused by: java.io.IOException: broken pipe

        """)
        XCTAssertEqual(log.entries[1].level, .info)
        XCTAssertEqual(log.counts[.error], 1)
        XCTAssertEqual(log.counts[.info], 1)
    }

    func testWithoutTimestampsEveryUnindentedLineIsAnEntry() {
        let log = LogText("first\nsecond\n  indented\nthird")
        XCTAssertEqual(log.entries.count, 3)
        XCTAssertEqual(substring(log, log.entries[1].range), "second\n  indented\n")
        XCTAssertEqual(substring(log, log.entries[2].range), "third")
    }

    func testTimestampFormats() {
        let lines = [
            ("2026-11-30T18:07:01.337+01:00 x", "2026-11-30T18:07:01.337+01:00 "),
            ("2026-11-30 18:07:01,123 x", "2026-11-30 18:07:01,123 "),
            ("2026/11/30 18:07:01 x", "2026/11/30 18:07:01 "),
            ("Nov 30 18:07:01 host sshd: x", "Nov 30 18:07:01 "),
            ("Nov  3 08:00:00 host x", "Nov  3 08:00:00 "),
            ("Sun Nov 30 18:07:01 2026 x", "Sun Nov 30 18:07:01 2026 "),
            ("[30/Nov/2026:18:07:01 +0000] x", "[30/Nov/2026:18:07:01 +0000] "),
            ("[2026-11-30 18:07:05] local.ERROR: x", "[2026-11-30 18:07:05] "),
            ("1764526029.412 x", "1764526029.412 "),
            ("1764526029412 x", "1764526029412 "),
            ("[   12.345678] usb 1-1: x", "[   12.345678] "),
            ("18:07:01.250 [main] x", "18:07:01.250 "),
            ("11-30 18:07:01.123  1234  5678 W Tag: x", "11-30 18:07:01.123  "),
        ]
        for (line, expected) in lines {
            let log = LogText(line)
            XCTAssertEqual(substring(log, log.entries.first?.timestamp), expected, line)
        }
    }

    func testThingsThatArentTimestamps() {
        for line in ["12345 apples", "2026-11-30 is a date", "[main] started", "12:30:00abc", "18:07"] {
            XCTAssertNil(LogText(line).entries.first?.timestamp, line)
        }
    }

    func testAccessLogTimestampIsFoundAfterTheClient() {
        let log = LogText(#"127.0.0.1 - - [30/Nov/2026:18:07:06 +0000] "GET / HTTP/1.1" 200 2"#)
        XCTAssertEqual(substring(log, log.entries[0].timestamp), "[30/Nov/2026:18:07:06 +0000] ")
    }

    func testLevels() {
        let cases: [(String, LogText.Level?)] = [
            ("2026-11-30 18:07:01 ERROR boom", .error),
            ("2026-11-30 18:07:01 [warn] slow", .warning),
            ("2026-11-30 18:07:01 <info> ok", .info),
            ("WARNING:root:disk almost full", .warning),
            ("error: linker command failed", .error),
            ("I, [2026-11-30T18:07:01.000 #1]  INFO -- : ok", .info),
            ("2026-11-30 18:07:01 FATAL out of memory", .error),
            ("2026-11-30 18:07:01 CRITICAL db down", .error),
            ("2026-11-30 18:07:01 NOTICE rotated", .info),
            ("2026-11-30 18:07:01 TRACE tick", .trace),
            (#"{"time":"2026-11-30T18:07:07Z","level":"warn","msg":"slow"}"#, .warning),
            (#"{"level":50,"msg":"failed"}"#, .error),
            ("time=2026-11-30T18:07:07Z level=debug msg=hi", .debug),
            ("<27>Nov 30 18:07:04 host kernel: I/O error", .error),
            ("<14>Nov 30 18:07:04 host app: started", .info),
            ("11-30 18:07:01.123  1234  5678 E Tag: crash", .error),
            // Lowercase words in a message aren't levels.
            ("2026-11-30 18:07:01 the error was handled", nil),
            ("2026-11-30 18:07:01 retrying after an info request", nil),
            // Far into the message: part of the message, not the level.
            ("2026-11-30 18:07:01 one two three four five six seven eight nine ERROR", nil),
            ("E1130 18:07:01.123456 glog line", nil),
        ]
        for (line, expected) in cases {
            XCTAssertEqual(LogText(line).entries.first?.level, expected, line)
        }
    }

    func testLevelRangeCoversTheWord() {
        let log = LogText("2026-11-30 18:07:01 [main] WARN  cache cold")
        XCTAssertEqual(substring(log, log.entries[0].levelRange), "WARN")
    }

    func testRangesAreUTF16WithMultibyteText() {
        let log = LogText("2026-11-30 18:07:01 INFO café ☕️ 😀\n2026-11-30 18:07:02 ERROR naïve\n")
        XCTAssertEqual(log.entries.count, 2)
        XCTAssertEqual(substring(log, log.entries[1].range), "2026-11-30 18:07:02 ERROR naïve\n")
        XCTAssertEqual(substring(log, log.entries[1].levelRange), "ERROR")
        let total = log.entries.reduce(0) { $0 + $1.range.length }
        XCTAssertEqual(total, (log.text as NSString).length)
    }

    func testReadKeepsTheEndOfALargeFileFromAWholeLine() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tail-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }
        let lines = (1...200).map { String(format: "2026-11-30 18:07:01 INFO line %03d", $0) }
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        let log = try LogText.read(at: url, limit: 1_000)
        XCTAssertGreaterThan(log.omittedBytes, 0)
        XCTAssertTrue(log.text.hasPrefix("2026-11-30"), "starts mid-line: \(log.text.prefix(40))")
        XCTAssertTrue(log.text.hasSuffix("line 200\n"))
        XCTAssertEqual(log.omittedBytes + log.text.utf8.count, log.fileSize)
    }

    func testReadStripsColorCodesAndCarriageReturns() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("color-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("\u{1B}[31mERROR\u{1B}[0m broke\r\nINFO fine\r\n".utf8).write(to: url)
        let log = try LogText.read(at: url)
        XCTAssertEqual(log.text, "ERROR broke\nINFO fine\n")
        XCTAssertEqual(log.entries.map(\.level), [.error, .info])
    }

    func testBinaryFileIsRejected() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bin-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data([0x00, 0x01, 0x02, 0x00]).write(to: url)
        XCTAssertThrowsError(try LogText.read(at: url))
    }
}
