import XCTest
@testable import SpyglassKit

final class StringCatalogTests: XCTestCase {

    private func decode(_ json: String, entryLimit: Int = StringCatalog.entryLimit) throws -> StringCatalog {
        try StringCatalog.decode(Data(json.utf8), entryLimit: entryLimit)
    }

    private func unit(_ value: String, _ state: String = "translated") -> String {
        #"{"stringUnit": {"state": "\#(state)", "value": "\#(value)"}}"#
    }

    // MARK: - Languages and values

    func testSourceLanguageFirstThenSorted() throws {
        let catalog = try decode("""
        {"sourceLanguage": "en", "version": "1.0", "strings": {
          "Hello": {"localizations": {"fr": \(unit("Bonjour")), "de": \(unit("Hallo")), "en": \(unit("Hello"))}},
          "Bye": {"localizations": {"ja": \(unit("さようなら"))}}
        }}
        """)
        XCTAssertEqual(catalog.sourceLanguage, "en")
        XCTAssertEqual(catalog.version, "1.0")
        XCTAssertEqual(catalog.languages, ["en", "de", "fr", "ja"])
        XCTAssertEqual(catalog.entries.map(\.key), ["Bye", "Hello"])
        XCTAssertEqual(catalog.keyCount, 2)
        XCTAssertEqual(catalog.entries[1].localizations["de"],
                       StringCatalog.Localization(text: "Hallo", state: "translated"))
    }

    func testSourceLanguageListedWithoutAnyValues() throws {
        // Keys whose source value is the key itself have no "en" entry.
        let catalog = try decode("""
        {"sourceLanguage": "en", "strings": {"Hello": {"localizations": {"de": \(unit("Hallo"))}}}}
        """)
        XCTAssertEqual(catalog.languages, ["en", "de"])
        XCTAssertNil(catalog.entries[0].localizations["en"])
        XCTAssertNil(catalog.progress["en"], "the source language needs no translating")
    }

    func testPluralVariationsAreSummarizedInCategoryOrder() throws {
        let catalog = try decode("""
        {"sourceLanguage": "en", "strings": {"%lld files": {"localizations": {
          "en": {"variations": {"plural": {"other": \(unit("%lld files")), "one": \(unit("%lld file"))}}},
          "ru": {"variations": {"plural": {
            "other": \(unit("%lld файла")), "many": \(unit("%lld файлов", "needs_review")),
            "few": \(unit("%lld файла")), "one": \(unit("%lld файл"))}}}
        }}}}
        """)
        let entry = catalog.entries[0]
        XCTAssertEqual(entry.localizations["en"]?.text, "one: %lld file; other: %lld files")
        XCTAssertEqual(entry.localizations["en"]?.state, "translated")
        XCTAssertEqual(entry.localizations["ru"]?.text,
                       "one: %lld файл; few: %lld файла; many: %lld файлов; other: %lld файла")
        XCTAssertEqual(entry.localizations["ru"]?.state, "needs_review", "the least finished case wins")
        XCTAssertEqual(catalog.progress["ru"], StringCatalog.Progress(translated: 0, total: 1))
    }

    func testDeviceVariationsWithNestedPlurals() throws {
        let catalog = try decode("""
        {"sourceLanguage": "en", "strings": {"k": {"localizations": {"en": {"variations": {"device": {
          "other": \(unit("Tap")),
          "mac": {"variations": {"plural": {"one": \(unit("1 click")), "other": \(unit("%lld clicks"))}}}
        }}}}}}}
        """)
        XCTAssertEqual(catalog.entries[0].localizations["en"]?.text,
                       "mac: (one: 1 click; other: %lld clicks); other: Tap")
    }

    func testSubstitutions() throws {
        let catalog = try decode("""
        {"sourceLanguage": "en", "strings": {"k": {"localizations": {"en": {
          "stringUnit": {"state": "translated", "value": "%#@files@ in %#@folders@"},
          "substitutions": {
            "folders": {"argNum": 2, "formatSpecifier": "lld", "variations": {"plural": {
              "one": \(unit("%arg folder")), "other": \(unit("%arg folders", "new"))}}},
            "files": {"argNum": 1, "formatSpecifier": "lld", "variations": {"plural": {
              "one": \(unit("%arg file")), "other": \(unit("%arg files"))}}}
          }
        }}}}}
        """)
        let localization = try XCTUnwrap(catalog.entries[0].localizations["en"])
        XCTAssertEqual(localization.text,
                       "%#@files@ in %#@folders@ {files: (one: %arg file; other: %arg files); "
                       + "folders: (one: %arg folder; other: %arg folders)}")
        XCTAssertEqual(localization.state, "new")
    }

    // MARK: - Progress

    func testProgressSkipsKeysNotForTranslation() throws {
        let catalog = try decode("""
        {"sourceLanguage": "en", "strings": {
          "A": {"localizations": {"de": \(unit("A-de")), "fr": \(unit("A-fr"))}},
          "B": {"localizations": {"de": \(unit("B-de", "needs_review"))}},
          "C": {"comment": "Not translated anywhere"},
          "Brand": {"shouldTranslate": false, "localizations": {"de": \(unit("Brand"))}}
        }}
        """)
        XCTAssertEqual(catalog.keyCount, 4)
        XCTAssertEqual(catalog.progress["de"], StringCatalog.Progress(translated: 1, total: 3))
        XCTAssertEqual(catalog.progress["fr"], StringCatalog.Progress(translated: 1, total: 3))
        let brand = try XCTUnwrap(catalog.entries.first { $0.key == "Brand" })
        XCTAssertFalse(brand.shouldTranslate)
        let missing = try XCTUnwrap(catalog.entries.first { $0.key == "C" })
        XCTAssertEqual(missing.comment, "Not translated anywhere")
        XCTAssertTrue(missing.localizations.isEmpty)
        XCTAssertTrue(missing.shouldTranslate)
    }

    func testStaleEntry() throws {
        let catalog = try decode("""
        {"sourceLanguage": "en", "strings": {
          "Old": {"extractionState": "stale", "localizations": {"de": \(unit("Alt", "stale"))}}
        }}
        """)
        let entry = catalog.entries[0]
        XCTAssertTrue(entry.isStale)
        XCTAssertEqual(entry.localizations["de"]?.state, "stale")
        XCTAssertFalse(entry.localizations["de"]?.isTranslated ?? true)
        XCTAssertEqual(catalog.progress["de"], StringCatalog.Progress(translated: 0, total: 1))
    }

    func testEntryLimitKeepsCountsForEveryKey() throws {
        let catalog = try decode("""
        {"sourceLanguage": "en", "strings": {
          "a": {"localizations": {"de": \(unit("a"))}},
          "b": {"localizations": {"de": \(unit("b"))}},
          "c": {"localizations": {"fr": \(unit("c"))}}
        }}
        """, entryLimit: 2)
        XCTAssertEqual(catalog.entries.map(\.key), ["a", "b"])
        XCTAssertEqual(catalog.keyCount, 3)
        XCTAssertTrue(catalog.entriesTruncated)
        XCTAssertEqual(catalog.languages, ["en", "de", "fr"])
        XCTAssertEqual(catalog.progress["de"], StringCatalog.Progress(translated: 2, total: 3))
    }

    // MARK: - Odd input

    func testWrongTypesInsideAreReadAsMissing() throws {
        let catalog = try decode("""
        {"sourceLanguage": 5, "strings": {
          "a": 1,
          "b": {"comment": [], "shouldTranslate": "no", "localizations": {"de": "Hallo", "fr": {"stringUnit": 3}}},
          "c": {"localizations": {"de": {"stringUnit": {"value": "ohne Status"}}}}
        }}
        """)
        XCTAssertNil(catalog.sourceLanguage)
        XCTAssertEqual(catalog.languages, ["de", "fr"])
        XCTAssertEqual(catalog.entries.map(\.key), ["a", "b", "c"])
        let b = catalog.entries[1]
        XCTAssertNil(b.comment)
        XCTAssertTrue(b.shouldTranslate)
        XCTAssertNil(b.localizations["de"])
        XCTAssertEqual(b.localizations["fr"], StringCatalog.Localization(text: "", state: nil))
        XCTAssertEqual(catalog.entries[2].localizations["de"], StringCatalog.Localization(text: "ohne Status", state: nil))
    }

    func testMalformedInputThrows() {
        for json in ["", "nul", "[]", "{}", #"{"strings": []}"#, #"{"sourceLanguage": "en", "strings": {"a": "#] {
            XCTAssertThrowsError(try decode(json), json)
        }
    }

    func testEmptyCatalog() throws {
        let catalog = try decode(#"{"sourceLanguage": "en", "strings": {}, "version": "1.0"}"#)
        XCTAssertEqual(catalog.languages, ["en"])
        XCTAssertEqual(catalog.keyCount, 0)
        XCTAssertTrue(catalog.entries.isEmpty)
        XCTAssertTrue(catalog.progress.isEmpty)
    }

    func testReadsFileAndRefusesOversized() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".xcstrings")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"sourceLanguage": "en", "strings": {"a": {}}}"#.utf8).write(to: url)
        XCTAssertEqual(try StringCatalog.read(at: url).keyCount, 1)
        XCTAssertThrowsError(try StringCatalog.read(at: url, byteLimit: 10)) { error in
            XCTAssertEqual(error as? StringCatalogError, .tooLarge(10))
        }
    }
}
