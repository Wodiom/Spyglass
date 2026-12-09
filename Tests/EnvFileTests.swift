import XCTest
@testable import SpyglassKit

final class EnvFileTests: XCTestCase {

    private func values(_ text: String) -> [String: String] {
        Dictionary(uniqueKeysWithValues: EnvFile.parse(text).variables.map { ($0.key, $0.value) })
    }

    func testLinesKeepTheirOrderWithCommentsAndBlanks() {
        let file = EnvFile.parse("# header\nA=1\n\n  # indented comment\nB=2\n")
        XCTAssertEqual(file.lines, [
            .comment("header"),
            .variable(EnvFile.Variable(key: "A", value: "1", line: 2)),
            .blank,
            .comment("indented comment"),
            .variable(EnvFile.Variable(key: "B", value: "2", line: 5)),
        ])
    }

    func testExportPrefix() {
        let variable = EnvFile.parse("export  NODE_ENV=production").variables[0]
        XCTAssertEqual(variable.key, "NODE_ENV")
        XCTAssertEqual(variable.value, "production")
        XCTAssertTrue(variable.isExported)
        // A variable that happens to be named "export".
        XCTAssertEqual(values("export=1"), ["export": "1"])
    }

    func testUnquotedValues() {
        XCTAssertEqual(values("A=plain value  \nB = spaced\nC=\nD=pa#ss#word\nE=#leading"), [
            "A": "plain value", "B": "spaced", "C": "", "D": "pa#ss#word", "E": "#leading",
        ])
    }

    func testInlineComments() {
        let file = EnvFile.parse("PORT=8080 # the port\nNAME=\"quoted # not a comment\" # real one\nEMPTY= # nothing")
        let variables = file.variables
        XCTAssertEqual(variables.map(\.value), ["8080", "quoted # not a comment", ""])
        XCTAssertEqual(variables.map(\.comment), ["the port", "real one", "nothing"])
    }

    func testDoubleQuoteEscapes() {
        XCTAssertEqual(values(#"A="one\ntwo\tthree \"q\" back\\slash \$HOME \x""#)["A"],
                       "one\ntwo\tthree \"q\" back\\slash $HOME \\x")
    }

    func testSingleQuotesAreLiteral() {
        XCTAssertEqual(values(#"A='no \n escapes $HOME'"#)["A"], #"no \n escapes $HOME"#)
        XCTAssertEqual(values("A=`backticks too`")["A"], "backticks too")
    }

    func testMultiLineQuotedValueKeepsLineNumbers() {
        let file = EnvFile.parse("KEY=\"-----BEGIN-----\nabc\n-----END-----\"\nNEXT=1\n")
        let variables = file.variables
        XCTAssertEqual(variables[0].value, "-----BEGIN-----\nabc\n-----END-----")
        XCTAssertEqual(variables[0].line, 1)
        XCTAssertEqual(variables[1].key, "NEXT")
        XCTAssertEqual(variables[1].line, 4)
    }

    func testUnclosedQuoteStaysOnItsLine() {
        let file = EnvFile.parse("A=\"never closed\nB=2")
        XCTAssertEqual(file.variables.map(\.value), ["\"never closed", "2"])
    }

    func testInvalidLinesAreKeptWhole() {
        let file = EnvFile.parse("not a variable\n1BAD=x\nGOOD=1")
        XCTAssertEqual(file.lines, [
            .invalid(line: 1, text: "not a variable"),
            .invalid(line: 2, text: "1BAD=x"),
            .variable(EnvFile.Variable(key: "GOOD", value: "1", line: 3)),
        ])
    }

    func testWindowsLineEndings() {
        let file = EnvFile.parse("A=1\r\nB=\"x\r\ny\"\r\n")
        XCTAssertEqual(file.variables.map(\.value), ["1", "x\ny"])
        XCTAssertEqual(file.lines.count, 2)
    }

    func testKeysWithDotsAndDashes() {
        XCTAssertEqual(values("spaced.key = v\nmy-key=w"), ["spaced.key": "v", "my-key": "w"])
    }
}
