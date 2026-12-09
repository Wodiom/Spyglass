import XCTest
@testable import SpyglassKit

final class HTTPArchiveTests: XCTestCase {

    private func decode(_ json: String, entryLimit: Int = HTTPArchive.entryLimit) throws -> HTTPArchive {
        try HTTPArchive.decode(Data(json.utf8), entryLimit: entryLimit)
    }

    private func entry(started: String = "2026-10-20T09:00:00.000Z", time: String = "100",
                       method: String = "GET", url: String = "https://example.com/",
                       status: String = "200", mimeType: String = "text/html",
                       contentSize: String = "1000", bodySize: String = "400",
                       extraResponse: String = "") -> String {
        """
        {"startedDateTime": "\(started)", "time": \(time),
         "request": {"method": "\(method)", "url": "\(url)", "headers": [], "bodySize": 0},
         "response": {"status": \(status), "statusText": "", "headers": [],
                      "content": {"size": \(contentSize), "mimeType": "\(mimeType)"},
                      "bodySize": \(bodySize)\(extraResponse)},
         "serverIPAddress": "203.0.113.7"}
        """
    }

    private func log(_ entries: [String], extra: String = "") -> String {
        """
        {"log": {"version": "1.2", "creator": {"name": "Firefox", "version": "131.0"}\(extra),
                 "entries": [\(entries.joined(separator: ","))]}}
        """
    }

    func testReadsEntriesAndTotals() throws {
        let archive = try decode(log([
            entry(),
            entry(started: "2026-10-20T09:00:00.250Z", time: "500", method: "POST",
                  url: "https://api.example.com/v1/events", status: "201",
                  mimeType: "application/json; charset=utf-8", contentSize: "27", bodySize: "27"),
        ], extra: #", "pages": [{"id": "page_1"}, {"id": "page_2"}]"#))
        XCTAssertEqual(archive.version, "1.2")
        XCTAssertEqual(archive.creator, "Firefox 131.0")
        XCTAssertNil(archive.browser)
        XCTAssertEqual(archive.pageCount, 2)
        XCTAssertEqual(archive.entryCount, 2)
        XCTAssertFalse(archive.entriesTruncated)
        XCTAssertEqual(archive.totalTransferred, 427)
        XCTAssertEqual(try XCTUnwrap(archive.timeSpan), 750, accuracy: 0.001)

        let post = archive.entries[1]
        XCTAssertEqual(post.method, "POST")
        XCTAssertEqual(post.url, "https://api.example.com/v1/events")
        XCTAssertEqual(post.status, 201)
        XCTAssertEqual(post.mimeType, "application/json")
        XCTAssertEqual(post.contentSize, 27)
        XCTAssertEqual(post.bodySize, 27)
        XCTAssertEqual(post.time, 500)
        XCTAssertEqual(post.serverIPAddress, "203.0.113.7")
    }

    func testTransferSizeWinsOverBodySize() throws {
        let archive = try decode(log([entry(bodySize: "400", extraResponse: #", "_transferSize": 917"#)]))
        XCTAssertEqual(archive.entries[0].transferred, 917)
        XCTAssertEqual(archive.entries[0].size, 917)
        XCTAssertEqual(archive.totalTransferred, 917)
    }

    func testMinusOneMeansUnknown() throws {
        let archive = try decode(log([
            entry(time: "-1", status: "0", contentSize: "-1", bodySize: "-1"),
        ]))
        let blocked = archive.entries[0]
        XCTAssertNil(blocked.time)
        XCTAssertNil(blocked.contentSize)
        XCTAssertNil(blocked.bodySize)
        XCTAssertNil(blocked.size)
        XCTAssertEqual(blocked.status, 0)
        XCTAssertNil(archive.totalTransferred)
        XCTAssertEqual(archive.timeSpan, 0, "a start time with no duration still spans 0 ms")
    }

    func testSizeFallsBackToContentSize() throws {
        let archive = try decode(log([entry(contentSize: "5120", bodySize: "-1")]))
        XCTAssertNil(archive.entries[0].transferred)
        XCTAssertEqual(archive.entries[0].size, 5120)
    }

    func testMissingOptionalFields() throws {
        let archive = try decode(#"{"log": {"entries": [{}, {"request": {"url": "https://a.example/"}}, 7]}}"#)
        XCTAssertEqual(archive.entryCount, 2, "entries that aren't objects are skipped")
        XCTAssertNil(archive.version)
        XCTAssertNil(archive.creator)
        XCTAssertEqual(archive.pageCount, 0)
        XCTAssertNil(archive.timeSpan)
        XCTAssertNil(archive.totalTransferred)
        let empty = archive.entries[0]
        XCTAssertEqual(empty.method, "")
        XCTAssertEqual(empty.url, "")
        XCTAssertNil(empty.status)
        XCTAssertNil(empty.mimeType)
        XCTAssertNil(empty.started)
        XCTAssertNil(empty.serverIPAddress)
        XCTAssertEqual(archive.entries[1].url, "https://a.example/")
    }

    func testWrongTypesAreReadAsUnknown() throws {
        let archive = try decode(#"""
        {"log": {"creator": "curl", "pages": {}, "entries": [
          {"startedDateTime": 12, "time": true, "request": {"method": 1, "url": null},
           "response": {"status": 200.5, "content": {"size": "big", "mimeType": ""}, "bodySize": false}}
        ]}}
        """#)
        let entry = archive.entries[0]
        XCTAssertNil(archive.creator)
        XCTAssertEqual(archive.pageCount, 0)
        XCTAssertNil(entry.startedDateTime)
        XCTAssertNil(entry.time)
        XCTAssertEqual(entry.method, "")
        XCTAssertNil(entry.status)
        XCTAssertNil(entry.contentSize)
        XCTAssertNil(entry.mimeType)
        XCTAssertNil(entry.bodySize)
    }

    func testDatesWithAndWithoutFractionsAndOffsets() throws {
        let archive = try decode(log([
            entry(started: "2026-10-20T11:00:00+02:00", time: "0"),
            entry(started: "2026-10-20T09:00:01.123456Z", time: "1000"),
            entry(started: "not a date", time: "50"),
        ]))
        XCTAssertNotNil(archive.entries[0].started)
        XCTAssertNotNil(archive.entries[1].started)
        XCTAssertNil(archive.entries[2].started)
        XCTAssertEqual(archive.entries[2].startedDateTime, "not a date")
        XCTAssertEqual(try XCTUnwrap(archive.timeSpan), 2_123, accuracy: 1)
    }

    func testEntryLimitKeepsTotals() throws {
        let archive = try decode(log([entry(), entry(), entry()]), entryLimit: 2)
        XCTAssertEqual(archive.entries.count, 2)
        XCTAssertEqual(archive.entryCount, 3)
        XCTAssertTrue(archive.entriesTruncated)
        XCTAssertEqual(archive.totalTransferred, 1_200)
    }

    func testMalformedInputThrows() {
        for json in ["", "nul", "[]", "{}", #"{"log": []}"#, #"{"log": {}}"#,
                     #"{"log": {"entries": {}}}"#, #"{"log": {"entries": [{"time": 1"#] {
            XCTAssertThrowsError(try decode(json), json) { error in
                XCTAssertTrue(error is HTTPArchiveError)
            }
        }
    }

    func testReadsFileAndRefusesOversized() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".har")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(log([entry()]).utf8).write(to: url)
        XCTAssertEqual(try HTTPArchive.read(at: url).entryCount, 1)
        XCTAssertThrowsError(try HTTPArchive.read(at: url, byteLimit: 10)) { error in
            XCTAssertEqual(error as? HTTPArchiveError, .tooLarge(10))
        }
    }
}
