import XCTest
@testable import inchspace

@MainActor
final class ToolboxJSONLinesTests: XCTestCase {
    func testForwardKeepsAnyTopLevelValueAndCountsOnlyPhysicalBlankLines() throws {
        let input = "\u{FEFF}\r\n\t \r null \ntrue\rfalse\r\n-0.00e+2\n\" a  b \"\r[1, 2]\n{ \"x\":1 }\n"
        let result = try ToolboxJSONLines.convert(input, direction: .toArray)
        XCTAssertEqual(result.count, 7)
        XCTAssertEqual(result.skipped, 2)
        XCTAssertEqual(result.text, #"[null,true,false,-0.00e+2," a  b ",[1,2],{"x":1}]"#)
        let blank = try ToolboxJSONLines.convert("\t \r\n\r\n\n", direction: .toArray)
        XCTAssertEqual(blank, .init(text: "[]", count: 0, skipped: 3))
        XCTAssertEqual(try ToolboxJSONLines.convert("", direction: .toArray), .init(text: "[]", count: 0, skipped: 0))
    }

    func testRoundTripPreservesRawUTF8NumbersDuplicateKeysEscapesAndNestedSeparators() throws {
        let values = [
            #"{"z":123456789012345678901234567890,"z":-0.0E+01,"a":[1,{"text":"a\n,]\"\\,"}]}"#,
            #""a \/ b,\\""#,
            #"["\\\"",false,null,[1,2],{"comma":","}]"#,
            "\"中\u{2028}文\u{85}e\u{301}\u{FEFF}\"", "null", "true", "-1e-7"
        ]
        let json = "\u{FEFF} [\n " + values.joined(separator: ",\r\n ") + "\n ]\t"
        let lines = try ToolboxJSONLines.convert(json, direction: .toLines)
        XCTAssertEqual(lines.count, values.count)
        XCTAssertEqual(lines.skipped, 0)
        XCTAssertEqual(Array(lines.text.utf8), Array(values.joined(separator: "\n").utf8))
        let array = try ToolboxJSONLines.convert(lines.text, direction: .toArray)
        XCTAssertEqual(Array(array.text.utf8), Array(("[" + values.joined(separator: ",") + "]").utf8))
        XCTAssertEqual(try ToolboxJSONLines.convert(" [ \n ] ", direction: .toLines), .init(text: "", count: 0, skipped: 0))
    }

    func testFirstErrorIdentifiesPhysicalLineWithoutIncludingSource() {
        for invalid in ["false true", "[1,]", "{\"private-token\":0,}", "\u{FEFF}0", "\u{A0}",
                        "t\u{0}r\u{0}u\u{0}e\u{0}", "\"unterminated", "1e400"] {
            XCTAssertThrowsError(try ToolboxJSONLines.convert("0\r\n\t\n\r\(invalid)\rsecond-error", direction: .toArray)) { error in
                XCTAssertTrue(error.localizedDescription.contains("第 4 行"))
                XCTAssertFalse(error.localizedDescription.contains("private-token"))
                XCTAssertFalse(error.localizedDescription.contains("second-error"))
            }
        }
        for invalid in ["{}", "1", "\"[]\"", "[1,]", "[true, {\"private-token\":false,}]", "[1] [2]", "[", " ",
                        "\u{FEFF}\u{FEFF}[]", "[\u{0}0\u{0}]\u{0}"] {
            XCTAssertThrowsError(try ToolboxJSONLines.convert(invalid, direction: .toLines)) { error in
                XCTAssertTrue(error.localizedDescription.contains("数组"))
                XCTAssertFalse(error.localizedDescription.contains("private-token"))
            }
        }
    }

    func testExactByteLimitAndTopLevelRecordLimitInBothDirections() throws {
        let exact = String(repeating: " ", count: DeveloperToolbox.inputLimit - 2) + "[]"
        for direction in ToolboxJSONLines.Direction.allCases {
            XCTAssertNoThrow(try ToolboxJSONLines.convert(exact, direction: direction))
            XCTAssertThrowsError(try ToolboxJSONLines.convert(exact + " ", direction: direction)) { error in
                XCTAssertTrue(error.localizedDescription.contains("2 MiB"))
            }
        }
        let lines = "\n" + String(repeating: "0\n", count: ToolboxJSONLines.recordLimit)
        let array = try ToolboxJSONLines.convert(lines, direction: .toArray)
        XCTAssertEqual(array.count, ToolboxJSONLines.recordLimit)
        XCTAssertEqual(array.skipped, 1)
        let split = try ToolboxJSONLines.convert(array.text, direction: .toLines)
        XCTAssertEqual(split.count, ToolboxJSONLines.recordLimit)
        XCTAssertFalse(split.text.hasSuffix("\n"))
        XCTAssertThrowsError(try ToolboxJSONLines.convert(lines + "1", direction: .toArray)) { error in
            XCTAssertTrue(error.localizedDescription.contains("第 100002 行"))
        }
        XCTAssertThrowsError(try ToolboxJSONLines.convert("[1," + array.text.dropFirst(), direction: .toLines)) { error in
            XCTAssertTrue(error.localizedDescription.contains("10 万"))
        }
        let nested = try ToolboxJSONLines.convert("[" + array.text + ",1]", direction: .toLines)
        XCTAssertEqual(nested.count, 2)
    }

    func testDraftAndSummaryStayIndependentAndEmptyResultIsSuccessful() async {
        let model = DeveloperToolbox()
        model.input = "{\"keep\":1}"
        model.mode = .jsonLines
        model.paste("\u{FEFF}1\r\n\r2")
        let oldEditor = model.editorBinding
        await model.convertJSONLines().value
        XCTAssertEqual(model.result, "[1,2]")
        XCTAssertEqual(model.jsonLinesSize?.count, 2)
        XCTAssertEqual(model.jsonLinesSize?.skipped, 1)
        model.jsonLinesDirection = .toLines
        XCTAssertEqual(model.input, "\u{FEFF}1\r\n\r2")
        XCTAssertTrue(model.result.isEmpty)
        XCTAssertNil(model.jsonLinesSize)
        model.input = "[]"
        await model.convertJSONLines().value
        XCTAssertEqual(model.jsonLinesSize?.count, 0)
        XCTAssertTrue(model.result.isEmpty)
        XCTAssertNil(model.error)
        model.mode = .json
        oldEditor.wrappedValue = "stale"
        XCTAssertEqual(model.input, "{\"keep\":1}")
        XCTAssertNil(model.jsonLinesSize)
        model.mode = .jsonLines
        XCTAssertEqual(model.input, "[]")
        XCTAssertEqual(model.jsonLinesDirection, .toLines)
        await model.convertJSONLines().value
        model.clearInput()
        XCTAssertNil(model.jsonLinesSize)
        XCTAssertTrue(model.input.isEmpty)
    }

    func testCancellationAndErrorsDoNotExposePartialOrPreviousResults() async {
        let model = DeveloperToolbox()
        model.mode = .jsonLines
        model.input = String(repeating: "true\n", count: 90_000)
        let previous = model.convertJSONLines()
        model.jsonLinesDirection = .toLines
        XCTAssertTrue(previous.isCancelled)
        model.input = "[1,2]"
        let next = model.convertJSONLines()
        await previous.value
        await next.value
        XCTAssertEqual(model.result, "1\n2")
        XCTAssertEqual(model.jsonLinesSize?.count, 2)
        model.jsonLinesDirection = .toArray
        model.input = "1\n{\"secret\":}"
        await model.convertJSONLines().value
        XCTAssertTrue(model.result.isEmpty)
        XCTAssertNil(model.jsonLinesSize)
        XCTAssertTrue(model.error?.contains("第 2 行") == true)
        XCTAssertFalse(model.error?.contains("secret") == true)
        for action in ["external", "cancel", "edit", "clear", "switch"] {
            model.input = "true"
            let task = model.convertJSONLines()
            switch action {
            case "external": task.cancel()
            case "cancel": model.cancelConversion()
            case "edit": model.input = "false"
            case "clear": model.clearInput()
            default: model.mode = .table
            }
            await task.value
            XCTAssertTrue(task.isCancelled)
            XCTAssertNil(model.error)
            XCTAssertNil(model.jsonLinesSize)
            XCTAssertTrue(model.result.isEmpty)
            XCTAssertFalse(model.processing)
        }
    }

    func testSearchAliasesAndGenericJSONRankingStayConsistent() {
        let index = WorkspaceSearchIndex()
        let entries = OverviewToolLibrary.toolEntries + WorkspaceEntry.toolboxEntries
        for term in ["逐行 JSON", "JSONL", "ndjson", "JSON Lines", "JSON 数组", "逐行JSON"] {
            XCTAssertTrue(SidebarDestination.toolbox.matches(term), term)
            XCTAssertEqual(index.matches(term, entries: entries, kind: .tool).first?.id, .toolboxMode(.jsonLines), term)
            XCTAssertEqual(SettingsSearchEntry.matches(term).first?.target, .toolboxMode(.jsonLines), term)
        }
        let expected: [WorkspaceEntry.Target] = [.toolboxMode(.json), .toolboxMode(.table), .toolboxMode(.jsonLines)]
        XCTAssertEqual(Array(index.matches("JSON", entries: entries).prefix(3).map(\.id)), expected)
        XCTAssertEqual(Array(SettingsSearchEntry.matches("JSON").prefix(3).compactMap(\.target)), expected)
    }
}
